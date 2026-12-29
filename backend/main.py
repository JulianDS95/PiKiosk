"""API REST local completa de PiKiosk:
- Autenticación con la contraseña real de la Raspberry Pi (PAM) + token Bearer HMAC en todos los endpoints de escritura.
- Subida local de medios con SHA-256, detección automática de X-Frame-Options/CSP, control de reproducción,
  captura de pantalla en vivo, rotación/HDMI-CEC, salud del sistema, widgets offline, clonado de flota y OTA.
"""
import hashlib
import html as html_lib
import io
import ipaddress
import json
import mimetypes
import os
import re
import secrets
import shutil
import socket
import subprocess
import threading
import time
from contextlib import asynccontextmanager
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo
import asyncio
from urllib.parse import urlencode, urljoin, urlparse
import httpx
from fastapi import Depends, FastAPI, File, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse, Response
from fastapi.staticfiles import StaticFiles

from auth import (
    check_rate_limit,
    clear_failures,
    create_session_token,
    make_auth_dependency,
    record_failure,
    verify_pi_password,
)
from cache_engine import CacheEngine
from models import (
    DisplaySettingsRequest,
    LoginRequest,
    PlayerControlRequest,
    ResetPairingRequest,
    ScheduleBundle,
    UrlProbeRequest,
    WidgetStateRequest,
    WifiConnectRequest,
    WifiCountryRequest,
)
from scheduler import evaluate_active_playlist
from storage import BoundedJsonLogger, read_json_safe, write_json_atomic

CONFIG_PATH = Path(os.environ.get("KIOSK_CONFIG", "/etc/rpi-kiosk/kiosk.json"))
HW_PROFILE_PATH = Path(os.environ.get("KIOSK_HW_PROFILE", "/etc/rpi-kiosk/hw-profile.json"))
DATA_DIR = Path("/var/lib/rpi-kiosk")
FRONTEND_DIR = Path("/opt/rpi-kiosk/frontend")
WIFI_SCRIPT = "/opt/rpi-kiosk/scripts/wifi-manager.sh"
DISPLAY_SCRIPT = "/opt/rpi-kiosk/scripts/display-control.sh"
OTA_SCRIPT = "/opt/rpi-kiosk/scripts/ota-update.sh"

TUNNEL_STATE = DATA_DIR / "state" / "tunnel.json"
SCHEDULE_PATH = DATA_DIR / "state" / "schedule.json"
PLAYER_STATE_PATH = DATA_DIR / "state" / "player_state.json"
DISPLAY_STATE_PATH = DATA_DIR / "state" / "display_settings.json"
WIDGETS_PATH = DATA_DIR / "state" / "widgets.json"
OTA_STATUS_PATH = DATA_DIR / "state" / "ota_status.json"
SCREENSHOT_PATH = DATA_DIR / "tmp" / "latest_screen.png"

cfg = read_json_safe(CONFIG_PATH, {"http_port": 8080, "timezone": "America/Argentina/Buenos_Aires"})
ALLOWED_USERS = cfg.get("auth", {}).get("allowed_users", ["pi", "pi", "kiosk"])
SESSION_TTL = int(cfg.get("auth", {}).get("session_ttl_seconds", 3600))
require_auth = make_auth_dependency(ALLOWED_USERS)

logger = BoundedJsonLogger(
    DATA_DIR / "logs",
    max_bytes=cfg.get("scheduler", {}).get("log_max_mb", 32) * 1024 * 1024,
)
cache = CacheEngine(
    DATA_DIR / "cache",
    max_mb=cfg.get("cache", {}).get("max_mb", 2048),
    min_free_mb=cfg.get("cache", {}).get("min_free_disk_mb", 512),
    logger=logger,
)

def _sd_notify(msg: str) -> None:
    sock_path = os.environ.get("NOTIFY_SOCKET", "")
    if not sock_path:
        return
    addr = ("\0" + sock_path[1:]) if sock_path.startswith("@") else sock_path
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.sendto(msg.encode("utf-8"), addr)
    except OSError:
        pass


def _watchdog_pinger(stop_evt: threading.Event) -> None:
    while not stop_evt.wait(20.0):
        _sd_notify("WATCHDOG=1")


@asynccontextmanager
async def _lifespan(_app: FastAPI):
    stop_evt = threading.Event()
    _sd_notify("READY=1")
    t = None
    if os.environ.get("NOTIFY_SOCKET"):
        t = threading.Thread(target=_watchdog_pinger, args=(stop_evt,), daemon=True)
        t.start()
    t_hb = threading.Thread(target=_doohmain_heartbeat_worker, args=(stop_evt,), daemon=True)
    t_hb.start()
    try:
        yield
    finally:
        stop_evt.set()
        _sd_notify("STOPPING=1")


app = FastAPI(title="PiKiosk", version="2.2.0", lifespan=_lifespan)


@app.middleware("http")
async def _no_cache_frontend(request: Request, call_next):
    resp = await call_next(request)
    p = request.url.path
    if p == "/" or p.endswith((".html", ".js", ".css")):
        resp.headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
    return resp

PLAYER_STATE = read_json_safe(PLAYER_STATE_PATH, {
    "mode": "schedule",
    "manual_url": "",
    "manual_title": "",
    "manual_embed_mode": "iframe",
    "paused": False,
    "muted": not bool(cfg.get("hardware", {}).get("audio_autoplay", False)),
    "reload_seq": 0,
})
_has_saved_url = PLAYER_STATE.get("mode") == "url" and bool(PLAYER_STATE.get("manual_url"))
PAIRING_STATE = {
    "pairing_required": (not SCHEDULE_PATH.exists()) and (not _has_saved_url),
    "token": secrets.token_urlsafe(18),
    "expires_at": int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600),
}
DISPLAY_SETTINGS = read_json_safe(DISPLAY_STATE_PATH, {
    "rotation": cfg.get("display", {}).get("rotation", 0),
    "scale": cfg.get("display", {}).get("scale", 1.0),
    "rotation_mode": cfg.get("display", {}).get("rotation_mode", "auto"),
    "hw_rotated": False,
    "rotation_method": "pending",
    "rotation_output": "",
    "rotation_detail": "",
    "cec_enabled": cfg.get("display", {}).get("cec_enabled", True),
    "display_on_time": cfg.get("display", {}).get("on_time", "07:00"),
    "display_off_time": cfg.get("display", {}).get("off_time", "22:00"),
    "weekly_reboot_day": cfg.get("maintenance", {}).get("weekly_reboot_day", 0),
    "weekly_reboot_time": cfg.get("maintenance", {}).get("weekly_reboot_time", "03:30"),
})


def _display_public() -> dict:
    rot = int(DISPLAY_SETTINGS.get("rotation", 0))
    mode = str(DISPLAY_SETTINGS.get("rotation_mode", "auto"))
    hw = False if mode == "software" else bool(DISPLAY_SETTINGS.get("hw_rotated", False))
    try:
        live = json.loads(Path("/dev/shm/rpi-kiosk-hw-rot-state").read_text(encoding="utf-8"))
        if int(live.get("rot", -1)) == rot and str(live.get("mode", mode)) == mode:
            hw = bool(live.get("hw_rotated", hw))
    except Exception:
        pass
    return {
        "rotation": rot,
        "scale": float(DISPLAY_SETTINGS.get("scale", 1.0)),
        "rotation_mode": mode,
        "hw_rotated": hw,
        "rotation_method": str(DISPLAY_SETTINGS.get("rotation_method", "")),
        "rotation_output": str(DISPLAY_SETTINGS.get("rotation_output", "")),
        "rotation_detail": str(DISPLAY_SETTINGS.get("rotation_detail", "")),
    }
WIDGET_STATE = read_json_safe(WIDGETS_PATH, {
    "notice_title": "Aviso importante",
    "notice_body": "Bienvenido. Configura este mensaje desde el portal local.",
    "notice_bg": "#0D6E52",
    "menu_title": "Menú y tarifas del día",
    "menu_items": [{"name": "Producto ejemplo", "price": "$1.000"}],
})
PLAYLIST_CURSOR = {"index": 0}


def _save_player_state() -> None:
    write_json_atomic(PLAYER_STATE_PATH, PLAYER_STATE, backup=False)


def _parse_json_stdout(raw: str) -> dict:
    txt = (raw or "").strip()
    if not txt:
        raise ValueError("empty_stdout")
    try:
        return json.loads(txt)
    except json.JSONDecodeError:
        start = txt.find("{")
        end = txt.rfind("}")
        if start != -1 and end > start:
            return json.loads(txt[start:end + 1])
        raise


def _run_json_cmd(cmd: list[str], timeout: int = 25) -> dict:
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
        raw = (proc.stdout or "").strip()
        if raw:
            return _parse_json_stdout(raw)
        err = (proc.stderr or f"Salida vacía (rc={proc.returncode})").strip()
        logger.log("ERROR", "watchdog", f"Comando falló {cmd[0]}: {err}")
        return {"ok": False, "error": err}
    except Exception as exc:
        logger.log("ERROR", "watchdog", f"Comando falló {cmd[0]}: {exc}")
        return {"ok": False, "error": str(exc)}


def _detect_local_ip(wifi_ip: str = "") -> str:
    candidate = (wifi_ip or "").strip()
    if candidate and not candidate.startswith("127."):
        return candidate
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(0.5)
        sock.connect(("8.8.8.8", 80))
        ip = sock.getsockname()[0]
        sock.close()
        if ip and not ip.startswith("127."):
            return ip
    except OSError:
        pass
    try:
        out = subprocess.check_output(["hostname", "-I"], text=True, timeout=2).strip()
        for part in out.split():
            if "." in part and not part.startswith("127."):
                return part
    except Exception:
        pass
    return "192.168.42.1"


_WIFI_CACHE = {"online": False, "ip": "", "ssid": "", "updated_at": 0.0}
_HW_CACHE = {"temp_c": None, "throttled": "N/A", "updated_at": 0.0}
_OPTIMIZE_LOCK = threading.Lock()


def _quick_online_check() -> bool:
    for host, port in (("1.1.1.1", 53), ("8.8.8.8", 53)):
        try:
            with socket.create_connection((host, port), timeout=1.5):
                return True
        except OSError:
            continue
    return False


def _refresh_hw_cache_once() -> None:
    temp_c = None
    throttled = "N/A"
    try:
        t = subprocess.check_output(["vcgencmd", "measure_temp"], text=True, timeout=2).strip()
        temp_c = float(t.replace("temp=", "").replace("'C", ""))
        throttled = subprocess.check_output(["vcgencmd", "get_throttled"], text=True, timeout=2).strip()
    except Exception:
        try:
            temp_c = round(int(Path("/sys/class/thermal/thermal_zone0/temp").read_text().strip()) / 1000.0, 1)
        except OSError:
            pass
    _HW_CACHE["temp_c"] = temp_c
    _HW_CACHE["throttled"] = throttled
    _HW_CACHE["updated_at"] = time.time()


def _detect_active_ssid() -> str:
    try:
        out = subprocess.check_output(
            ["nmcli", "-t", "-f", "TYPE,DEVICE,STATE,CONNECTION", "dev"],
            text=True, timeout=2, stderr=subprocess.DEVNULL,
        )
        for line in out.splitlines():
            parts = line.split(":", 3)
            if len(parts) == 4 and parts[0] == "wifi" and parts[2] == "connected":
                return parts[3].strip()
    except Exception:
        pass
    return ""


def _refresh_wifi_cache_once() -> None:
    ip = _detect_local_ip("")
    online = _quick_online_check()
    ssid = _detect_active_ssid()
    _WIFI_CACHE["ip"] = ip
    _WIFI_CACHE["online"] = online
    _WIFI_CACHE["ssid"] = ssid
    _WIFI_CACHE["updated_at"] = time.time()


def _wifi_cache_worker() -> None:
    while True:
        try:
            _refresh_wifi_cache_once()
        except Exception:
            pass
        try:
            _refresh_hw_cache_once()
        except Exception:
            pass
        time.sleep(15)


threading.Thread(target=_wifi_cache_worker, daemon=True).start()


