"""Modelos Pydantic y validación estricta de entradas."""
import re
from typing import Literal, Optional
from pydantic import BaseModel, Field, field_validator

SAFE_ID_RE = re.compile(r"^[a-zA-Z0-9_-]{1,64}$")


class LoginRequest(BaseModel):
    username: str = Field(default="pi", min_length=1, max_length=64)
    password: str = Field(..., min_length=1, max_length=256)


class WifiConnectRequest(BaseModel):
    ssid: str = Field(..., min_length=1, max_length=64)
    password: str = Field(default="", max_length=128)


class WifiCountryRequest(BaseModel):
    country: str = Field(..., min_length=2, max_length=2)

    @field_validator("country")
    @classmethod
    def check_country(cls, v: str) -> str:
        cc = v.strip().upper()
        if not re.fullmatch(r"[A-Z]{2}", cc):
            raise ValueError("Código de país ISO inválido (2 letras, ej: AR, ES, MX, US).")
        return cc


class ResetPairingRequest(BaseModel):
    source: str = Field(default="web")


class UrlProbeRequest(BaseModel):
    url: str = Field(..., min_length=4, max_length=1024)

    @field_validator("url")
    @classmethod
    def check_http_url(cls, value: str) -> str:
        value = value.strip()
        if not (value.startswith("https://") or value.startswith("http://")):
            value = "https://" + value
        return value


class DisplaySettingsRequest(BaseModel):
    rotation: Optional[Literal[0, 90, 180, 270]] = None
    scale: Optional[float] = Field(default=None, ge=0.5, le=2.0)
    rotation_mode: Optional[Literal["auto", "hardware", "software"]] = None
    cec_enabled: Optional[bool] = None
    display_on_time: Optional[str] = Field(default=None, pattern=r"^([01]\d|2[0-3]):[0-5]\d$")
    display_off_time: Optional[str] = Field(default=None, pattern=r"^([01]\d|2[0-3]):[0-5]\d$")
    power_action: Literal["none", "on", "off"] = "none"
    weekly_reboot_day: Optional[int] = Field(default=None, ge=-1, le=6)
    weekly_reboot_time: Optional[str] = Field(default=None, pattern=r"^([01]\d|2[0-3]):[0-5]\d$")


class WidgetMenuItem(BaseModel):
    name: str = Field(..., min_length=1, max_length=80)
    price: str = Field(..., min_length=1, max_length=24)


class WidgetStateRequest(BaseModel):
    notice_title: str = Field(default="Aviso importante", max_length=80)
    notice_body: str = Field(default="", max_length=400)
    notice_bg: str = Field(default="#0D6E52", pattern=r"^#[0-9a-fA-F]{6}$")
    menu_title: str = Field(default="Menú y tarifas", max_length=80)
    menu_items: list[WidgetMenuItem] = Field(default_factory=list)


class AssetItem(BaseModel):
    id: str
    title: str = Field(..., min_length=1, max_length=120)
    type: Literal["video", "image", "web", "html_pack", "audio", "widget"]
    source_url: str = Field(..., min_length=1, max_length=1024)
    duration_sec: int = Field(default=15, ge=0, le=3600)
    sha256: str = Field(default="")
    muted: bool = True
    embed_mode: Literal["iframe", "chromium_native"] = "iframe"
    optimized: str = Field(default="")

    @field_validator("id")
    @classmethod
    def check_id(cls, value: str) -> str:
        if not SAFE_ID_RE.match(value):
            raise ValueError("Identificador inválido (use letras, números, - o _).")
        return value

    @field_validator("source_url")
    @classmethod
    def check_url(cls, value: str) -> str:
        if not (
            value.startswith("https://")
            or value.startswith("http://")
            or value.startswith("/cache/")
            or value.startswith("/packs/")
            or value.startswith("/widgets/")
        ):
            raise ValueError("Solo se permiten URLs http(s) o rutas /cache/, /packs/ o /widgets/.")
        return value


class ScheduleRule(BaseModel):
    id: str
    name: str = Field(..., min_length=1, max_length=100)
    priority: Literal["base", "campaign", "urgent_override"] = "base"
    days: list[int] = Field(default_factory=lambda: [0, 1, 2, 3, 4, 5, 6])
    start_time: str = Field(..., pattern=r"^([01]\d|2[0-3]):[0-5]\d$")
    end_time: str = Field(..., pattern=r"^([01]\d|2[0-3]):[0-5]\d$")
    start_date: str = Field(..., pattern=r"^\d{4}-\d{2}-\d{2}$")
    end_date: str = Field(..., pattern=r"^\d{4}-\d{2}-\d{2}$")
    enabled: bool = True
    asset_ids: list[str] = Field(default_factory=list)


class ScheduleBundle(BaseModel):
    assets: list[AssetItem]
    schedules: list[ScheduleRule]


class PlayerControlRequest(BaseModel):
    action: Literal["play", "pause", "prev", "next", "mute", "unmute", "reload", "set_mode", "set_url", "play_asset"]
    mode: Literal["schedule", "url", "pairing"] | None = None
    asset_id: str | None = Field(default=None, max_length=64)
    url: str | None = Field(default=None, max_length=1024)
    title: str | None = Field(default=None, max_length=120)
    embed_mode: Literal["auto", "iframe", "chromium_native"] = "auto"
    add_to_schedule: bool = False
    duration_sec: int = Field(default=0, ge=0, le=3600)

    @field_validator("url")
    @classmethod
    def check_manual_url(cls, value: str | None) -> str | None:
        if value is None:
            return None
        value = value.strip()
        if value == "":
            return value
        if not (value.startswith("https://") or value.startswith("http://") or value.startswith("/widgets/")):
            value = "https://" + value
        return value
