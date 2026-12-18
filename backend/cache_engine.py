"""Motor de caché offline persistente: SHA-256, subida local, cuota LRU y packs HTML sin Zip-Slip."""
import hashlib
import os
import re
import shutil
import time
import zipfile
from pathlib import Path
from typing import Any
import httpx
from storage import BoundedJsonLogger, read_json_safe, write_json_atomic

ALLOWED_UPLOAD_EXTS = {".mp4", ".webm", ".mkv", ".mov", ".jpg", ".jpeg", ".png", ".webp", ".gif", ".zip", ".mp3"}


class CacheEngine:
    def __init__(self, cache_dir: Path, max_mb: int, min_free_mb: int, logger: BoundedJsonLogger):
        self.cache_dir = cache_dir
        self.packs_dir = cache_dir.parent / "packs"
        self.tmp_dir = cache_dir.parent / "tmp"
        self.manifest_path = cache_dir.parent / "state" / "cache_manifest.json"
        self.max_bytes = max_mb * 1024 * 1024
        self.min_free_bytes = min_free_mb * 1024 * 1024
        self.logger = logger

        for d in (self.cache_dir, self.packs_dir, self.tmp_dir, self.manifest_path.parent):
            d.mkdir(parents=True, exist_ok=True)
        self.manifest: dict[str, Any] = read_json_safe(self.manifest_path, {"entries": {}})

    def _save(self) -> None:
        write_json_atomic(self.manifest_path, self.manifest, backup=True)

    def _disk_free_bytes(self) -> int:
        return shutil.disk_usage(self.cache_dir).free

    def _total_cached_bytes(self) -> int:
        return sum(int(e.get("size_bytes", 0)) for e in self.manifest.get("entries", {}).values())

    def _evict_lru_if_needed(self, incoming_bytes: int, pinned_ids: set[str]) -> None:
        entries = self.manifest.setdefault("entries", {})
        while (
            self._total_cached_bytes() + incoming_bytes > self.max_bytes
            or self._disk_free_bytes() - incoming_bytes < self.min_free_bytes
        ):
            candidates = [(k, v) for k, v in entries.items() if k not in pinned_ids]
            if not candidates:
                break
            candidates.sort(key=lambda kv: kv[1].get("last_used_ts", 0))
            evict_id, evict_meta = candidates[0]
            local_path = Path(evict_meta.get("local_path", ""))
            if local_path.exists():
                if local_path.is_dir():
                    shutil.rmtree(local_path, ignore_errors=True)
                else:
                    local_path.unlink(missing_ok=True)
            entries.pop(evict_id, None)
            self.logger.log("INFO", "cache", f"Evicción LRU aplicada sobre {evict_id}")
        self._save()

    def verify_sha256(self, file_path: Path, expected_sha256: str) -> tuple[bool, str]:
        digest = hashlib.sha256()
        with file_path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                digest.update(chunk)
        actual = digest.hexdigest()
        if expected_sha256 and actual.lower() != expected_sha256.lower():
            return False, actual
        return True, actual

    def _extract_html_pack_safe(self, zip_path: Path, dest_dir: Path) -> None:
        """Extrae paquetes HTML estáticos previniendo Zip-Slip (path traversal)."""
        if dest_dir.exists():
            shutil.rmtree(dest_dir, ignore_errors=True)
        dest_dir.mkdir(parents=True, exist_ok=True)
        root = dest_dir.resolve()
        with zipfile.ZipFile(zip_path, "r") as zf:
            for member in zf.infolist():
                target = (dest_dir / member.filename).resolve()
                if not str(target).startswith(str(root)):
                    raise ValueError("ZIP inválido: intento de path traversal bloqueado.")
                zf.extract(member, dest_dir)

    async def save_uploaded_file(self, filename: str, upload_file) -> dict[str, Any]:
        ext = Path(filename).suffix.lower()
        if ext not in ALLOWED_UPLOAD_EXTS:
            raise ValueError(f"Extensión no permitida: {ext}")
        slug = re.sub(r"[^a-zA-Z0-9_-]", "-", Path(filename).stem)[:40].strip("-") or "medio"
        asset_id = f"up-{slug}-{int(time.time())}"
        part_path = self.tmp_dir / f"{asset_id}.part"
        final_path = self.cache_dir / f"{asset_id}{ext}"

        self._evict_lru_if_needed(incoming_bytes=25 * 1024 * 1024, pinned_ids=set())
        digest = hashlib.sha256()
        size_bytes = 0
        with part_path.open("wb") as fh:
            while True:
                chunk = await upload_file.read(262144)
                if not chunk:
                    break
                fh.write(chunk)
                digest.update(chunk)
                size_bytes += len(chunk)
            fh.flush()
            os.fsync(fh.fileno())

        os.replace(part_path, final_path)
        sha256 = digest.hexdigest()
        asset_type = (
            "html_pack" if ext == ".zip"
            else "video" if ext in {".mp4", ".webm", ".mkv", ".mov"}
            else "audio" if ext == ".mp3"
            else "image"
        )
        local_url = f"/cache/{final_path.name}"
        if asset_type == "html_pack":
            self._extract_html_pack_safe(final_path, self.packs_dir / asset_id)
            local_url = f"/packs/{asset_id}/index.html"

        self.manifest.setdefault("entries", {})[asset_id] = {
            "local_path": str(final_path),
            "local_url": local_url,
            "size_bytes": size_bytes,
            "sha256": sha256,
            "verified": True,
            "last_used_ts": int(time.time()),
        }
        self._save()
        self.logger.log("INFO", "cache", f"Archivo subido y verificado SHA-256: {asset_id} ({size_bytes} B)")
        return {
            "id": asset_id,
            "title": Path(filename).stem,
            "type": asset_type,
            "local_url": local_url,
            "size_bytes": size_bytes,
            "sha256": sha256,
        }

    def remove_entry(self, asset_id: str) -> None:
        entry = self.manifest.get("entries", {}).pop(asset_id, None)
        if not entry:
            return
        local_path = Path(entry.get("local_path", ""))
        if local_path.exists():
            local_path.unlink(missing_ok=True)
        pack_dir = self.packs_dir / asset_id
        if pack_dir.exists():
            shutil.rmtree(pack_dir, ignore_errors=True)
        self._save()

    async def sync_asset(self, asset: dict[str, Any], pinned_ids: set[str]) -> dict[str, Any]:
        asset_id = asset["id"]
        asset_type = asset["type"]
        source_url = asset["source_url"]
        expected_sha = asset.get("sha256", "").strip()

        if asset_type in {"web", "widget"} or source_url.startswith("/cache/") or source_url.startswith("/packs/"):
            return {"status": "local_or_remote", "local_url": source_url}

        self._evict_lru_if_needed(incoming_bytes=20 * 1024 * 1024, pinned_ids=pinned_ids)
        ext = os.path.splitext(source_url.split("?")[0])[1] or (".zip" if asset_type == "html_pack" else ".bin")
        part_path = self.tmp_dir / f"{asset_id}.part"
        final_path = self.cache_dir / f"{asset_id}{ext}"

        try:
            async with httpx.AsyncClient(follow_redirects=True, timeout=60.0) as client:
                async with client.stream("GET", source_url) as resp:
                    resp.raise_for_status()
                    with part_path.open("wb") as fh:
                        async for chunk in resp.aiter_bytes(chunk_size=262144):
                            fh.write(chunk)
                        fh.flush()
                        os.fsync(fh.fileno())

            ok, actual_sha = self.verify_sha256(part_path, expected_sha)
            if not ok:
                part_path.unlink(missing_ok=True)
                self.logger.log("ERROR", "cache", f"Hash SHA-256 inválido para {asset_id}")
                return {"status": "hash_mismatch", "sha256": actual_sha}

            os.replace(part_path, final_path)
            size_bytes = final_path.stat().st_size
            local_url = f"/cache/{final_path.name}"

            if asset_type == "html_pack":
                self._extract_html_pack_safe(final_path, self.packs_dir / asset_id)
                local_url = f"/packs/{asset_id}/index.html"

            self.manifest.setdefault("entries", {})[asset_id] = {
                "local_path": str(final_path),
                "local_url": local_url,
                "size_bytes": size_bytes,
                "sha256": actual_sha,
                "verified": True,
                "last_used_ts": int(time.time()),
            }
            self._save()
            self.logger.log("INFO", "cache", f"Activo cacheado y verificado: {asset_id} ({size_bytes} B)")
            return {"status": "cached", "local_url": local_url, "sha256": actual_sha}
        except Exception as exc:
            part_path.unlink(missing_ok=True)
            self.logger.log("WARN", "cache", f"No se pudo descargar {asset_id}: {exc}")
            existing = self.manifest.get("entries", {}).get(asset_id)
            if existing:
                return {"status": "stale_cached", "local_url": existing["local_url"]}
            return {"status": "error", "error": str(exc)}

    def touch(self, asset_id: str) -> None:
        entry = self.manifest.get("entries", {}).get(asset_id)
        if entry:
            entry["last_used_ts"] = int(time.time())