def _get_wifi_status_fast() -> dict:
    if not _WIFI_CACHE["ip"]:
        _WIFI_CACHE["ip"] = _detect_local_ip("")
    return {
        "online": bool(_WIFI_CACHE["online"]),
        "ip": _WIFI_CACHE["ip"],
        "ssid": str(_WIFI_CACHE.get("ssid", "")),
    }


def _low_prio_prefix() -> list[str]:
    prefix: list[str] = []
    if shutil.which("nice"):
        prefix.extend(["nice", "-n", "15"])
    if shutil.which("ionice"):
        prefix.extend(["ionice", "-c3"])
    return prefix


def _video_target_bounds(hw: dict) -> tuple[int, int]:
    if str(hw.get("family", "")).lower() in {"pi1_armv6", "pi2", "pi3", "zero2w"}:
        return 1280, 720
    max_long = 1920 if "1920" in str(hw.get("max_res", "")) else 1280
    max_short = 1080 if max_long >= 1920 else 720
    return max_long, max_short


def _video_scale_filter(max_long: int, max_short: int) -> str:
    return (
        f"scale='if(gte(iw,ih),min({max_long},iw),min({max_short},iw))':"
        f"'if(gte(iw,ih),min({max_short},ih),min({max_long},ih))':"
        "force_original_aspect_ratio=decrease,"
        "scale=trunc(iw/2)*2:trunc(ih/2)*2"
    )


def _probe_video_for_remux(file_path: Path, max_w: int) -> bool:
    ffprobe_bin = shutil.which("ffprobe")
    if not ffprobe_bin:
        return False
    max_short = 1080 if max_w >= 1920 else 720
    try:
        proc = subprocess.run(
            [
                ffprobe_bin, "-v", "error", "-print_format", "json",
                "-show_streams", str(file_path),
            ],
            capture_output=True, text=True, timeout=10, check=False,
        )
        if proc.returncode != 0 or not proc.stdout.strip():
            return False
        info = json.loads(proc.stdout)
        streams = info.get("streams") or []
        v_streams = [s for s in streams if s.get("codec_type") == "video"]
        if not v_streams:
            return False
        v = v_streams[0]
        if v.get("codec_name") != "h264" or v.get("pix_fmt") != "yuv420p":
            return False
        w = int(v.get("width") or 0)
        h = int(v.get("height") or 0)
        if w <= 0 or h <= 0 or (w % 2) != 0 or (h % 2) != 0:
            return False
        if max(w, h) > max_w or min(w, h) > max_short:
            return False
        a_streams = [s for s in streams if s.get("codec_type") == "audio"]
        for a in a_streams:
            if a.get("codec_name") not in {"aac", "mp3"}:
                return False
        return True
    except Exception:
        return False


def _replace_optimized_asset(asset_id: str, old_path: Path, new_final: Path, label: str) -> None:
    if new_final != old_path and old_path.exists():
        old_path.unlink(missing_ok=True)
    h = hashlib.sha256()
    with new_final.open("rb") as fh:
        for chunk in iter(lambda: fh.read(262144), b""):
            h.update(chunk)
    new_sha = h.hexdigest()
    new_url = f"/cache/{new_final.name}"
    new_size = new_final.stat().st_size
    entry = cache.manifest.get("entries", {}).get(asset_id)
    if entry:
        entry["local_path"] = str(new_final)
        entry["local_url"] = new_url
        entry["size_bytes"] = new_size
        entry["sha256"] = new_sha
        cache._save()
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    for a in bundle.get("assets", []):
        if a.get("id") == asset_id:
            a["source_url"] = new_url
            a["sha256"] = new_sha
            a["optimized"] = "done"
    write_json_atomic(SCHEDULE_PATH, bundle, backup=False)
    PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    _save_player_state()
    logger.log("INFO", "cache", f"{label}: {asset_id} ({new_size} B)")


WEB_CACHE_DIR = DATA_DIR / "cache" / "web"
_WEB_CACHE_LOCK = threading.Lock()
_WEB_CACHE_INFLIGHT: set[str] = set()
_WEB_CACHE_TTL_SEC = 1800
_WEB_MAX_HTML_BYTES = 8 * 1024 * 1024
_WEB_MAX_ASSET_BYTES = 4 * 1024 * 1024
_WEB_MAX_MEDIA_BYTES = 15 * 1024 * 1024
_WEB_MAX_SNAP_BYTES = 60 * 1024 * 1024
_WEB_MAX_ASSETS = 80
_WEB_EXT_ALLOW = {
    ".css", ".js", ".mjs", ".png", ".jpg", ".jpeg", ".webp", ".gif", ".svg",
    ".ico", ".woff2", ".woff", ".ttf", ".otf", ".mp4", ".webm", ".mp3", ".json",
}
_WEB_URL_ATTR_RE = re.compile(
    r"""(?i)\b(src|href|poster)\s*=\s*(["'])([^"']+)\2"""
)
_WEB_CSS_URL_RE = re.compile(r"""(?i)url\(\s*(["']?)([^"')]+)\1\s*\)""")
_WEB_BASE_TAG_RE = re.compile(r"""(?is)<base\b[^>]*>""")
_WEB_INT_CROSS_RE = re.compile(r"""(?i)\s+(?:integrity|crossorigin)\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)""")
_WEB_SRCSET_RE = re.compile(r"""(?i)\bsrcset\s*=\s*(["'])([^"']+)\1""")


def _web_snap_id(url: str) -> str:
    return hashlib.sha1(url.strip().encode("utf-8")).hexdigest()[:16]


def _is_safe_web_url(raw_url: str) -> bool:
    try:
        parsed = urlparse(raw_url.strip())
    except Exception:
        return False
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        return False
    host = parsed.hostname.strip().lower()
    if host in {"localhost", "ip6-localhost", "ip6-loopback"} or host.endswith(".localhost"):
        return False
    try:
        ip_obj = ipaddress.ip_address(host)
        return not (ip_obj.is_loopback or ip_obj.is_link_local or ip_obj.is_unspecified)
    except ValueError:
        pass
    try:
        infos = socket.getaddrinfo(host, None, proto=socket.IPPROTO_TCP)
        for info in infos:
            addr = info[4][0]
            try:
                ip_obj = ipaddress.ip_address(addr)
                if ip_obj.is_loopback or ip_obj.is_link_local or ip_obj.is_unspecified:
                    return False
            except ValueError:
                continue
    except Exception:
        return True
    return True


def _get_web_cache_meta(url: str) -> dict | None:
    if not url or url.startswith("/"):
        return None
    snap_id = _web_snap_id(url)
    snap_dir = WEB_CACHE_DIR / snap_id
    meta_file = snap_dir / "meta.json"
    idx_file = snap_dir / "index.html"
    if not meta_file.is_file() or not idx_file.is_file():
        return None
    meta = read_json_safe(meta_file, None)
    if not isinstance(meta, dict) or not meta.get("ok"):
        return None
    return {**meta, "snap_id": snap_id, "local_url": f"/web-cache/{snap_id}/index.html"}


def _guess_web_ext(url: str, content_type: str) -> str:
    path_ext = Path(urlparse(url).path).suffix.lower()
    if path_ext in _WEB_EXT_ALLOW:
        return path_ext
    ct = (content_type or "").split(";", 1)[0].strip().lower()
    guessed = mimetypes.guess_extension(ct) or ""
    if guessed == ".jpe":
        guessed = ".jpg"
    if guessed in _WEB_EXT_ALLOW:
        return guessed
    if "css" in ct:
        return ".css"
    if "javascript" in ct or "ecmascript" in ct:
        return ".js"
    return ".bin"


def _snapshot_web_url_async(url: str, force: bool = False) -> bool:
    clean_url = (url or "").strip()
    if not clean_url or clean_url.startswith("/widgets/") or clean_url.startswith("/web-cache/"):
        return False
    if not _is_safe_web_url(clean_url):
        return False
    meta = _get_web_cache_meta(clean_url)
    if meta and not force:
        age = time.time() - float(meta.get("cached_at", 0) or 0)
        if age < _WEB_CACHE_TTL_SEC:
            return False
    snap_id = _web_snap_id(clean_url)
    with _WEB_CACHE_LOCK:
        if snap_id in _WEB_CACHE_INFLIGHT:
            return False
        _WEB_CACHE_INFLIGHT.add(snap_id)

    def _job() -> None:
        tmp_dir = DATA_DIR / "tmp" / f"web-{snap_id}-{secrets.token_hex(3)}"
        assets_dir = tmp_dir / "assets"
        try:
            WEB_CACHE_DIR.mkdir(parents=True, exist_ok=True)
            assets_dir.mkdir(parents=True, exist_ok=True)
            headers = {"User-Agent": "Mozilla/5.0 (X11; Linux armv7l) PiKiosk-Cache/1.0"}
            downloaded: dict[str, str] = {}
            total_bytes = 0
            asset_count = 0

            with httpx.Client(follow_redirects=True, timeout=15.0, headers=headers) as client:
                resp = client.get(clean_url)
                if resp.status_code >= 400:
                    return
                ctype = resp.headers.get("content-type", "").lower()
                if "html" not in ctype and "<html" not in resp.text[:400].lower():
                    return
                base_url = str(resp.url)
                html_bytes = resp.content[:_WEB_MAX_HTML_BYTES]
                raw_html = html_bytes.decode(resp.encoding or "utf-8", errors="replace")
                total_bytes += len(html_bytes)

                def _fetch_sub(raw_ref: str, rel_prefix: str, css_base: str) -> str | None:
                    nonlocal total_bytes, asset_count
                    ref = html_lib.unescape((raw_ref or "").strip())
                    if not ref or ref.startswith(("#", "data:", "blob:", "javascript:", "mailto:", "tel:")):
                        return None
                    full_url = urljoin(css_base, ref).split("#", 1)[0]
                    if not _is_safe_web_url(full_url):
                        return None
                    if full_url in downloaded:
                        return f"{rel_prefix}{downloaded[full_url]}"
                    if asset_count >= _WEB_MAX_ASSETS or total_bytes >= _WEB_MAX_SNAP_BYTES:
                        return None
                    try:
                        sub = client.get(full_url, timeout=10.0)
                        if sub.status_code >= 400:
                            return None
                        sub_ct = sub.headers.get("content-type", "")
                        if "text/html" in sub_ct.lower():
                            return None
                        ext = _guess_web_ext(str(sub.url), sub_ct)
                        if ext == ".bin" and "image/" not in sub_ct.lower() and "font/" not in sub_ct.lower():
                            return None
                        cap = _WEB_MAX_MEDIA_BYTES if ext in {".mp4", ".webm", ".mp3"} else _WEB_MAX_ASSET_BYTES
                        content = sub.content
                        if len(content) > cap or (total_bytes + len(content)) > _WEB_MAX_SNAP_BYTES:
                            return None
                        fname = hashlib.sha1(full_url.encode("utf-8")).hexdigest()[:12] + ext
                        if ext == ".css":
                            css_txt = content.decode(sub.encoding or "utf-8", errors="replace")
                            downloaded[full_url] = fname
                            asset_count += 1
                            total_bytes += len(content)

                            def _css_sub(m: re.Match) -> str:
                                q = m.group(1) or ""
                                loc = _fetch_sub(m.group(2), "./", str(sub.url))
                                return f"url({q}{loc}{q})" if loc else m.group(0)

                            css_txt = _WEB_CSS_URL_RE.sub(_css_sub, css_txt)
                            (assets_dir / fname).write_text(css_txt, encoding="utf-8")
                        else:
                            (assets_dir / fname).write_bytes(content)
                            downloaded[full_url] = fname
                            asset_count += 1
                            total_bytes += len(content)
                        return f"{rel_prefix}{fname}"
                    except Exception:
                        return None

                def _replace_attr(m: re.Match) -> str:
                    attr = m.group(1)
                    quote = m.group(2)
                    val = m.group(3)
                    # Ignorar enlaces de navegación <a href=...> no relevantes
                    if attr.lower() == "href":
                        low_v = val.lower().split("?", 1)[0]
                        if not any(low_v.endswith(e) for e in (".css", ".ico", ".png", ".jpg", ".jpeg", ".webp", ".svg", ".woff2", ".woff")):
                            return m.group(0)
                    loc = _fetch_sub(val, "./assets/", base_url)
                    return f"{attr}={quote}{loc}{quote}" if loc else m.group(0)

                def _replace_srcset(m: re.Match) -> str:
                    quote = m.group(1)
                    parts = []
                    for entry in m.group(2).split(","):
                        tokens = entry.strip().split()
                        if not tokens:
                            continue
                        loc = _fetch_sub(tokens[0], "./assets/", base_url)
                        if loc:
                            tokens[0] = loc
                        parts.append(" ".join(tokens))
                    return f"srcset={quote}{', '.join(parts)}{quote}" if parts else m.group(0)

                def _replace_inline_css(m: re.Match) -> str:
                    q = m.group(1) or ""
                    loc = _fetch_sub(m.group(2), "./assets/", base_url)
                    return f"url({q}{loc}{q})" if loc else m.group(0)

                out_html = _WEB_BASE_TAG_RE.sub("", raw_html)
                out_html = _WEB_URL_ATTR_RE.sub(_replace_attr, out_html)
                out_html = _WEB_SRCSET_RE.sub(_replace_srcset, out_html)
                out_html = _WEB_CSS_URL_RE.sub(_replace_inline_css, out_html)
                # Quitar integrity/crossorigin en tags reescritos a ./assets/ para que Chromium nunca los bloquee
                out_html = re.sub(
                    r"""(?i)<(?:link|script)\b[^>]*\./assets/[^>]*>""",
                    lambda tm: _WEB_INT_CROSS_RE.sub("", tm.group(0)),
                    out_html,
                )
                (tmp_dir / "index.html").write_text(out_html, encoding="utf-8")
                meta_out = {
                    "snap_id": snap_id,
                    "url": clean_url,
                    "final_url": base_url,
                    "cached_at": int(time.time()),
                    "files": asset_count + 1,
                    "bytes": total_bytes,
                    "ok": True,
                }
                (tmp_dir / "meta.json").write_text(json.dumps(meta_out, ensure_ascii=False), encoding="utf-8")
                dest = WEB_CACHE_DIR / snap_id
                old_dest = WEB_CACHE_DIR / f".old-{snap_id}"
                shutil.rmtree(old_dest, ignore_errors=True)
                if dest.exists():
                    os.replace(dest, old_dest)
                os.replace(tmp_dir, dest)
                shutil.rmtree(old_dest, ignore_errors=True)
                logger.log("INFO", "cache", f"Página web guardada offline: {clean_url} ({asset_count + 1} archivos, {total_bytes} B)")
        except Exception as exc:
            logger.log("WARN", "cache", f"No se pudo cachear web {clean_url}: {exc}")
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)
            with _WEB_CACHE_LOCK:
                _WEB_CACHE_INFLIGHT.discard(snap_id)

    threading.Thread(target=_job, daemon=True).start()
    return True


