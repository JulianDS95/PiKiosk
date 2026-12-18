"""API REST local + portal móvil + QR efímero + control de caché, Wi-Fi y agendas."""
import hashlib
import os
import secrets
import subprocess
import time
from pathlib import Path
from fastapi import FastAPI, HTTPException, Header
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles

from cache_engine import CacheEngine
from models import ResetPairingRequest, ScheduleBundle, WifiConnectRequest
from scheduler import evaluate_active_playlist
from storage import BoundedJsonLogger, read_json_safe, write_json_atomic

CONFIG_PATH = Path(os.environ.get("KIOSK_CONFIG", "/etc/rpi-kiosk/kiosk.json"))
HW_PROFILE_PATH = Path(os.environ.get("KIOSK_HW_PROFILE", "/etc/rpi-kiosk/hw-profile.json"))
DATA_DIR = Path("/var/lib/rpi-kiosk")
FRONTEND_DIR = Path("/opt/rpi-kiosk/frontend")
WIFI_SCRIPT = "/opt/rpi-kiosk/scripts/wifi-manager.sh"
TUNNEL_STATE = DATA_DIR / "state" / "tunnel.json"
SCHEDULE_PATH = DATA_DIR / "state" / "schedule.json"

cfg = read_json_safe(CONFIG_PATH, {"http_port": 8080, "timezone": "America/Argentina/Buenos_Aires"})
logger = BoundedJsonLogger(DATA_DIR / "logs", max_bytes=cfg.get("scheduler", {}).get("log_max_mb", 32) * 1024 * 1024)
cache = CacheEngine(
    DATA_DIR / "cache",
    max_mb=cfg.get("cache", {}).get("max_mb", 2048),
    min_free_mb=cfg.get("cache", {}).get("min_free_disk_mb", 512),
    logger=logger,
)

app = FastAPI(title="rpi-kiosk-offline", version="1.0.0")

# Estado de sesión efímera para emparejamiento QR seguro
PAIRING_STATE = {
    "pairing_required": not SCHEDULE_PATH.exists(),
    "token": secrets.token_urlsafe(18),
    "expires_at": int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600),
}
PLAYLIST_CURSOR = {"index": 0}


def _renew_token_if_needed() -> None:
    if int(time.time()) >= PAIRING_STATE["expires_at"]:
        PAIRING_STATE["token"] = secrets.token_urlsafe(18)
        PAIRING_STATE["expires_at"] = int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600)


def _check_pin(pin: str) -> bool:
    expected = cfg.get("pairing", {}).get("reset_pin_hash", "")
    actual = "sha256:" + hashlib.sha256(pin.encode("utf-8")).hexdigest()
    return secrets.compare_digest(expected, actual) or secrets.compare_digest(
        str(cfg.get("pairing", {}).get("reset_pin_default_note", "")), pin
    )


def _run_wifi(args: list[str]) -> dict:
    try:
        out = subprocess.check_output(["sudo", WIFI_SCRIPT, *args], text=True, timeout=25)
        return json_loads_or_raw(out)
    except Exception as exc:
        logger.log("ERROR", "wifi", f"Error ejecutando wifi-manager {args}: {exc}")
        return {"ok": False, "error": str(exc)}


def json_loads_or_raw(text: str) -> dict:
    import json
    try:
        return json.loads(text)
    except Exception:
        return {"raw": text.strip()}


@app.get("/api/health")
def health():
    return {"ok": True, "device_id": cfg.get("device_id"), "time": int(time.time())}


