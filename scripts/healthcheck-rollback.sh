#!/usr/bin/env bash
# Diagnóstico rápido y rollback por SSH/TTY para PiKiosk.
set -euo pipefail

BACKUP_DIR="/var/backups/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
STATE_DIR="/var/lib/rpi-kiosk/state"

case "${1:-status}" in
  status)
    systemctl --no-pager -l status rpi-kiosk-api.service rpi-kiosk-display.service rpi-kiosk-tunnel.service | head -n 40
    command -v vcgencmd >/dev/null && vcgencmd measure_temp && vcgencmd get_throttled || true
    free -h
    df -h /var/lib/rpi-kiosk
    ;;
  rollback)
    latest_cfg="$(ls -1t "${BACKUP_DIR}"/kiosk.json.* 2>/dev/null | head -n1 || true)"
    [[ -n "${latest_cfg}" ]] && cp -a "${latest_cfg}" "${ETC_DIR}/kiosk.json"
    [[ -f "${STATE_DIR}/schedule.json.bak" ]] && cp -a "${STATE_DIR}/schedule.json.bak" "${STATE_DIR}/schedule.json"
    systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
    echo "[OK] Rollback aplicado."
    ;;
  *) echo "Uso: $0 {status|rollback}" >&2; exit 1 ;;
esac