DOOHMAIN_CACHE_DIR = DATA_DIR / "cache" / "doohmain"
_DOOHMAIN_PATH_RE = re.compile(r"^(/webplayer/[A-Za-z0-9_-]+)(?:/(?:webplayer\.html|play/play\.html)?)?/?$")
_DOOHMAIN_SCENES_START_RE = re.compile(r"var\s+scenes\s*=\s*")
_DOOHMAIN_FOLDER_RE = re.compile(r"var\s+folder\s*=\s*['\"]([^'\"]+)['\"]\s*;")
_DOOHMAIN_DOURL_RE = re.compile(r"(?:window\.)?dourl\s*=\s*['\"]([^'\"]+)['\"]")
_DOOHMAIN_APIVERSION_RE = re.compile(r"(?:window\.)?apiversion\s*=\s*['\"]([^'\"]+)['\"]")
_DOOHMAIN_VIDEO_EXTS = {".mp4", ".webm", ".mov", ".m4v", ".mkv"}
_DOOHMAIN_MAX_VIDEO_BYTES = 250 * 1024 * 1024
_DOOHMAIN_CACHE: dict[str, dict] = {}
_DOOHMAIN_INFLIGHT: set[str] = set()
_DOOHMAIN_LOCK = threading.Lock()
_DOOHMAIN_TTL_SEC = 60
_DOOHMAIN_HEARTBEAT_SEC = 30.0


def _doohmain_base_url(raw_url: str) -> str:
    try:
        parsed = urlparse(raw_url)
    except Exception:
        return ""
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        return ""
    m = _DOOHMAIN_PATH_RE.match(parsed.path or "")
    if not m:
        return ""
    return f"{parsed.scheme}://{parsed.netloc}{m.group(1)}"


def _doohmain_safe_segment(val: str) -> bool:
    return bool(val) and ".." not in val and bool(re.fullmatch(r"[A-Za-z0-9._-]+", val))


def _doohmain_ensure_safe_video(dest: Path) -> bool:
    hw = read_json_safe(HW_PROFILE_PATH, {"max_res": "1280x720", "has_neon": True})
    max_long, max_short = _video_target_bounds(hw)
    if _probe_video_for_remux(dest, max_long):
        return False
    ffmpeg_bin = shutil.which("ffmpeg")
    if not ffmpeg_bin or hw.get("has_neon") is False:
        return False
    tmp_opt = dest.with_suffix(".opt.mp4")
    with _OPTIMIZE_LOCK:
        try:
            prio = _low_prio_prefix()
            cmd = [
                *prio, ffmpeg_bin, "-y", "-i", str(dest),
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "23",
                "-pix_fmt", "yuv420p", "-bf", "0",
                "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
                "-r", "30", "-shortest",
                "-vf", _video_scale_filter(max_long, max_short),
                "-movflags", "+faststart",
                "-c:a", "aac", "-b:a", "128k", "-ar", "48000", "-ac", "2",
                "-threads", "2",
                str(tmp_opt),
            ]
            proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
            if proc.returncode == 0 and tmp_opt.is_file() and tmp_opt.stat().st_size > 1024:
                os.replace(tmp_opt, dest)
                PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
                logger.log("INFO", "cache", f"Video Doohmain ajustado a <= {max_long}x{max_short} (H.264 yuv420p): {dest.name}")
                return True
        except Exception as exc:
            logger.log("WARN", "cache", f"No se pudo reescalar video Doohmain {dest.name}: {exc}")
        finally:
            tmp_opt.unlink(missing_ok=True)
    return False


def _doohmain_download_video(client: httpx.Client, base: str, folder: str, sc_id: str, filename: str, video_url: str, last_update: str) -> str:
    if not _is_safe_web_url(video_url):
        return ""
    DOOHMAIN_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    hw = read_json_safe(HW_PROFILE_PATH, {"max_res": "1280x720", "has_neon": True})
    max_long, _ = _video_target_bounds(hw)
    key = hashlib.sha256(f"{base}|{folder}|{sc_id}|{filename}".encode("utf-8")).hexdigest()[:16]
    safe_name = re.sub(r"[^A-Za-z0-9._-]", "_", filename)[:96]
    dest = DOOHMAIN_CACHE_DIR / f"{key}_{safe_name}"
    meta_path = DOOHMAIN_CACHE_DIR / f"{key}_{safe_name}.meta.json"
    meta = read_json_safe(meta_path, {}) if meta_path.is_file() else {}
    if dest.is_file() and dest.stat().st_size > 1024 and meta.get("url") == video_url and last_update and meta.get("last_update") == last_update:
        if int(meta.get("optimized_max_w") or 0) != max_long:
            _doohmain_ensure_safe_video(dest)
            write_json_atomic(meta_path, {**meta, "optimized_max_w": max_long})
        return str(dest)

    # Verifica encabezados para evitar descargas innecesarias cuando no cambió last_update
    etag = ""
    last_mod = ""
    try:
        head = client.head(video_url, headers={"User-Agent": "PiKiosk/1.0"})
        if head.status_code == 200:
            etag = (head.headers.get("etag") or "").strip()
            last_mod = (head.headers.get("last-modified") or "").strip()
            cl = int(head.headers.get("content-length") or 0)
            if cl > _DOOHMAIN_MAX_VIDEO_BYTES:
                return ""
            if dest.is_file() and dest.stat().st_size > 1024 and meta.get("url") == video_url:
                if (etag and meta.get("etag") == etag) or (last_mod and meta.get("last_modified") == last_mod):
                    if int(meta.get("optimized_max_w") or 0) != max_long:
                        _doohmain_ensure_safe_video(dest)
                        write_json_atomic(meta_path, {**meta, "optimized_max_w": max_long})
                    return str(dest)
    except Exception:
        if dest.is_file() and dest.stat().st_size > 1024 and meta.get("url") == video_url:
            return str(dest)

    tmp_path = dest.with_suffix(dest.suffix + ".tmp")
    total = 0
    try:
        with client.stream("GET", video_url, headers={"User-Agent": "PiKiosk/1.0"}, timeout=30.0) as resp:
            if resp.status_code != 200:
                return str(dest) if (dest.is_file() and dest.stat().st_size > 1024) else ""
            etag = (resp.headers.get("etag") or etag).strip()
            last_mod = (resp.headers.get("last-modified") or last_mod).strip()
            with open(tmp_path, "wb") as fh:
                for chunk in resp.iter_bytes(65536):
                    total += len(chunk)
                    if total > _DOOHMAIN_MAX_VIDEO_BYTES:
                        raise ValueError("video_too_large")
                    fh.write(chunk)
                fh.flush()
                os.fsync(fh.fileno())
        if total <= 1024:
            tmp_path.unlink(missing_ok=True)
            return str(dest) if (dest.is_file() and dest.stat().st_size > 1024) else ""
        os.replace(tmp_path, dest)
        _doohmain_ensure_safe_video(dest)
        write_json_atomic(meta_path, {
            "url": video_url,
            "etag": etag,
            "last_modified": last_mod,
            "content_length": total,
            "last_update": last_update,
            "optimized_max_w": max_long,
            "downloaded_at": time.time(),
        })
        logger.log("INFO", "cache", f"Video Doohmain cacheado para mpv: {safe_name} ({total} B)")
        return str(dest)
    except Exception as exc:
        tmp_path.unlink(missing_ok=True)
        logger.log("WARN", "cache", f"No se pudo descargar video Doohmain {safe_name}: {exc}")
        return str(dest) if (dest.is_file() and dest.stat().st_size > 1024) else ""