@app.get("/api/status")
def status():
    _renew_token_if_needed()
    hw = read_json_safe(HW_PROFILE_PATH, {})
    tunnel = read_json_safe(TUNNEL_STATE, {"status": "stopped", "public_url": ""})
    wifi = _run_wifi(["status"])
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    evaluated = evaluate_active_playlist(
        bundle,
        cache.manifest.get("entries", {}),
        cfg.get("timezone", "America/Argentina/Buenos_Aires"),
        bool(wifi.get("online", False)),
    )
    local_ip = wifi.get("ip") or "192.168.42.1"
    port = cfg.get("http_port", 8080)
    local_url = f"http://{local_ip}:{port}/?t={PAIRING_STATE['token']}"
    remote_url = f"{tunnel['public_url']}/?t={PAIRING_STATE['token']}" if tunnel.get("public_url") else ""

    return {
        "hardware": hw,
        "wifi": wifi,
        "tunnel": tunnel,
        "pairing": {
            "pairing_required": PAIRING_STATE["pairing_required"],
            "qr_url": remote_url or local_url,
            "local_url": local_url,
            "remote_url": remote_url,
            "ap_ssid": cfg.get("ap_fallback", {}).get("ssid", "RPi-Kiosk-Setup"),
            "expires_at": PAIRING_STATE["expires_at"],
        },
        "cache": {
            "count": len(cache.manifest.get("entries", {})),
            "used_mb": round(cache._total_cached_bytes() / (1024 * 1024), 2),
            "max_mb": cfg.get("cache", {}).get("max_mb", 2048),
        },
        "schedule": evaluated,
    }


@app.get("/api/player/current")
def player_current():
    wifi = _run_wifi(["status"])
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    evaluated = evaluate_active_playlist(
        bundle,
        cache.manifest.get("entries", {}),
        cfg.get("timezone", "America/Argentina/Buenos_Aires"),
        bool(wifi.get("online", False)),
    )
    playlist = evaluated["playlist"]
    if PAIRING_STATE["pairing_required"]:
        return {"pairing_required": True, "item": None, "next_item": None}
    if not playlist:
        return {"pairing_required": False, "fallback": True, "item": None, "next_item": None}

    idx = PLAYLIST_CURSOR["index"] % len(playlist)
    nxt = (idx + 1) % len(playlist)
    item = playlist[idx]
    PLAYLIST_CURSOR["index"] = nxt
    cache.touch(item["id"])
    return {
        "pairing_required": False,
        "fallback": False,
        "item": item,
        "next_item": playlist[nxt],
        "local_path": item.get("local_path", ""),
    }


@app.get("/api/wifi/scan")
def wifi_scan():
    return _run_wifi(["scan"])


@app.post("/api/wifi/connect")
def wifi_connect(body: WifiConnectRequest):
    logger.log("INFO", "wifi", f"Intentando conectar a SSID {body.ssid}")
    res = _run_wifi(["connect", body.ssid, body.password])
    return res


@app.get("/api/schedule")
def get_schedule():
    return read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})


@app.put("/api/schedule")
async def put_schedule(bundle: ScheduleBundle):
    payload = bundle.model_dump()
    write_json_atomic(SCHEDULE_PATH, payload, backup=True)
    PAIRING_STATE["pairing_required"] = False
    logger.log("INFO", "scheduler", f"Agenda guardada atómicamente ({len(payload['schedules'])} reglas)")

    pinned = {
        aid
        for r in payload["schedules"]
        if r.get("priority") == "urgent_override"
        for aid in r.get("asset_ids", [])
    }
    sync_results = {}
    for asset in payload["assets"]:
        sync_results[asset["id"]] = await cache.sync_asset(asset, pinned_ids=pinned)
    return {"ok": True, "sync": sync_results}


@app.post("/api/pairing/reset")
def reset_pairing(body: ResetPairingRequest):
    if not _check_pin(body.pin):
        logger.log("WARN", "tunnel", f"Intento de reset con PIN inválido ({body.source})")
        raise HTTPException(status_code=403, detail="PIN de seguridad inválido")
    PAIRING_STATE["pairing_required"] = True
    PAIRING_STATE["token"] = secrets.token_urlsafe(18)
    PAIRING_STATE["expires_at"] = int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600)
    logger.log("INFO", "tunnel", f"Modo emparejamiento QR reactivado desde {body.source}")
    return {"ok": True, "pairing_required": True}


@app.get("/api/logs")
def get_logs(limit: int = 60):
    return {"entries": logger.tail(min(limit, 200))}


# Servir archivos cacheados, packs HTML estáticos y portal móvil sin CDNs externos
app.mount("/cache", StaticFiles(directory=str(DATA_DIR / "cache")), name="cache")
app.mount("/packs", StaticFiles(directory=str(DATA_DIR / "packs")), name="packs")
app.mount("/", StaticFiles(directory=str(FRONTEND_DIR), html=True), name="frontend")
