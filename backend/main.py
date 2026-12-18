"""API REST local completa de PiKiosk:
- Autenticación con la contraseña real de la Raspberry Pi (PAM) + token Bearer HMAC en todos los endpoints de escritura.
- Subida local de medios con SHA-256, detección automática de X-Frame-Options/CSP, control de reproducción,
  captura de pantalla en vivo, rotación/HDMI-CEC, salud del sistema, widgets offline, clonado de flota y OTA.
"""
import json
import os
import secrets
import shutil
import subprocess
import time
from pathlib import Path
import httpx
from fastapi import Depends, FastAPI, File, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse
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

app = FastAPI(title="PiKiosk", version="2.0.0")

PAIRING_STATE = {
    "pairing_required": not SCHEDULE_PATH.exists(),
    "token": secrets.token_urlsafe(18),
    "expires_at": int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600),
}
PLAYER_STATE = read_json_safe(PLAYER_STATE_PATH, {
    "mode": "schedule",
    "manual_url": "",
    "manual_title": "",
    "manual_embed_mode": "iframe",
    "paused": False,
    "muted": not bool(cfg.get("hardware", {}).get("audio_autoplay", False)),
    "reload_seq": 0,
})
DISPLAY_SETTINGS = read_json_safe(DISPLAY_STATE_PATH, {
    "rotation": cfg.get("display", {}).get("rotation", 0),
    "scale": 1.0,
    "cec_enabled": cfg.get("display", {}).get("cec_enabled", True),
    "display_on_time": cfg.get("display", {}).get("on_time", "07:00"),
    "display_off_time": cfg.get("display", {}).get("off_time", "22:00"),
    "weekly_reboot_day": cfg.get("maintenance", {}).get("weekly_reboot_day", 0),
    "weekly_reboot_time": cfg.get("maintenance", {}).get("weekly_reboot_time", "03:30"),
})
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


def _run_json_cmd(cmd: list[str], timeout: int = 25) -> dict:
    try:
        out = subprocess.check_output(cmd, text=True, timeout=timeout)
        return json.loads(out)
    except Exception as exc:
        logger.log("ERROR", "watchdog", f"Comando falló {cmd[0]}: {exc}")
        return {"ok": False, "error": str(exc)}


def _renew_token_if_needed() -> None:
    if int(time.time()) >= PAIRING_STATE["expires_at"]:
        PAIRING_STATE["token"] = secrets.token_urlsafe(18)
        PAIRING_STATE["expires_at"] = int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600)


# --- Autenticación con la clave real de la Raspberry Pi (PAM) ---
@app.post("/api/auth/login")
def auth_login(body: LoginRequest, request: Request):
    ip = request.client.host if request.client else "local"
    check_rate_limit(ip)
    if not verify_pi_password(body.username, body.password, ALLOWED_USERS):
        record_failure(ip)
        logger.log("WARN", "auth", f"Login rechazado para usuario '{body.username}' desde {ip}")
        raise HTTPException(status_code=401, detail="Usuario o contraseña de Raspberry Pi incorrectos.")
    clear_failures(ip)
    token, expires_at = create_session_token(body.username, ttl_seconds=SESSION_TTL)
    logger.log("INFO", "auth", f"Sesión iniciada por '{body.username}' desde {ip}")
    return {"ok": True, "username": body.username, "token": token, "expires_at": expires_at}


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


@app.get("/api/status")
def status():
    _renew_token_if_needed()
    hw = read_json_safe(HW_PROFILE_PATH, {})
    tunnel = read_json_safe(TUNNEL_STATE, {"status": "stopped", "public_url": ""})
    wifi = _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "status"])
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
        "device_id": cfg.get("device_id"),
        "group_tag": cfg.get("group_tag", ""),
        "auth_users": ALLOWED_USERS,
        "hardware": hw,
        "wifi": wifi,
        "tunnel": tunnel,
        "display": DISPLAY_SETTINGS,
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