def _fetch_doohmain_state(raw_url: str) -> dict:
    base = _doohmain_base_url(raw_url)
    fallback = {
        "url": raw_url,
        "video_paths": [],
        "video_urls": [],
        "dourl": f"{base}/do.php" if base else "",
        "apiversion": "web",
        "scenes_sig": "",
        "ts": time.time(),
    }
    if not base or not _is_safe_web_url(base):
        return fallback
    play_url = f"{base}/play/play.html"
    try:
        with httpx.Client(follow_redirects=True, timeout=6.0, verify=False) as client:
            resp = client.get(play_url, headers={"User-Agent": "PiKiosk/1.0"})
            if resp.status_code != 200 or not resp.text:
                return fallback
            html = resp.text
            dm = _DOOHMAIN_DOURL_RE.search(html)
            dourl = f"{base}/do.php"
            if dm:
                cand_do = urljoin(play_url, dm.group(1).strip())
                if _is_safe_web_url(cand_do) and urlparse(cand_do).netloc == urlparse(base).netloc:
                    dourl = cand_do
            am = _DOOHMAIN_APIVERSION_RE.search(html)
            apiversion = (am.group(1).strip().lower() if am else "web") or "web"
            fallback["dourl"] = dourl
            fallback["apiversion"] = apiversion

            fm = _DOOHMAIN_FOLDER_RE.search(html)
            sm = _DOOHMAIN_SCENES_START_RE.search(html)
            if not fm or not sm:
                return fallback
            folder = fm.group(1).strip()
            if not _doohmain_safe_segment(folder):
                return fallback
            scenes_obj, _ = json.JSONDecoder().raw_decode(html, sm.end())
            if not isinstance(scenes_obj, dict):
                return fallback
            active_scenes: list[tuple[int, dict]] = []
            for k, v in scenes_obj.items():
                if not str(k).isdigit() or not isinstance(v, dict):
                    continue
                if str(v.get("deleted", "0")) == "1":
                    continue
                if not str(v.get("id", "")).strip():
                    continue
                try:
                    ord_num = int(v.get("ord", k))
                except Exception:
                    ord_num = int(k)
                active_scenes.append((ord_num, v))
            active_scenes.sort(key=lambda pair: pair[0])
            if not active_scenes or len(active_scenes) > 20:
                return fallback

            # Intentar resolver todas las escenas activas como videos puros (.mp4/.webm/etc.) para mpv
            video_paths: list[str] = []
            video_urls: list[str] = []
            sig_parts: list[str] = []
            all_videos = True
            for ord_num, sc in active_scenes:
                sc_id = str(sc.get("id", "")).strip()
                sc_type = str(sc.get("type", "scenes") or "scenes").strip()
                if not _doohmain_safe_segment(sc_id):
                    all_videos = False
                    break
                sc_dir = f"sc_{sc_id}_{ord_num}" if sc_type == "prog" else f"sc_{sc_id}"
                scene_json_url = f"{base}/play/{folder}/{sc_dir}/scene.json"
                if not _is_safe_web_url(scene_json_url):
                    all_videos = False
                    break
                s_resp = client.get(scene_json_url, headers={"User-Agent": "PiKiosk/1.0"})
                if s_resp.status_code != 200 or not s_resp.text:
                    all_videos = False
                    break
                s_data = s_resp.json()
                scene_meta = s_data.get("scene") if isinstance(s_data, dict) else {}
                scene_body = s_data.get("scene_data") if isinstance(s_data, dict) else {}
                objs = scene_body.get("objects") if isinstance(scene_body, dict) else None
                if not isinstance(objs, list):
                    all_videos = False
                    break
                visible = [o for o in objs if isinstance(o, dict) and not o.get("hide")]
                if len(visible) != 1 or str(visible[0].get("type", "")).strip().lower() != "videos":
                    all_videos = False
                    break
                v_obj = visible[0]
                v_name = str(v_obj.get("original") or v_obj.get("filename") or "").strip()
                if not _doohmain_safe_segment(v_name) or Path(v_name).suffix.lower() not in _DOOHMAIN_VIDEO_EXTS:
                    all_videos = False
                    break
                last_update = str((scene_meta or {}).get("last_update") or (scene_meta or {}).get("last_modified") or "")
                video_url = f"{base}/play/{folder}/{sc_dir}/{v_name}"
                local_vid = _doohmain_download_video(client, base, folder, sc_dir, v_name, video_url, last_update)
                if not local_vid:
                    all_videos = False
                    break
                video_paths.append(local_vid)
                video_urls.append(video_url)
                sig_parts.append(f"{sc_dir}:{v_name}:{last_update}")

            if all_videos and video_paths:
                return {
                    "url": raw_url,
                    "video_paths": video_paths,
                    "video_urls": video_urls,
                    "dourl": dourl,
                    "apiversion": apiversion,
                    "scenes_sig": "|".join(sig_parts),
                    "ts": time.time(),
                }

            # Fallback cuando la escena tiene HTML/widgets/texto: si es escena única, player.html directo
            if len(active_scenes) == 1:
                ord_num, sc = active_scenes[0]
                qs = urlencode({
                    "ord": str(ord_num),
                    "id": str(sc.get("id", "")),
                    "folder": folder,
                    "type": str(sc.get("type", "scenes") or "scenes"),
                })
                direct = f"{base}/play/player.html?{qs}"
                if _is_safe_web_url(direct):
                    return {
                        "url": direct,
                        "video_paths": [],
                        "video_urls": [],
                        "dourl": dourl,
                        "apiversion": apiversion,
                        "scenes_sig": f"html:{sc.get('id')}",
                        "ts": time.time(),
                    }
            return fallback
    except Exception as exc:
        logger.log("WARN", "player", f"No se pudo optimizar webplayer Doohmain: {exc}")
        return fallback


def _resolve_doohmain_state_sync(raw_url: str, force: bool = False) -> dict:
    if not _doohmain_base_url(raw_url):
        return {"url": raw_url, "video_paths": [], "video_urls": [], "dourl": "", "apiversion": "", "scenes_sig": "", "ts": time.time()}
    now = time.time()
    prev_sig = ""
    with _DOOHMAIN_LOCK:
        cached = _DOOHMAIN_CACHE.get(raw_url)
        if cached:
            prev_sig = str(cached.get("scenes_sig") or "")
            if not force and (now - float(cached.get("ts", 0) or 0)) < _DOOHMAIN_TTL_SEC:
                return cached
    state = _fetch_doohmain_state(raw_url)
    with _DOOHMAIN_LOCK:
        # Si la red falló temporalmente, conservar los videos cacheados previos si existen en disco
        prev = _DOOHMAIN_CACHE.get(raw_url)
        if not state.get("video_paths") and prev and prev.get("video_paths"):
            existing = [p for p in prev["video_paths"] if Path(p).is_file()]
            if len(existing) == len(prev["video_paths"]) and state.get("url") == raw_url:
                state = {**prev, "ts": time.time()}
        _DOOHMAIN_CACHE[raw_url] = state
    new_sig = str(state.get("scenes_sig") or "")
    if state.get("video_paths"):
        logger.log("INFO", "player", f"Doohmain optimizado en mpv nativo ({len(state['video_paths'])} video/s, sin parpadeo).")
    elif state.get("url") != raw_url:
        logger.log("INFO", "player", f"Webplayer de escena única detectado; URL directa: {state['url']}")
    if prev_sig and new_sig and new_sig != prev_sig:
        PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    return state


def _get_doohmain_state(raw_url: str, online: bool) -> dict:
    empty = {"url": raw_url, "video_paths": [], "video_urls": [], "dourl": "", "apiversion": "", "scenes_sig": "", "ts": 0.0}
    if not _doohmain_base_url(raw_url):
        return empty
    now = time.time()
    need_refresh = False
    resolved = empty
    with _DOOHMAIN_LOCK:
        cached = _DOOHMAIN_CACHE.get(raw_url)
        if cached:
            resolved = cached
            need_refresh = online and (now - float(cached.get("ts", 0) or 0)) >= _DOOHMAIN_TTL_SEC
        else:
            need_refresh = online
        if need_refresh and raw_url not in _DOOHMAIN_INFLIGHT:
            _DOOHMAIN_INFLIGHT.add(raw_url)
        else:
            need_refresh = False

    if need_refresh:
        def _job() -> None:
            try:
                _resolve_doohmain_state_sync(raw_url, force=True)
            finally:
                with _DOOHMAIN_LOCK:
                    _DOOHMAIN_INFLIGHT.discard(raw_url)

        threading.Thread(target=_job, daemon=True).start()

    v_paths = [p for p in (resolved.get("video_paths") or []) if p and Path(p).is_file()]
    if v_paths and len(v_paths) == len(resolved.get("video_paths") or []):
        return {**resolved, "video_paths": v_paths}
    return {**resolved, "video_paths": []}


def _fetch_doohmain_direct_url(raw_url: str) -> str:
    return str(_fetch_doohmain_state(raw_url).get("url") or raw_url)


def _resolve_doohmain_direct_url_sync(raw_url: str, force: bool = False) -> str:
    return str(_resolve_doohmain_state_sync(raw_url, force=force).get("url") or raw_url)


def _get_active_doohmain_url() -> str:
    if PAIRING_STATE.get("pairing_required") or PLAYER_STATE.get("paused") or PLAYER_STATE.get("mode") == "pairing":
        return ""
    if PLAYER_STATE.get("mode") == "url":
        raw_m = str(PLAYER_STATE.get("manual_url") or "")
        return raw_m if _doohmain_base_url(raw_m) else ""
    if PLAYER_STATE.get("mode") == "schedule":
        bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
        wifi = _get_wifi_status_fast()
        evaluated = evaluate_active_playlist(
            bundle,
            cache.manifest.get("entries", {}),
            cfg.get("timezone", "America/Argentina/Buenos_Aires"),
            bool(wifi.get("online", False)),
        )
        pl = evaluated.get("playlist") or []
        if pl:
            cur_it = pl[PLAYLIST_CURSOR["index"] % len(pl)]
            if cur_it.get("type") == "web":
                raw_s = str(cur_it.get("source_url") or cur_it.get("play_url") or "")
                return raw_s if _doohmain_base_url(raw_s) else ""
    return ""


def _doohmain_heartbeat_worker(stop_evt: threading.Event) -> None:
    # Replica pingPlayer() de playlist_player.js (cada 30s) cuando PiKiosk reproduce el video en mpv o player.html nativo
    if stop_evt.wait(3.0):
        return
    tz_name = cfg.get("timezone", "America/Argentina/Buenos_Aires")
    try:
        tz_info = ZoneInfo(tz_name)
    except Exception:
        tz_info = None
    while not stop_evt.is_set():
        try:
            raw_url = _get_active_doohmain_url()
            wifi = _get_wifi_status_fast()
            if raw_url and bool(wifi.get("online", False)):
                st = _get_doohmain_state(raw_url, True)
                dourl = str(st.get("dourl") or "")
                base = _doohmain_base_url(raw_url)
                apiversion = str(st.get("apiversion") or "web").lower()
                using_opt = bool(st.get("video_paths")) or ("/play/player.html?" in str(st.get("url") or ""))
                if using_opt and apiversion == "web" and dourl and base and _is_safe_web_url(dourl) and urlparse(dourl).netloc == urlparse(base).netloc:
                    now_dt = datetime.now(tz_info) if tz_info else datetime.now()
                    date_str = now_dt.strftime("%Y-%m-%d %H:%M:%S")
                    with httpx.Client(follow_redirects=False, timeout=6.0, verify=False) as client:
                        resp = client.get(
                            dourl,
                            params={"action": "player_active", "date": date_str, "_": str(int(time.time() * 1000))},
                            headers={"User-Agent": "PiKiosk/1.0"},
                        )
                    if resp.status_code == 200 and resp.text.strip().lower() == "reboot":
                        logger.log("INFO", "player", "Doohmain solicitó reboot/actualización; refrescando escena.")
                        _resolve_doohmain_state_sync(raw_url, force=True)
        except Exception:
            pass
        if stop_evt.wait(_DOOHMAIN_HEARTBEAT_SEC):
            return


def _resolve_web_play_url(url: str, online: bool) -> tuple[str, bool]:
    if not url or url.startswith("/widgets/"):
        return url, False
    dm_state = _get_doohmain_state(url, online)
    if dm_state.get("video_paths"):
        return url, (not online)
    meta = _get_web_cache_meta(url)
    if online:
        if not meta or (time.time() - float(meta.get("cached_at", 0) or 0)) >= _WEB_CACHE_TTL_SEC:
            _snapshot_web_url_async(url, force=False)
        return str(dm_state.get("url") or url), False
    if meta:
        return str(meta["local_url"]), True
    return url, False


