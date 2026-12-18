"""Modelos Pydantic y validación estricta de entradas."""
import re
from typing import Literal
from pydantic import BaseModel, Field, field_validator

SAFE_ID_RE = re.compile(r"^[a-zA-Z0-9_-]{1,64}$")


class WifiConnectRequest(BaseModel):
    ssid: str = Field(..., min_length=1, max_length=64)
    password: str = Field(default="", max_length=128)


class ResetPairingRequest(BaseModel):
    pin: str = Field(..., min_length=4, max_length=32)
    source: str = Field(default="web")


class AssetItem(BaseModel):
    id: str
    title: str = Field(..., min_length=1, max_length=120)
    type: Literal["video", "image", "web", "html_pack", "audio"]
    source_url: str = Field(..., min_length=4, max_length=1024)
    duration_sec: int = Field(default=15, ge=3, le=3600)
    sha256: str = Field(default="")
    muted: bool = True

    @field_validator("id")
    @classmethod
    def check_id(cls, value: str) -> str:
        if not SAFE_ID_RE.match(value):
            raise ValueError("Identificador inválido (use letras, números, - o _).")
        return value

    @field_validator("source_url")
    @classmethod
    def check_url(cls, value: str) -> str:
        if not (value.startswith("https://") or value.startswith("http://") or value.startswith("/cache/")):
            raise ValueError("Solo se permiten URLs http(s) o rutas /cache/ locales.")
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