# --- Detección automática X-Frame-Options / CSP ---
@app.post("/api/url/probe")
async def probe_url(body: UrlProbeRequest, _user: str = Depends(require_auth)):
    blocked = False
    reason = "Compatible con vista embebida (iframe)."
    try:
        async with httpx.AsyncClient(follow_redirects=True, timeout=6.0) as client:
            resp = await client.head(body.url)
            if resp.status_code >= 400:
                resp = await client.get(body.url)
            xfo = resp.headers.get("x-frame-options", "").lower()
            csp = resp.headers.get("content-security-policy", "").lower()
            if "deny" in xfo or "sameorigin" in xfo:
                blocked = True
                reason = f"Bloquea iframe (X-Frame-Options: {xfo}). Se abrirá en ventana nativa de Chromium."
            elif "frame-ancestors" in csp and "'none'" in csp:
                blocked = True
                reason = "Bloquea iframe (CSP frame-ancestors 'none'). Se abrirá en ventana nativa de Chromium."
            elif "frame-ancestors" in csp and "*" not in csp:
                blocked = True
                reason = "CSP restringe frame-ancestors. Recomendado abrir en ventana nativa de Chromium."
    except Exception as exc:
        reason = f"No se pudo verificar cabeceras ({exc}). Se probará modo Chromium nativo por seguridad."
        blocked = True
    return {"ok": True, "embed_mode": "chromium_native" if blocked else "iframe", "iframe_blocked": blocked, "reason": reason}


# --- Control de reproducción ---
@app.get("/api/player/state")
def player_state():
    return {**PLAYER_STATE, "pairing_required": PAIRING_STATE["pairing_required"], "cursor": PLAYLIST_CURSOR["index"]}


@app.post("/api/player/control")
def player_control(body: PlayerControlRequest, _user: str = Depends(require_auth)):
    act = body.action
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
    elif act == "set_mode" and body.mode:
        PLAYER_STATE["mode"] = body.mode
        PAIRING_STATE["pairing_required"] = (body.mode == "pairing")
    elif act == "set_url":
        url = (body.url or "").strip()
        if not url:
            raise HTTPException(status_code=400, detail="Ingresa una URL válida.")
        title = (body.title or url).strip()
        PLAYER_STATE["manual_url"] = url
        PLAYER_STATE["manual_title"] = title
        PLAYER_STATE["manual_embed_mode"] = body.embed_mode
        PLAYER_STATE["mode"] = "url"
        PLAYER_STATE["paused"] = False
        PLAYER_STATE["reload_seq"] = int(PLAYER_STATE.get("reload_seq", 0)) + 1
        PAIRING_STATE["pairing_required"] = False

        if body.add_to_schedule:
            bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
            new_id = f"web-{secrets.token_hex(3)}"
            bundle.setdefault("assets", []).append({
                "id": new_id,
                "title": title,
                "type": "widget" if url.startswith("/widgets/") else "web",
                "source_url": url,
                "duration_sec": body.duration_sec,
                "sha256": "",
                "muted": PLAYER_STATE["muted"],
                "embed_mode": body.embed_mode,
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
    logger.log("INFO", "player", f"Control aplicado: {act}")
    return {"ok": True, "state": PLAYER_STATE}


@app.get("/api/player/current")
def player_current():
    if PAIRING_STATE["pairing_required"] or PLAYER_STATE.get("mode") == "pairing":
        return {"pairing_required": True, "item": None, "next_item": None, "control": PLAYER_STATE}

    if PLAYER_STATE.get("mode") == "url" and PLAYER_STATE.get("manual_url"):
        return {
            "pairing_required": False,
            "fallback": False,
            "control": PLAYER_STATE,
            "item": {
                "id": "manual-url",
                "title": PLAYER_STATE.get("manual_title") or PLAYER_STATE["manual_url"],
                "type": "widget" if PLAYER_STATE["manual_url"].startswith("/widgets/") else "web",
                "play_url": PLAYER_STATE["manual_url"],
                "source_url": PLAYER_STATE["manual_url"],
                "embed_mode": PLAYER_STATE.get("manual_embed_mode", "iframe"),
                "duration_sec": 300,
                "muted": PLAYER_STATE.get("muted", True),
            },
            "next_item": None,
            "local_path": "",
        }

    wifi = _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "status"])
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    evaluated = evaluate_active_playlist(
        bundle,
        cache.manifest.get("entries", {}),
        cfg.get("timezone", "America/Argentina/Buenos_Aires"),
        bool(wifi.get("online", False)),
    )
    playlist = evaluated["playlist"]
    if not playlist:
        return {"pairing_required": False, "fallback": True, "item": None, "next_item": None, "control": PLAYER_STATE}

    idx = PLAYLIST_CURSOR["index"] % len(playlist)
    nxt = (idx + 1) % len(playlist)
    item = {**playlist[idx], "muted": PLAYER_STATE.get("muted", True)}
    if not PLAYER_STATE.get("paused", False):
        PLAYLIST_CURSOR["index"] = nxt
    cache.touch(item["id"])
    return {
        "pairing_required": False,
        "fallback": False,
        "control": PLAYER_STATE,
        "item": item,
        "next_item": playlist[nxt],
        "local_path": item.get("local_path", ""),
    }