def _ensure_rotated_videos_async(rot: int) -> None:
    if rot not in {90, 180, 270}:
        return

    def _job() -> None:
        ffmpeg_bin = shutil.which("ffmpeg")
        if not ffmpeg_bin:
            return
        hw = read_json_safe(HW_PROFILE_PATH, {"max_res": "1280x720", "has_neon": True})
        if hw.get("has_neon") is False:
            return
        rot_dir = DATA_DIR / "cache" / "rot"
        rot_dir.mkdir(parents=True, exist_ok=True)
        # Limitar resolución final a la pantalla ya rotada para máximo rendimiento en Pi 3B+
        max_long = 1920 if "1920" in str(hw.get("max_res", "")) else 1280
        if rot in {90, 270}:
            vf_rot = "transpose=1" if rot == 90 else "transpose=2"
            vf_scale = f"scale='min({max_long},iw)':'min({max_long},ih)':force_original_aspect_ratio=decrease,scale=trunc(iw/2)*2:trunc(ih/2)*2"
            vf = f"{vf_rot},{vf_scale}"
        else:
            vf = f"hflip,vflip,scale='min({max_long},iw)':-2"
        bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
        entries = cache.manifest.get("entries", {})
        prio = _low_prio_prefix()
        for a in bundle.get("assets", []):
            if a.get("type") != "video":
                continue
            aid = str(a.get("id", ""))
            entry = entries.get(aid) or {}
            src_str = str(entry.get("local_path", ""))
            if not src_str:
                continue
            src = Path(src_str)
            if not src.is_file():
                continue
            try:
                if src.stat().st_size > 120 * 1024 * 1024:
                    continue
            except Exception:
                continue
            dst = rot_dir / f"r{rot}_{src.name}"
            if dst.exists():
                try:
                    if dst.stat().st_mtime >= src.stat().st_mtime and dst.stat().st_size > 10240:
                        continue
                except Exception:
                    pass
            # Cancelar si el usuario cambió la rotación o activó rotación HW mientras tanto
            cur_rot = int(DISPLAY_SETTINGS.get("rotation", 0))
            if cur_rot != rot or bool(DISPLAY_SETTINGS.get("hw_rotated", False)):
                return
            tmp_out = DATA_DIR / "tmp" / f"r{rot}_{aid}.mp4"
            with _OPTIMIZE_LOCK:
                try:
                    cmd = [
                        *prio, ffmpeg_bin, "-y", "-i", str(src),
                        "-vf", vf,
                        "-c:v", "libx264", "-preset", "ultrafast", "-crf", "23",
                        "-pix_fmt", "yuv420p", "-bf", "0",
                        "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
                        "-r", "30", "-shortest",
                        "-movflags", "+faststart",
                        "-c:a", "aac", "-b:a", "128k", "-ar", "48000", "-ac", "2",
                        "-af", "aresample=async=1:first_pts=0",
                        "-threads", "2",
                        str(tmp_out),
                    ]
                    proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=360)
                    if proc.returncode == 0 and tmp_out.exists() and tmp_out.stat().st_size > 10240:
                        os.replace(tmp_out, dst)
                        logger.log("INFO", "display", f"Video pre-rotado {rot}° listo para mpv: {dst.name}")
                    else:
                        tmp_out.unlink(missing_ok=True)
                except Exception as exc:
                    tmp_out.unlink(missing_ok=True)
                    logger.log("WARN", "display", f"No se pudo pre-rotar {aid} ({rot}°): {exc}")

    threading.Thread(target=_job, daemon=True).start()


def _optimize_video_async(asset_id: str, file_path: Path) -> None:
    def _job() -> None:
        ffmpeg_bin = shutil.which("ffmpeg")
        if not ffmpeg_bin:
            _set_asset_optimized(asset_id, "skipped")
            return
        hw = read_json_safe(HW_PROFILE_PATH, {"max_res": "1280x720", "has_neon": True})
        if hw.get("has_neon") is False:
            _set_asset_optimized(asset_id, "skipped")
            return
        max_w, max_short = _video_target_bounds(hw)
        tmp_out = DATA_DIR / "tmp" / f"{asset_id}.opt.mp4"
        with _OPTIMIZE_LOCK:
            try:
                can_remux = _probe_video_for_remux(file_path, max_w)
                prio = _low_prio_prefix()
                if can_remux:
                    cmd = [
                        *prio, ffmpeg_bin, "-y", "-i", str(file_path),
                        "-c", "copy", "-shortest", "-movflags", "+faststart",
                        str(tmp_out),
                    ]
                    label = "Video remuxeado rápido (H.264 gapless)"
                else:
                    cmd = [
                        *prio, ffmpeg_bin, "-y", "-i", str(file_path),
                        "-c:v", "libx264", "-preset", "veryfast", "-crf", "23",
                        "-pix_fmt", "yuv420p", "-bf", "0",
                        "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
                        "-r", "30", "-shortest",
                        "-vf", _video_scale_filter(max_w, max_short),
                        "-movflags", "+faststart",
                        "-c:a", "aac", "-b:a", "128k", "-ar", "48000", "-ac", "2",
                        "-af", "aresample=async=1:first_pts=0",
                        "-threads", "2",
                        str(tmp_out),
                    ]
                    label = "Video optimizado H.264 loop sin cortes"
                proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
                if proc.returncode != 0 or not tmp_out.exists() or tmp_out.stat().st_size < 10240:
                    tmp_out.unlink(missing_ok=True)
                    _set_asset_optimized(asset_id, "skipped")
                    return
                new_final = file_path.with_suffix(".mp4")
                os.replace(tmp_out, new_final)
                _replace_optimized_asset(asset_id, file_path, new_final, label)
                cur_rot = int(DISPLAY_SETTINGS.get("rotation", 0))
                if cur_rot in {90, 180, 270} and not bool(DISPLAY_SETTINGS.get("hw_rotated", False)):
                    _ensure_rotated_videos_async(cur_rot)
            except Exception as exc:
                tmp_out.unlink(missing_ok=True)
                _set_asset_optimized(asset_id, "skipped")
                logger.log("WARN", "cache", f"No se pudo optimizar {asset_id}: {exc}")

    threading.Thread(target=_job, daemon=True).start()


def _optimize_image_async(asset_id: str, file_path: Path) -> None:
    def _job() -> None:
        try:
            from PIL import Image, ImageOps
        except Exception:
            _set_asset_optimized(asset_id, "skipped")
            return
        hw = read_json_safe(HW_PROFILE_PATH, {"max_res": "1280x720"})
        res_txt = str(hw.get("max_res", "1280x720"))
        if "3840" in res_txt:
            max_w, max_h = 3840, 2160
        elif "1920" in res_txt:
            max_w, max_h = 1920, 1080
        else:
            max_w, max_h = 1280, 720
        tmp_out = DATA_DIR / "tmp" / f"{asset_id}.opt{file_path.suffix.lower() or '.jpg'}"
        with _OPTIMIZE_LOCK:
            try:
                with Image.open(file_path) as im:
                    if getattr(im, "is_animated", False) and getattr(im, "n_frames", 1) > 1:
                        _set_asset_optimized(asset_id, "skipped")
                        return
                    im = ImageOps.exif_transpose(im)
                    w, h = im.size
                    ext = file_path.suffix.lower()
                    if w <= max_w and h <= max_h and file_path.stat().st_size <= 1_800_000:
                        _set_asset_optimized(asset_id, "done")
                        return
                    im.thumbnail((max_w, max_h), Image.Resampling.LANCZOS)
                    if ext == ".png":
                        im.save(tmp_out, format="PNG", optimize=True)
                    elif ext == ".webp":
                        im.save(tmp_out, format="WEBP", quality=85, method=4)
                    else:
                        if im.mode not in ("RGB", "L"):
                            im = im.convert("RGB")
                        tmp_out = tmp_out.with_suffix(".jpg")
                        im.save(tmp_out, format="JPEG", quality=85, optimize=True, progressive=True)
                if not tmp_out.exists() or tmp_out.stat().st_size >= file_path.stat().st_size:
                    tmp_out.unlink(missing_ok=True)
                    _set_asset_optimized(asset_id, "done")
                    return
                new_final = file_path.with_suffix(tmp_out.suffix)
                os.replace(tmp_out, new_final)
                _replace_optimized_asset(asset_id, file_path, new_final, f"Imagen redimensionada ({w}x{h} -> max {max_w}x{max_h})")
            except Exception as exc:
                tmp_out.unlink(missing_ok=True)
                _set_asset_optimized(asset_id, "skipped")
                logger.log("WARN", "cache", f"No se pudo optimizar imagen {asset_id}: {exc}")

    threading.Thread(target=_job, daemon=True).start()


def _set_asset_optimized(asset_id: str, status: str) -> None:
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    changed = False
    for a in bundle.get("assets", []):
        if a.get("id") == asset_id:
            a["optimized"] = status
            changed = True
    if changed:
        write_json_atomic(SCHEDULE_PATH, bundle, backup=False)


def _build_pairing_info(wifi: dict | None = None) -> dict:
    _renew_token_if_needed()
    if wifi is None:
        wifi = _get_wifi_status_fast()
    tunnel = read_json_safe(TUNNEL_STATE, {"status": "stopped", "public_url": ""})
    local_ip = _detect_local_ip(str(wifi.get("ip") or ""))
    port = int(cfg.get("http_port", 8080))
    local_base_url = f"http://{local_ip}:{port}"
    local_url = f"{local_base_url}/?t={PAIRING_STATE['token']}"
    remote_url = f"{tunnel['public_url']}/?t={PAIRING_STATE['token']}" if tunnel.get("public_url") else ""
    return {
        "pairing_required": PAIRING_STATE["pairing_required"],
        "hostname": cfg.get("hostname", "rpi-kiosk"),
        "ip": local_ip,
        "port": port,
        "online": bool(wifi.get("online", False)),
        "local_base_url": local_base_url,
        "qr_url": remote_url or local_base_url,
        "local_url": local_url,
        "remote_url": remote_url,
        "ap_ssid": cfg.get("ap_fallback", {}).get("ssid", "RPi-Kiosk-Setup"),
        "expires_at": PAIRING_STATE["expires_at"],
    }


def _renew_token_if_needed() -> None:
    if int(time.time()) >= PAIRING_STATE["expires_at"]:
        PAIRING_STATE["token"] = secrets.token_urlsafe(18)
        PAIRING_STATE["expires_at"] = int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600)


def _ensure_base_schedule(bundle: dict) -> dict:
    if not bundle.get("schedules"):
        bundle["schedules"] = [{
            "id": "sch-base",
            "name": "Agenda Base",
            "priority": "base",
            "days": [0, 1, 2, 3, 4, 5, 6],
            "start_time": "00:00",
            "end_time": "23:59",
            "start_date": "2026-01-01",
            "end_date": "2035-12-31",
            "enabled": True,
            "asset_ids": [],
        }]
    return bundle


# --- Acceso directo en red local (sin bloqueo de contraseña) ---
@app.post("/api/auth/login")
def auth_login(body: LoginRequest, request: Request):
    user = (body.username or "local").strip() or "local"
    token, expires_at = create_session_token(user, ttl_seconds=SESSION_TTL)
    return {"ok": True, "username": user, "token": token, "expires_at": expires_at}


@app.get("/api/auth/me")
def auth_me(user: str = Depends(require_auth)):
    return {"ok": True, "username": user}


# --- Salud embebida y estado público mínimo ---
@app.get("/api/health")
def health():
    return {"ok": True, "device_id": cfg.get("device_id"), "group_tag": cfg.get("group_tag", ""), "time": int(time.time())}


@app.get("/api/system/health")
def system_health():
    mem_total = mem_avail = 0
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemTotal:"):
                mem_total = int(line.split()[1]) // 1024
            elif line.startswith("MemAvailable:"):
                mem_avail = int(line.split()[1]) // 1024
    except OSError:
        pass
    temp_c = _HW_CACHE.get("temp_c")
    throttled = _HW_CACHE.get("throttled", "N/A")
    usage = shutil.disk_usage(DATA_DIR)
    uptime_sec = 0
    try:
        uptime_sec = int(float(Path("/proc/uptime").read_text().split()[0]))
    except OSError:
        pass
    return {
        "cpu_temp_c": temp_c,
        "throttled": throttled,
        "ram_total_mb": mem_total,
        "ram_available_mb": mem_avail,
        "disk_free_mb": usage.free // (1024 * 1024),
        "disk_total_mb": usage.total // (1024 * 1024),
        "uptime_seconds": uptime_sec,
        "display": DISPLAY_SETTINGS,
    }


@app.get("/api/pairing/qr.svg")
def pairing_qr_svg():
    pairing = _build_pairing_info()
    target_url = pairing["qr_url"]
    try:
        import qrcode
        import qrcode.image.svg

        qr = qrcode.QRCode(
            version=None,
            error_correction=qrcode.constants.ERROR_CORRECT_M,
            box_size=12,
            border=2,
        )
        qr.add_data(target_url)
        qr.make(fit=True)
        img = qr.make_image(image_factory=qrcode.image.svg.SvgPathImage)
        buf = io.BytesIO()
        img.save(buf)
        svg_bytes = buf.getvalue()
        return Response(content=svg_bytes, media_type="image/svg+xml", headers={"Cache-Control": "no-store"})
    except Exception as exc:
        logger.log("WARN", "player", f"No se pudo generar QR SVG: {exc}")
        fallback_svg = (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 280 280">'
            f'<rect width="280" height="280" fill="#ffffff"/>'
            f'<text x="140" y="132" text-anchor="middle" font-family="sans-serif" font-size="14" fill="#0f172a">Abre en tu navegador:</text>'
            f'<text x="140" y="156" text-anchor="middle" font-family="monospace" font-size="13" font-weight="bold" fill="#0d6e52">{target_url}</text>'
            f'</svg>'
        )
        return Response(content=fallback_svg, media_type="image/svg+xml", headers={"Cache-Control": "no-store"})


