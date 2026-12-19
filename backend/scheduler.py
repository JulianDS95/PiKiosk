"""Motor de agendas offline-first: prioridades, cruce de medianoche, NTP drift guard y fallback."""
import subprocess
from datetime import datetime
from zoneinfo import ZoneInfo
from typing import Any

PRIORITY_WEIGHT = {
    "base": 1,
    "campaign": 2,
    "urgent_override": 3,
}


_NTP_CACHE = {"synced": False, "updated_at": 0.0}


def is_ntp_synced() -> bool:
    import time
    now = time.time()
    if now - _NTP_CACHE["updated_at"] < 60.0:
        return bool(_NTP_CACHE["synced"])
    try:
        out = subprocess.check_output(
            ["timedatectl", "show", "-p", "NTPSynchronized", "--value"],
            text=True, timeout=2
        ).strip()
        synced = (out == "yes")
    except Exception:
        synced = datetime.now().year >= 2025
    _NTP_CACHE["synced"] = synced
    _NTP_CACHE["updated_at"] = now
    return synced


def _minutes(hhmm: str) -> int:
    hh, mm = hhmm.split(":")
    return int(hh) * 60 + int(mm)


def _rule_matches_now(rule: dict[str, Any], now_dt: datetime, clock_trusted: bool) -> bool:
    if not rule.get("enabled", True):
        return False
    if not clock_trusted and rule.get("priority") != "base":
        return False

    today_str = now_dt.strftime("%Y-%m-%d")
    if clock_trusted:
        if today_str < rule["start_date"] or today_str > rule["end_date"]:
            return False

    js_day = (now_dt.weekday() + 1) % 7
    if js_day not in rule.get("days", []):
        return False

    cur_min = now_dt.hour * 60 + now_dt.minute
    start_min = _minutes(rule["start_time"])
    end_min = _minutes(rule["end_time"])

    if start_min <= end_min:
        return start_min <= cur_min < end_min
    return cur_min >= start_min or cur_min < end_min


def evaluate_active_playlist(
    bundle: dict[str, Any],
    cache_entries: dict[str, Any],
    tz_name: str,
    online: bool,
) -> dict[str, Any]:
    tz = ZoneInfo(tz_name)
    now_dt = datetime.now(tz)
    clock_trusted = is_ntp_synced()

    assets_by_id = {a["id"]: a for a in bundle.get("assets", [])}
    matching = [
        r for r in bundle.get("schedules", [])
        if _rule_matches_now(r, now_dt, clock_trusted)
    ]
    matching.sort(key=lambda r: PRIORITY_WEIGHT.get(r.get("priority", "base"), 1), reverse=True)

    active_rule = matching[0] if matching else None
    playlist = []
    skipped = []

    if active_rule:
        for aid in active_rule.get("asset_ids", []):
            asset = assets_by_id.get(aid)
            if not asset:
                continue
            cached = cache_entries.get(aid)
            if asset["type"] == "widget":
                playlist.append({**asset, "play_url": asset["source_url"], "offline_ready": True})
            elif asset["type"] == "web":
                if online:
                    playlist.append({**asset, "play_url": asset["source_url"], "offline_ready": False})
                else:
                    skipped.append({"id": aid, "reason": "sin_red_y_url_remota"})
            elif asset["source_url"].startswith("/cache/") or asset["source_url"].startswith("/packs/"):
                playlist.append({
                    **asset,
                    "play_url": cached["local_url"] if cached else asset["source_url"],
                    "local_path": cached.get("local_path", "") if cached else "",
                    "offline_ready": True,
                })
            elif cached and cached.get("verified"):
                playlist.append({
                    **asset,
                    "play_url": cached["local_url"],
                    "local_path": cached["local_path"],
                    "offline_ready": True,
                })
            elif online:
                playlist.append({**asset, "play_url": asset["source_url"], "offline_ready": False})
            else:
                skipped.append({"id": aid, "reason": "no_cacheado_offline"})

    return {
        "evaluated_at": now_dt.isoformat(),
        "clock_trusted": clock_trusted,
        "online": online,
        "active_rule": active_rule,
        "playlist": playlist,
        "skipped": skipped,
        "fallback_required": len(playlist) == 0,
    }
