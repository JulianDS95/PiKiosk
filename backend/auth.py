"""Autenticación del portal con la contraseña real de la Raspberry Pi (PAM) y tokens HMAC."""
import base64
import hashlib
import hmac
import json
import os
import secrets
import subprocess
import time
from pathlib import Path
from fastapi import Depends, Header, HTTPException, Request

SECRET_PATH = Path("/var/lib/rpi-kiosk/state/.session_secret")
VERIFY_SCRIPT = "/opt/rpi-kiosk/scripts/verify-pi-password.py"

# Rate limiting simple en memoria anti fuerza bruta (máx. 6 intentos / 60 s por IP)
_FAILED_ATTEMPTS: dict[str, list[float]] = {}
MAX_ATTEMPTS = 6
WINDOW_SEC = 60


def _load_or_create_secret() -> bytes:
    SECRET_PATH.parent.mkdir(parents=True, exist_ok=True)
    if SECRET_PATH.exists():
        raw = SECRET_PATH.read_bytes().strip()
        if len(raw) >= 32:
            return raw
    secret = secrets.token_bytes(32)
    SECRET_PATH.write_bytes(secret)
    os.chmod(SECRET_PATH, 0o600)
    return secret


SESSION_SECRET = _load_or_create_secret()


def check_rate_limit(client_ip: str) -> None:
    now = time.monotonic()
    history = [ts for ts in _FAILED_ATTEMPTS.get(client_ip, []) if now - ts < WINDOW_SEC]
    _FAILED_ATTEMPTS[client_ip] = history
    if len(history) >= MAX_ATTEMPTS:
        raise HTTPException(
            status_code=429,
            detail="Demasiados intentos fallidos. Espera 60 segundos antes de reintentar.",
        )


def record_failure(client_ip: str) -> None:
    _FAILED_ATTEMPTS.setdefault(client_ip, []).append(time.monotonic())


def clear_failures(client_ip: str) -> None:
    _FAILED_ATTEMPTS.pop(client_ip, None)


def _is_user_allowed(username: str, allowed_users: list[str]) -> bool:
    if not allowed_users or "*" in allowed_users or username in allowed_users:
        try:
            import pwd
            info = pwd.getpwnam(username)
            return info.pw_uid >= 1000 or username in allowed_users
        except KeyError:
            return False
    return False


def verify_pi_password(username: str, password: str, allowed_users: list[str]) -> bool:
    """Valida la contraseña contra PAM del sistema operativo Raspberry Pi OS sin almacenarla."""
    username = username.strip()
    if not username or not password:
        return False
    if not _is_user_allowed(username, allowed_users):
        return False
    try:
        proc = subprocess.run(
            ["sudo", "-n", "/usr/bin/python3", VERIFY_SCRIPT, username],
            input=password.encode("utf-8"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=6,
            check=False,
        )
        return proc.returncode == 0
    except Exception:
        return False


def create_session_token(username: str, ttl_seconds: int = 3600) -> tuple[str, int]:
    exp = int(time.time()) + ttl_seconds
    payload = json.dumps({"u": username, "exp": exp}, separators=(",", ":")).encode("utf-8")
    b64 = base64.urlsafe_b64encode(payload).rstrip(b"=").decode("ascii")
    sig = hmac.new(SESSION_SECRET, b64.encode("ascii"), hashlib.sha256).hexdigest()
    return f"{b64}.{sig}", exp


def verify_session_token(token: str) -> dict | None:
    if not token or "." not in token:
        return None
    b64, sig = token.split(".", 1)
    expected = hmac.new(SESSION_SECRET, b64.encode("ascii"), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(sig, expected):
        return None
    try:
        pad = "=" * (-len(b64) % 4)
        payload = json.loads(base64.urlsafe_b64decode(b64 + pad).decode("utf-8"))
        if int(payload.get("exp", 0)) < int(time.time()):
            return None
        return payload
    except Exception:
        return None


def make_auth_dependency(allowed_users: list[str]):
    def require_auth(
        request: Request,
        authorization: str | None = Header(default=None),
        x_pi_password: str | None = Header(default=None),
    ) -> str:
        # 1) Token Bearer emitido por /api/auth/login
        if authorization and authorization.lower().startswith("bearer "):
            token = authorization[7:].strip()
            payload = verify_session_token(token)
            if payload:
                return str(payload["u"])
        # 2) Cabecera puntual opcional para scripts locales / curl
        if x_pi_password:
            ip = request.client.host if request.client else "local"
            check_rate_limit(ip)
            user = allowed_users[0] if allowed_users else "pi"
            if verify_pi_password(user, x_pi_password, allowed_users):
                clear_failures(ip)
                return user
            record_failure(ip)
        raise HTTPException(
            status_code=401,
            detail="Autenticación requerida: inicia sesión con la clave de la Raspberry Pi.",
        )

    return require_auth