@app.get("/api/status")
def status():
    hw = read_json_safe(HW_PROFILE_PATH, {})
    tunnel = read_json_safe(TUNNEL_STATE, {"status": "stopped", "public_url": ""})
    wifi = _get_wifi_status_fast()
    pairing = _build_pairing_info(wifi)
    ota = read_json_safe(OTA_STATUS_PATH, {"commit": "—", "message": "Pendiente"})
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    evaluated = evaluate_active_playlist(
        bundle,
        cache.manifest.get("entries", {}),
        cfg.get("timezone", "America/Argentina/Buenos_Aires"),
        pairing["online"],
    )

    return {
        "device_id": cfg.get("device_id"),
        "group_tag": cfg.get("group_tag", ""),
        "auth_users": ALLOWED_USERS,
        "hardware": hw,
        "wifi": {**wifi, "ip": pairing["ip"], "online": pairing["online"]},
        "tunnel": tunnel,
        "ota": ota,
        "display": DISPLAY_SETTINGS,
        "pairing": pairing,
        "cache": {
            "count": len(cache.manifest.get("entries", {})),
            "used_mb": round(cache._total_cached_bytes() / (1024 * 1024), 2),
            "max_mb": cfg.get("cache", {}).get("max_mb", 2048),
        },
        "schedule": evaluated,
    }


# --- Detección automática X-Frame-Options / CSP ---
async def _probe_url_headers(url: str) -> dict:
    if url.startswith("/widgets/") or url.startswith("/packs/") or url.startswith("/cache/"):
        return {
            "ok": True,
            "embed_mode": "iframe",
            "iframe_blocked": False,
            "reason": "Contenido local compatible con vista embebida.",
        }
    blocked = False
    reason = "Compatible con vista embebida (iframe)."
    try:
        async with httpx.AsyncClient(follow_redirects=True, timeout=6.0, verify=False) as client:
            resp = await client.head(url)
            if resp.status_code >= 400 or resp.status_code == 405:
                resp = await client.get(url)
            xfo = resp.headers.get("x-frame-options", "").lower()
            csp = resp.headers.get("content-security-policy", "").lower()
            if "deny" in xfo or "sameorigin" in xfo:
                blocked = True
                reason = f"Bloquea iframe (X-Frame-Options: {xfo}). Se abrirá en navegador nativo."
            elif "frame-ancestors" in csp and "'none'" in csp:
                blocked = True
                reason = "Bloquea iframe (CSP frame-ancestors 'none'). Se abrirá en navegador nativo."
            elif "frame-ancestors" in csp and "*" not in csp:
                blocked = True
                reason = "CSP restringe frame-ancestors. Se abrirá en navegador nativo."
    except Exception as exc:
        reason = f"No se pudo verificar cabeceras ({exc}). Se abrirá en navegador nativo por seguridad."
        blocked = True
    return {"ok": True, "embed_mode": "chromium_native" if blocked else "iframe", "iframe_blocked": blocked, "reason": reason}


@app.post("/api/url/probe")
async def probe_url(body: UrlProbeRequest, _user: str = Depends(require_auth)):
    return await _probe_url_headers(body.url)


def _etag_json_response(request: Request, payload: dict) -> Response:
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    etag = '"' + hashlib.md5(raw).hexdigest() + '"'
    inm = request.headers.get("if-none-match", "")
    headers = {"ETag": etag, "Cache-Control": "no-cache"}
    if inm and inm.strip() == etag:
        return Response(status_code=304, headers=headers)
    return Response(content=raw, media_type="application/json", headers=headers)


# --- Control de reproducción ---
@app.get("/api/player/state")
def player_state(request: Request):
    wifi = _get_wifi_status_fast()
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    evaluated = evaluate_active_playlist(
        bundle,
        cache.manifest.get("entries", {}),
        cfg.get("timezone", "America/Argentina/Buenos_Aires"),
        bool(wifi.get("online", False)),
    )
    pl = evaluated["playlist"]
    video_paths = [str(it.get("local_path", "")) for it in pl if it.get("type") == "video" and it.get("local_path") and Path(str(it.get("local_path", ""))).is_file()]
    image_paths = [str(it.get("local_path", "")) for it in pl if it.get("type") == "image" and it.get("local_path") and Path(str(it.get("local_path", ""))).is_file()]
    media_paths = [str(it.get("local_path", "")) for it in pl if it.get("type") in {"video", "image"} and it.get("local_path") and Path(str(it.get("local_path", ""))).is_file()]
    all_local_videos = bool(pl) and len(video_paths) == len(pl)
    all_local_images = bool(pl) and len(image_paths) == len(pl)
    img_dur = next((int(it.get("duration_sec", 12) or 12) for it in pl if it.get("type") == "image"), 12)
    pairing = _build_pairing_info(wifi)
    online_now = bool(wifi.get("online", False))
    cached_web_url = ""
    resolved_url = ""
    native_url = ""
    doohmain_mpv = False
    if not PAIRING_STATE["pairing_required"] and PLAYER_STATE.get("mode") == "url" and PLAYER_STATE.get("manual_url"):
        raw_m = str(PLAYER_STATE["manual_url"])
        dm_st = _get_doohmain_state(raw_m, online_now)
        if dm_st.get("video_paths"):
            video_paths = list(dm_st["video_paths"])
            media_paths = list(dm_st["video_paths"])
            all_local_videos = True
            doohmain_mpv = True
            resolved_url = raw_m
        else:
            resolved_u, is_off = _resolve_web_play_url(raw_m, online_now)
            resolved_url = resolved_u
            if is_off:
                cached_web_url = resolved_u
            elif resolved_u != raw_m and "/play/player.html?" in resolved_u:
                native_url = resolved_u
    elif not PAIRING_STATE["pairing_required"] and PLAYER_STATE.get("mode") == "schedule" and pl:
        cur_it = pl[PLAYLIST_CURSOR["index"] % len(pl)]
        if cur_it.get("type") == "web":
            raw_s = str(cur_it.get("source_url") or cur_it.get("play_url") or "")
            if raw_s and not raw_s.startswith("/widgets/"):
                dm_st = _get_doohmain_state(raw_s, online_now)
                if dm_st.get("video_paths"):
                    video_paths = list(dm_st["video_paths"])
                    media_paths = list(dm_st["video_paths"])
                    all_local_videos = True
                    doohmain_mpv = True
                    resolved_url = raw_s
                else:
                    resolved_u, is_off = _resolve_web_play_url(raw_s, online_now)
                    resolved_url = resolved_u
                    if is_off:
                        cached_web_url = resolved_u
                    elif resolved_u != raw_s and "/play/player.html?" in resolved_u:
                        native_url = resolved_u
    payload = {
        **PLAYER_STATE,
        "pairing_required": PAIRING_STATE["pairing_required"],
        "cursor": PLAYLIST_CURSOR["index"],
        "online": online_now,
        "cached_web_url": cached_web_url,
        "resolved_url": resolved_url,
        "native_url": native_url,
        "doohmain_mpv": doohmain_mpv,
        "all_local_videos": all_local_videos,
        "all_local_images": all_local_images,
        "image_duration_sec": max(3, img_dur),
        "playlist_paths": video_paths if all_local_videos else [],
        "media_paths": media_paths,
        "pairing_ip": pairing.get("ip", "192.168.42.1"),
        "pairing_url": pairing.get("local_base_url", "http://192.168.42.1:8080"),
        "pairing_hostname": pairing.get("hostname", "rpi-kiosk"),
        "ap_ssid": pairing.get("ap_ssid", ""),
        "rotation": int(DISPLAY_SETTINGS.get("rotation", 0)),
        "scale": float(DISPLAY_SETTINGS.get("scale", 1.0)),
        "rotation_mode": str(DISPLAY_SETTINGS.get("rotation_mode", "auto")),
        "hw_rotated": bool(_display_public().get("hw_rotated", False)),
    }
    return _etag_json_response(request, payload)


@app.post("/api/player/control")
async def player_control(body: PlayerControlRequest, _user: str = Depends(require_auth)):
    act = body.action
    probe_info = None
    if act == "pause":
        PLAYER_STATE["paused"] = True
    elif act == "play":
        PLAYER_STATE["paused"] = False
        PAIRING_STATE["pairing_required"] = False
    elif act == "mute":
        PLAYER_STATE["muted"] = True
    elif act == "unmute":
        PLAYER_STATE["muted"] = False
    elif act == "next":
        PLAYLIST_CURSOR["index"] += 1
        PLAYER_STATE["paused"] = False
    elif act == "prev":
        PLAYLIST_CURSOR["index"] = max(0, PLAYLIST_CURSOR["index"] - 1)
        PLAYER_STATE["paused"] = False
    elif act == "reload":
        PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
        active_dm = _get_active_doohmain_url()
        if active_dm:
            threading.Thread(target=_resolve_doohmain_state_sync, args=(active_dm, True), daemon=True).start()
        if PLAYER_STATE.get("mode") == "url" and PLAYER_STATE.get("manual_url"):
            _snapshot_web_url_async(str(PLAYER_STATE["manual_url"]), force=True)
    elif act == "set_mode" and body.mode:
        PLAYER_STATE["mode"] = body.mode
        PAIRING_STATE["pairing_required"] = (body.mode == "pairing")
        if body.mode == "schedule":
            PLAYER_STATE["paused"] = False
        PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    elif act == "play_asset" and body.asset_id:
        bundle = _ensure_base_schedule(read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []}))
        target = next((a for a in bundle.get("assets", []) if a.get("id") == body.asset_id), None)
        if not target:
            raise HTTPException(status_code=404, detail="Contenido no encontrado.")
        if target.get("type") == "web":
            # Los links web no tienen duración: se reproducen de forma continua y se cachean para uso offline
            PLAYER_STATE["manual_url"] = target["source_url"]
            PLAYER_STATE["manual_title"] = target.get("title") or target["source_url"]
            PLAYER_STATE["manual_embed_mode"] = target.get("embed_mode", "iframe")
            PLAYER_STATE["mode"] = "url"
            PLAYER_STATE["paused"] = False
            PAIRING_STATE["pairing_required"] = False
            PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
            _snapshot_web_url_async(target["source_url"], force=False)
            if _doohmain_base_url(target["source_url"]):
                threading.Thread(target=_resolve_doohmain_direct_url_sync, args=(target["source_url"], True), daemon=True).start()
        else:
            base_rule = bundle["schedules"][0]
            if body.asset_id not in base_rule.get("asset_ids", []):
                base_rule.setdefault("asset_ids", []).append(body.asset_id)
                write_json_atomic(SCHEDULE_PATH, bundle, backup=True)
            wifi = _get_wifi_status_fast()
            evaluated = evaluate_active_playlist(
                bundle,
                cache.manifest.get("entries", {}),
                cfg.get("timezone", "America/Argentina/Buenos_Aires"),
                bool(wifi.get("online", False)),
            )
            pl = evaluated["playlist"]
            target_idx = next((i for i, item in enumerate(pl) if item.get("id") == body.asset_id), 0)
            PLAYLIST_CURSOR["index"] = target_idx
            PLAYER_STATE["mode"] = "schedule"
            PLAYER_STATE["paused"] = False
            PAIRING_STATE["pairing_required"] = False
            PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    elif act == "set_url":
        url = (body.url or "").strip()
        if not url:
            raise HTTPException(status_code=400, detail="Ingresa una URL válida.")
        if not (url.startswith("http://") or url.startswith("https://") or url.startswith("/widgets/")):
            url = "https://" + url
        title = (body.title or url).strip()

        direct_url = await asyncio.to_thread(_resolve_doohmain_direct_url_sync, url, True) if _doohmain_base_url(url) else url
        resolved_mode = body.embed_mode
        if url.startswith("/widgets/"):
            resolved_mode = "iframe"
        elif direct_url != url and "/play/player.html?" in direct_url:
            # player.js de Doohmain accede a window.parent; debe abrirse en Chromium nativo (sin iframe cross-origin)
            resolved_mode = "chromium_native"
            probe_info = {
                "ok": True,
                "embed_mode": "chromium_native",
                "iframe_blocked": True,
                "direct_url": direct_url,
                "reason": "Escena única optimizada en modo nativo (sin parpadeo negro ni bloqueo de iframe).",
            }
        elif resolved_mode != "chromium_native":
            probe_info = await _probe_url_headers(direct_url)
            resolved_mode = probe_info["embed_mode"]

        PLAYER_STATE["manual_url"] = url
        PLAYER_STATE["manual_title"] = title
        PLAYER_STATE["manual_embed_mode"] = resolved_mode
        PLAYER_STATE["mode"] = "url"
        PLAYER_STATE["paused"] = False
        PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
        PAIRING_STATE["pairing_required"] = False
        if not url.startswith("/widgets/"):
            _snapshot_web_url_async(url, force=True)

        if body.add_to_schedule:
            bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
            new_id = f"web-{secrets.token_hex(3)}"
            bundle.setdefault("assets", []).append({
                "id": new_id,
                "title": title,
                "type": "widget" if url.startswith("/widgets/") else "web",
                "source_url": url,
                "duration_sec": (body.duration_sec or 20) if url.startswith("/widgets/") else 0,
                "sha256": "",
                "muted": PLAYER_STATE["muted"],
                "embed_mode": resolved_mode,
            })
            if not bundle.get("schedules"):
                bundle["schedules"] = [{
                    "id": "sch-base",
                    "name": "Agenda Base",
                    "priority": "base",
                    "days": [0, 1, 2, 3, 4, 5, 6],
                    "start_time": "00:00",
                    "end_time": "23:59",
                    "start_date": "2026-01-01",
                    "end_date": "2035-12-31",
                    "enabled": True,
                    "asset_ids": [new_id],
                }]
            else:
                bundle["schedules"][0].setdefault("asset_ids", []).append(new_id)
            write_json_atomic(SCHEDULE_PATH, bundle, backup=True)

    _save_player_state()
    logger.log("INFO", "player", f"Control aplicado: {act} (mode={PLAYER_STATE.get('mode')}, embed={PLAYER_STATE.get('manual_embed_mode')})")
    return {"ok": True, "state": PLAYER_STATE, "probe": probe_info}


