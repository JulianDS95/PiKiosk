#!/usr/bin/env bash
# Diagnóstico rápido y rollback por SSH/TTY para rpi-kiosk-offline.
set -euo pipefail

BACKUP_DIR="/var/backups/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
STATE_DIR="/var/lib/rpi-kiosk/state"

show_status() {
  echo "=== Servicios systemd ==="
  systemctl --no-pager -l status rpi-kiosk-api.service rpi-kiosk-display.service rpi-kiosk-tunnel.service | head -n 40
  echo "=== Hardware & Energía ==="
  command -v vcgencmd >/dev/null && vcgencmd measure_temp && vcgencmd get_throttled || true
  free -h
  df -h /var/lib/rpi-kiosk
  echo "=== Perfil detectado ==="
  cat "${ETC_DIR}/hw-profile.json" 2>/dev/null || true
}

do_rollback() {
  local latest_cfg latest_sch
  latest_cfg="$(ls -1t "${BACKUP_DIR}"/kiosk.json.* 2>/dev/null | head -n1 || true)"
  latest_sch="${STATE_DIR}/schedule.json.bak"

  if [[ -n "${latest_cfg}" ]]; then
    echo "[*] Restaurando ${latest_cfg} -> ${ETC_DIR}/kiosk.json"
    cp -a "${latest_cfg}" "${ETC_DIR}/kiosk.json"
  fi
  if [[ -f "${latest_sch}" ]]; then
    echo "[*] Restaurando snapshot de agenda previo"
    cp -a "${latest_sch}" "${STATE_DIR}/schedule.json"
  fi
  systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
  echo "[OK] Rollback aplicado."
}

case "${1:-status}" in
  status) show_status ;;
  rollback) do_rollback ;;
  *) echo "Uso: $0 {status|rollback}" >&2; exit 1 ;;
esac