# --- Subida directa de archivos locales (drag & drop) ---
@app.post("/api/media/upload")
async def upload_media(file: UploadFile = File(...), _user: str = Depends(require_auth)):
    try:
        saved = await cache.save_uploaded_file(file.filename or "medio.bin", file)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    bundle.setdefault("assets", []).append({
        "id": saved["id"],
        "title": saved["title"],
        "type": saved["type"],
        "source_url": saved["local_url"],
        "duration_sec": 15,
        "sha256": saved["sha256"],
        "muted": True,
        "embed_mode": "iframe",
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
            "asset_ids": [saved["id"]],
        }]
    else:
        bundle["schedules"][0].setdefault("asset_ids", []).append(saved["id"])
    write_json_atomic(SCHEDULE_PATH, bundle, backup=True)
    return {"ok": True, "asset": saved}


@app.delete("/api/media/{asset_id}")
def delete_media(asset_id: str, _user: str = Depends(require_auth)):
    bundle = read_json_safe(SCHEDULE_PATH, {"assets": [], "schedules": []})
    bundle["assets"] = [a for a in bundle.get("assets", []) if a.get("id") != asset_id]
    for r in bundle.get("schedules", []):
        r["asset_ids"] = [aid for aid in r.get("asset_ids", []) if aid != asset_id]
    write_json_atomic(SCHEDULE_PATH, bundle, backup=True)
    cache.remove_entry(asset_id)
    logger.log("INFO", "cache", f"Activo eliminado: {asset_id}")
    return {"ok": True}


# --- Wi-Fi ---
@app.get("/api/wifi/scan")
def wifi_scan():
    return _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "scan"])


@app.post("/api/wifi/connect")
def wifi_connect(body: WifiConnectRequest, _user: str = Depends(require_auth)):
    logger.log("INFO", "wifi", f"Intentando conectar a SSID {body.ssid}")
    return _run_json_cmd(["sudo", "-n", WIFI_SCRIPT, "connect", body.ssid, body.password])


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
@app.post("/api/system/display")
def update_display(body: DisplaySettingsRequest, _user: str = Depends(require_auth)):
    DISPLAY_SETTINGS.update({
        "rotation": body.rotation,
        "scale": body.scale,
        "cec_enabled": body.cec_enabled,
        "display_on_time": body.display_on_time,
        "display_off_time": body.display_off_time,
        "weekly_reboot_day": body.weekly_reboot_day,
        "weekly_reboot_time": body.weekly_reboot_time,
    })
    write_json_atomic(DISPLAY_STATE_PATH, DISPLAY_SETTINGS, backup=False)
    subprocess.run(["sudo", "-n", DISPLAY_SCRIPT, "rotate", str(body.rotation), str(body.scale)], check=False)
    if body.power_action in {"on", "off"}:
        subprocess.run(["sudo", "-n", DISPLAY_SCRIPT, f"power-{body.power_action}"], check=False)
    subprocess.run(
        ["sudo", "-n", DISPLAY_SCRIPT, "schedule-reboot", str(body.weekly_reboot_day), body.weekly_reboot_time],
        check=False,
    )
    logger.log("INFO", "display", f"Ajustes pantalla aplicados: rotación={body.rotation}°, CEC={body.cec_enabled}")
    return {"ok": True, "display": DISPLAY_SETTINGS}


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


@app.post("/api/fleet/ota")
def fleet_ota(_user: str = Depends(require_auth)):
    res = _run_json_cmd(["sudo", "-n", OTA_SCRIPT, "update"], timeout=90)
    logger.log("INFO" if res.get("ok") else "ERROR", "ota", f"Resultado OTA: {res}")
    return res


@app.post("/api/pairing/reset")
def reset_pairing(body: ResetPairingRequest, user: str = Depends(require_auth)):
    PAIRING_STATE["pairing_required"] = True
    PAIRING_STATE["token"] = secrets.token_urlsafe(18)
    PAIRING_STATE["expires_at"] = int(time.time()) + cfg.get("pairing", {}).get("token_ttl_seconds", 600)
    PLAYER_STATE["mode"] = "pairing"
    _save_player_state()
    logger.log("INFO", "tunnel", f"Modo emparejamiento QR reactivado por '{user}' ({body.source})")
    return {"ok": True, "pairing_required": True}


@app.get("/api/logs")
def get_logs(limit: int = 80):
    return {"entries": logger.tail(min(limit, 200))}


app.mount("/cache", StaticFiles(directory=str(DATA_DIR / "cache")), name="cache")
app.mount("/packs", StaticFiles(directory=str(DATA_DIR / "packs")), name="packs")
app.mount("/", StaticFiles(directory=str(FRONTEND_DIR), html=True), name="frontend")