@app.get("/api/player/current")
def player_current(request: Request, advance: bool = False):
    if PAIRING_STATE["pairing_required"] or PLAYER_STATE.get("mode") == "pairing":
        payload = {
            "pairing_required": True,
            "reason": "manual_pairing",
            "pairing": _build_pairing_info(),
            "item": None,
            "next_item": None,
            "playlist_length": 0,
            "control": PLAYER_STATE,
            "display": _display_public(),
        }
        return _etag_json_response(request, payload) if not advance else JSONResponse(payload)

    if PLAYER_STATE.get("mode") == "url" and PLAYER_STATE.get("manual_url"):
        wifi = _get_wifi_status_fast()
        online_now = bool(wifi.get("online", False))
        raw_url = str(PLAYER_STATE["manual_url"])
        dm_st = _get_doohmain_state(raw_url, online_now)
        dm_vids = list(dm_st.get("video_paths") or [])
        play_url, is_offline_cached = _resolve_web_play_url(raw_url, online_now)
        cache_meta = _get_web_cache_meta(raw_url)
        embed_out = "mpv_native" if dm_vids else ("iframe" if is_offline_cached else ("chromium_native" if (play_url != raw_url and "/play/player.html?" in play_url) else PLAYER_STATE.get("manual_embed_mode", "iframe")))
        payload = {
            "pairing_required": False,
            "fallback": is_offline_cached,
            "online": online_now,
            "playlist_length": 1,
            "index": 0,
            "control": PLAYER_STATE,
            "item": {
                "id": "manual-url",
                "title": PLAYER_STATE.get("manual_title") or raw_url,
                "type": "widget" if raw_url.startswith("/widgets/") else "web",
                "play_url": play_url,
                "source_url": raw_url,
                "embed_mode": embed_out,
                "mpv_paths": dm_vids,
                "offline_cached": is_offline_cached,
                "web_cache": cache_meta,
                "duration_sec": 0,
                "muted": PLAYER_STATE.get("muted", True),
            },
            "next_item": None,
            "local_path": dm_vids[0] if dm_vids else "",
            "display": _display_public(),
        }
        return _etag_json_response(request, payload) if not advance else JSONResponse(payload)

    wifi = _get_wifi_status_fast()
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    evaluated = evaluate_active_playlist(
        bundle,
        cache.manifest.get("entries", {}),
        cfg.get("timezone", "America/Argentina/Buenos_Aires"),
        bool(wifi.get("online", False)),
    )
    playlist = evaluated["playlist"]
    if not playlist:
        payload = {
            "pairing_required": True,
            "reason": "no_content",
            "pairing": _build_pairing_info(wifi),
            "item": None,
            "next_item": None,
            "playlist_length": 0,
            "control": PLAYER_STATE,
            "display": _display_public(),
        }
        return _etag_json_response(request, payload) if not advance else JSONResponse(payload)

    if advance and not PLAYER_STATE.get("paused", False) and len(playlist) > 1:
        PLAYLIST_CURSOR["index"] = (PLAYLIST_CURSOR["index"] + 1) % len(playlist)

    idx = PLAYLIST_CURSOR["index"] % len(playlist)
    nxt = (idx + 1) % len(playlist)
    online_now = bool(wifi.get("online", False))
    item = {**playlist[idx], "muted": PLAYER_STATE.get("muted", True)}
    is_offline_cached = False
    if item.get("type") == "web":
        raw_url = str(item.get("source_url") or item.get("play_url") or "")
        if raw_url and not raw_url.startswith("/widgets/"):
            dm_st = _get_doohmain_state(raw_url, online_now)
            dm_vids = list(dm_st.get("video_paths") or [])
            play_url, is_offline_cached = _resolve_web_play_url(raw_url, online_now)
            item["source_url"] = raw_url
            item["play_url"] = play_url
            item["offline_cached"] = is_offline_cached
            item["web_cache"] = _get_web_cache_meta(raw_url)
            if dm_vids:
                item["embed_mode"] = "mpv_native"
                item["mpv_paths"] = dm_vids
                item["local_path"] = dm_vids[0]
            elif is_offline_cached:
                item["embed_mode"] = "iframe"
            elif play_url != raw_url and "/play/player.html?" in play_url:
                item["embed_mode"] = "chromium_native"
    cache.touch(item["id"])
    payload = {
        "pairing_required": False,
        "fallback": is_offline_cached,
        "online": online_now,
        "playlist_length": len(playlist),
        "index": idx,
        "control": PLAYER_STATE,
        "display": _display_public(),
        "item": item,
        "next_item": playlist[nxt] if len(playlist) > 1 else None,
        "local_path": item.get("local_path", ""),
    }
    return _etag_json_response(request, payload) if not advance else JSONResponse(payload)


# --- Subida directa de archivos locales (drag & drop) ---
@app.post("/api/media/upload")
async def upload_media(file: UploadFile = File(...), _user: str = Depends(require_auth)):
    try:
        saved = await cache.save_uploaded_file(file.filename or "medio.bin", file)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    bundle = _ensure_base_schedule(read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []}))
    had_assets = len(bundle.get("assets", [])) > 0
    bundle.setdefault("assets", []).append({
        "id": saved["id"],
        "title": saved["title"],
        "type": saved["type"],
        "source_url": saved["local_url"],
        "duration_sec": 12 if saved["type"] == "image" else 15,
        "sha256": saved["sha256"],
        "muted": PLAYER_STATE.get("muted", True),
        "embed_mode": "iframe",
        "optimized": "pending" if saved["type"] in {"video", "image"} else "",
    })
    bundle["schedules"][0].setdefault("asset_ids", []).append(saved["id"])
    write_json_atomic(SCHEDULE_PATH, bundle, backup=True)

    entry = cache.manifest.get("entries", {}).get(saved["id"], {})
    if entry.get("local_path"):
        if saved["type"] == "video":
            _optimize_video_async(saved["id"], Path(entry["local_path"]))
        elif saved["type"] == "image":
            _optimize_image_async(saved["id"], Path(entry["local_path"]))

    # Si estaba esperando el primer contenido (QR) o en pausa de bienvenida, iniciar el loop de inmediato
    if not had_assets or PAIRING_STATE.get("pairing_required") or PLAYER_STATE.get("mode") == "pairing":
        PAIRING_STATE["pairing_required"] = False
        PLAYER_STATE["mode"] = "schedule"
        PLAYER_STATE["paused"] = False
        PLAYLIST_CURSOR["index"] = max(0, len(bundle["schedules"][0]["asset_ids"]) - 1)
        PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
        _save_player_state()

    return {"ok": True, "asset": saved, "auto_started": not had_assets, "optimizing": saved["type"] in {"video", "image"}}


@app.delete("/api/media/{asset_id}")
def delete_media(asset_id: str, _user: str = Depends(require_auth)):
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    bundle["assets"] = [a for a in bundle.get("assets", []) if a.get("id") != asset_id]
    for r in bundle.get("schedules", []):
        r["asset_ids"] = [aid for aid in r.get("asset_ids", []) if aid != asset_id]
    write_json_atomic(SCHEDULE_PATH, bundle, backup=True)
    cache.remove_entry(asset_id)
    if not bundle["assets"]:
        PAIRING_STATE["pairing_required"] = True
    PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    _save_player_state()
    logger.log("INFO", "cache", f"Activo eliminado: {asset_id}")
    return {"ok": True}


# --- Wi-Fi ---
@app.get("/api/wifi/scan")
def wifi_scan():
    return _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "scan"])


@app.post("/api/wifi/connect")
def wifi_connect(body: WifiConnectRequest, _user: str = Depends(require_auth)):
    logger.log("INFO", "wifi", f"Intentando conectar a SSID {body.ssid}")
    res = _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "connect", body.ssid, body.password], timeout=55)
    try:
        _refresh_wifi_cache_once()
    except Exception:
        pass
    host = str(cfg.get("hostname") or socket.gethostname() or "rpi-kiosk")
    port = int(cfg.get("http_port", 8080))
    if isinstance(res, dict):
        res["hostname_url"] = f"http://{host}.local:{port}"
    return res


@app.get("/api/wifi/country")
def wifi_country_get():
    return _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "country-get"], timeout=10)


@app.post("/api/wifi/country")
def wifi_country_set(body: WifiCountryRequest, _user: str = Depends(require_auth)):
    res = _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "country-set", body.country], timeout=15)
    logger.log("INFO", "wifi", f"País regulatorio Wi-Fi configurado: {body.country}")
    return res


@app.get("/api/system/diagnostics")
def system_diagnostics():
    wifi_d = _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "diag"], timeout=10)
    disp_d = _run_json_cmd(["sudo", "-n", DISPLAY_SCRIPT, "diag"], timeout=10)
    hw = read_json_safe(HW_PROFILE_PATH, {})
    usage = shutil.disk_usage(DATA_DIR)
    mem_total = mem_avail = 0
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemTotal:"):
                mem_total = int(line.split()[1]) // 1024
            elif line.startswith("MemAvailable:"):
                mem_avail = int(line.split()[1]) // 1024
    except OSError:
        pass
    return {
        "ok": True,
        "hostname": str(cfg.get("hostname") or socket.gethostname() or "rpi-kiosk"),
        "http_port": int(cfg.get("http_port", 8080)),
        "hardware": hw,
        "cpu_temp_c": _HW_CACHE.get("temp_c"),
        "throttled": _HW_CACHE.get("throttled", "N/A"),
        "ram_available_mb": mem_avail,
        "ram_total_mb": mem_total,
        "disk_free_mb": usage.free // (1024 * 1024),
        "wifi": wifi_d,
        "display": disp_d,
        "display_settings": _display_public(),
    }


# --- Agenda visual ---
@app.get("/api/schedule")
def get_schedule():
    return read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})


@app.put("/api/schedule")
async def put_schedule(bundle: ScheduleBundle, _user: str = Depends(require_auth)):
    payload = bundle.model_dump()
    write_json_atomic(SCHEDULE_PATH, payload, backup=True)
    PAIRING_STATE["pairing_required"] = False
    logger.log("INFO", "scheduler", f"Agenda guardada atómicamente ({len(payload['schedules'])} reglas)")
    pinned = {aid for r in payload["schedules"] if r.get("priority") == "urgent_override" for aid in r.get("asset_ids", [])}
    sync_results = {}
    for asset in payload["assets"]:
        sync_results[asset["id"]] = await cache.sync_asset(asset, pinned_ids=pinned)
    return {"ok": True, "sync": sync_results}


# --- Pantalla: rotación, HDMI-CEC, captura en vivo y reinicio ---
@app.get("/api/system/display")
def get_display():
    return {"ok": True, "display": DISPLAY_SETTINGS}


@app.post("/api/system/display")
def update_display(body: DisplaySettingsRequest, _user: str = Depends(require_auth)):
    rotate_changed = (body.rotation is not None) or (body.scale is not None) or (body.rotation_mode is not None)
    reboot_changed = (body.weekly_reboot_day is not None) or (body.weekly_reboot_time is not None)

    if body.rotation is not None:
        DISPLAY_SETTINGS["rotation"] = body.rotation
    if body.scale is not None:
        DISPLAY_SETTINGS["scale"] = body.scale
    if body.rotation_mode is not None:
        DISPLAY_SETTINGS["rotation_mode"] = body.rotation_mode
    if body.cec_enabled is not None:
        DISPLAY_SETTINGS["cec_enabled"] = body.cec_enabled
    if body.display_on_time is not None:
        DISPLAY_SETTINGS["display_on_time"] = body.display_on_time
    if body.display_off_time is not None:
        DISPLAY_SETTINGS["display_off_time"] = body.display_off_time
    if body.weekly_reboot_day is not None:
        DISPLAY_SETTINGS["weekly_reboot_day"] = body.weekly_reboot_day
    if body.weekly_reboot_time is not None:
        DISPLAY_SETTINGS["weekly_reboot_time"] = body.weekly_reboot_time

    write_json_atomic(DISPLAY_STATE_PATH, DISPLAY_SETTINGS, backup=False)

    rot_val = int(DISPLAY_SETTINGS.get("rotation", 0))
    scale_val = float(DISPLAY_SETTINGS.get("scale", 1.0))
    mode_val = str(DISPLAY_SETTINGS.get("rotation_mode", "auto"))
    rot_res: dict = {}
    if rotate_changed:
        try:
            proc = subprocess.run(
                ["sudo", "-n", DISPLAY_SCRIPT, "rotate", str(rot_val), str(scale_val), mode_val],
                capture_output=True, text=True, timeout=15, check=False,
            )
            raw_out = (proc.stdout or "").strip()
            if raw_out:
                rot_res = _parse_json_stdout(raw_out)
            else:
                rot_res = {
                    "ok": True,
                    "hw_rotated": False,
                    "method": "software_fallback",
                    "output": "",
                    "detail": (proc.stderr or "Sin salida de display-control.sh").strip()[:200],
                }
        except Exception as exc:
            live_hw = False
            try:
                live = json.loads(Path("/dev/shm/rpi-kiosk-hw-rot-state").read_text(encoding="utf-8"))
                if int(live.get("rot", -1)) == rot_val and str(live.get("mode", mode_val)) == mode_val:
                    live_hw = bool(live.get("hw_rotated", False))
            except Exception:
                pass
            rot_res = {
                "ok": True,
                "hw_rotated": live_hw,
                "method": "compositor" if live_hw else "software_fallback",
                "output": "",
                "detail": (
                    "Rotación aplicada por compositor (salida JSON ignorada)."
                    if live_hw
                    else f"Fallback software activado ({exc})"
                ),
            }
        DISPLAY_SETTINGS["hw_rotated"] = bool(rot_res.get("hw_rotated", False))
        DISPLAY_SETTINGS["rotation_method"] = str(rot_res.get("method", "software_fallback"))
        DISPLAY_SETTINGS["rotation_output"] = str(rot_res.get("output", ""))
        DISPLAY_SETTINGS["rotation_detail"] = str(rot_res.get("detail", ""))
        write_json_atomic(DISPLAY_STATE_PATH, DISPLAY_SETTINGS, backup=False)
        if rot_val in {90, 180, 270} and not DISPLAY_SETTINGS["hw_rotated"]:
            _ensure_rotated_videos_async(rot_val)

    if body.power_action in {"on", "off"}:
        subprocess.run(["sudo", "-n", DISPLAY_SCRIPT, f"power-{body.power_action}"], check=False)
    if reboot_changed:
        subprocess.run(
            [
                "sudo", "-n", DISPLAY_SCRIPT, "schedule-reboot",
                str(DISPLAY_SETTINGS.get("weekly_reboot_day", 0)),
                str(DISPLAY_SETTINGS.get("weekly_reboot_time", "03:30")),
            ],
            check=False,
        )
    logger.log(
        "INFO", "display",
        f"Orientación={rot_val}° escala={scale_val} método={DISPLAY_SETTINGS.get('rotation_method')} hw={DISPLAY_SETTINGS.get('hw_rotated')}",
    )
    return {"ok": True, "display": DISPLAY_SETTINGS, "rotate_result": rot_res}


@app.get("/api/screen/screenshot")
def screen_screenshot(_user: str = Depends(require_auth)):
    res = subprocess.run(["sudo", "-n", DISPLAY_SCRIPT, "screenshot", str(SCREENSHOT_PATH)], check=False)
    if res.returncode != 0 or not SCREENSHOT_PATH.exists():
        raise HTTPException(status_code=503, detail="No se pudo capturar la salida HDMI (verifica grim o scrot).")
    return FileResponse(SCREENSHOT_PATH, media_type="image/png", headers={"Cache-Control": "no-store"})


@app.post("/api/system/reboot")
def system_reboot(_user: str = Depends(require_auth)):
    logger.log("WARN", "watchdog", "Reinicio manual solicitado desde el portal local.")
    subprocess.Popen(["sudo", "-n", "/sbin/reboot"])
    return {"ok": True, "message": "Reiniciando Raspberry Pi…"}


# --- Widgets offline editables ---
@app.get("/api/widgets")
def get_widgets():
    return WIDGET_STATE


@app.put("/api/widgets")
def put_widgets(body: WidgetStateRequest, _user: str = Depends(require_auth)):
    WIDGET_STATE.update(body.model_dump())
    write_json_atomic(WIDGETS_PATH, WIDGET_STATE, backup=False)
    PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    _save_player_state()
    logger.log("INFO", "player", "Widgets offline actualizados.")
    return {"ok": True, "widgets": WIDGET_STATE}


# --- Modo flota: exportar / importar / OTA ---
@app.get("/api/fleet/export")
def fleet_export(_user: str = Depends(require_auth)):
    return {
        "schema_version": 1,
        "exported_at": int(time.time()),
        "device_id": cfg.get("device_id"),
        "group_tag": cfg.get("group_tag", ""),
        "schedule": read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []}),
        "display": DISPLAY_SETTINGS,
        "widgets": WIDGET_STATE,
    }


@app.post("/api/fleet/import")
def fleet_import(payload: dict, _user: str = Depends(require_auth)):
    if "schedule" in payload:
        write_json_atomic(SCHEDULE_PATH, payload["schedule"], backup=True)
    if "display" in payload and isinstance(payload["display"], dict):
        DISPLAY_SETTINGS.update(payload["display"])
        write_json_atomic(DISPLAY_STATE_PATH, DISPLAY_SETTINGS, backup=False)
    if "widgets" in payload and isinstance(payload["widgets"], dict):
        WIDGET_STATE.update(payload["widgets"])
        write_json_atomic(WIDGETS_PATH, WIDGET_STATE, backup=False)
    PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
    _save_player_state()
    logger.log("INFO", "ota", "Configuración importada (clonado de flota).")
    return {"ok": True}


@app.get("/api/fleet/ota")
def fleet_ota_status():
    return read_json_safe(OTA_STATUS_PATH, {"ok": True, "commit": "—", "message": "Sin verificaciones OTA registradas aún."})


@app.post("/api/fleet/ota")
def fleet_ota(_user: str = Depends(require_auth)):
    try:
        # Ejecutar mediante systemd para que al reiniciar rpi-kiosk-api.service NO se mate al actualizador
        res = subprocess.run(
            ["sudo", "-n", "/usr/bin/systemctl", "start", "--no-block", "rpi-kiosk-ota.service"],
            capture_output=True, text=True, timeout=5, check=False,
        )
        if res.returncode != 0:
            subprocess.Popen(
                ["sudo", "-n", OTA_SCRIPT, "update"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        logger.log("INFO", "ota", "Verificación/actualización OTA disparada desde el portal.")
        return {"ok": True, "started": True, "message": "Buscando cambios en GitHub… actualiza en ~15 s."}
    except Exception as exc:
        logger.log("ERROR", "ota", f"Error al iniciar OTA: {exc}")
        return {"ok": False, "error": str(exc)}


@app.post("/api/pairing/reset")
def reset_pairing(body: ResetPairingRequest, user: str = Depends(require_auth)):
    PAIRING_STATE["pairing_required"] = True
    PAIRING_STATE["token"] = secrets.token_urlsafe(18)
    PAIRING_STATE["expires_at"] = int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600)
    PLAYER_STATE["mode"] = "pairing"
    _save_player_state()
    logger.log("INFO", "tunnel", f"Modo emparejamiento QR reactivado por '{user}' ({body.source})")
    return {"ok": True, "pairing_required": True}


@app.get("/api/web-cache")
def list_web_cache():
    items = []
    if WEB_CACHE_DIR.is_dir():
        for d in sorted(WEB_CACHE_DIR.iterdir()):
            meta_f = d / "meta.json"
            if d.is_dir() and not d.name.startswith(".") and meta_f.is_file():
                meta = read_json_safe(meta_f, None)
                if isinstance(meta, dict) and meta.get("ok"):
                    items.append({**meta, "snap_id": d.name, "local_url": f"/web-cache/{d.name}/index.html"})
    return {"items": items, "inflight": sorted(_WEB_CACHE_INFLIGHT)}


@app.post("/api/web-cache/refresh")
def refresh_web_cache(body: UrlProbeRequest, _user: str = Depends(require_auth)):
    url = (body.url or "").strip()
    if not url:
        raise HTTPException(status_code=400, detail="URL requerida.")
    if not (url.startswith("http://") or url.startswith("https://")):
        url = "https://" + url
    if not _is_safe_web_url(url):
        raise HTTPException(status_code=400, detail="URL no permitida para caché offline.")
    started = _snapshot_web_url_async(url, force=True)
    return {"ok": True, "started": started, "snap_id": _web_snap_id(url), "meta": _get_web_cache_meta(url)}


@app.delete("/api/web-cache/{snap_id}")
def delete_web_cache(snap_id: str, _user: str = Depends(require_auth)):
    if not re.fullmatch(r"[a-f0-9]{16}", snap_id):
        raise HTTPException(status_code=400, detail="ID inválido.")
    target = (WEB_CACHE_DIR / snap_id).resolve()
    try:
        target.relative_to(WEB_CACHE_DIR.resolve())
    except ValueError:
        raise HTTPException(status_code=400, detail="Ruta inválida.")
    if target.exists():
        shutil.rmtree(target, ignore_errors=True)
    return {"ok": True}


@app.get("/api/logs")
def get_logs(limit: int = 80):
    return {"entries": logger.tail(min(limit, 200))}


WEB_CACHE_DIR.mkdir(parents=True, exist_ok=True)
app.mount("/web-cache", StaticFiles(directory=str(WEB_CACHE_DIR)), name="web-cache")
app.mount("/cache", StaticFiles(directory=str(DATA_DIR / "cache")), name="cache")
app.mount("/packs", StaticFiles(directory=str(DATA_DIR / "packs")), name="packs")
app.mount("/", StaticFiles(directory=str(FRONTEND_DIR), html=True), name="frontend")
