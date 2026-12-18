#!/usr/bin/env bash
# Control de pantalla para PiKiosk: rotación (0/90/180/270), escala, HDMI-CEC, screenshot y reinicio semanal.
set -euo pipefail

CMD="${1:-status}"
DISPLAY_SERVER="$(jq -r '.display_server // "x11"' /etc/rpi-kiosk/hw-profile.json 2>/dev/null || echo 'x11')"

apply_rotation() {
  local rot="$1"
  local scale="${2:-1.0}"
  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="90"
    [[ "${rot}" == "180" ]] && tf="180"
    [[ "${rot}" == "270" ]] && tf="270"
    wlr-randr --output HDMI-A-1 --transform "${tf}" --scale "${scale}" 2>/dev/null || true
  elif command -v xrandr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="right"
    [[ "${rot}" == "180" ]] && tf="inverted"
    [[ "${rot}" == "270" ]] && tf="left"
    DISPLAY=:0 xrandr --output HDMI-1 --rotate "${tf}" 2>/dev/null || true
  fi
}

power_on() {
  if command -v cec-client >/dev/null 2>&1; then
    echo "on 0" | cec-client -s -d 1 >/dev/null 2>&1 || true
  fi
  if [[ "${DISPLAY_SERVER}" == "wayland" ]]; then
    wlr-randr --output HDMI-A-1 --on 2>/dev/null || true
  else
    DISPLAY=:0 xset dpms force on 2>/dev/null || true
  fi
}

power_off() {
  if command -v cec-client >/dev/null 2>&1; then
    echo "standby 0" | cec-client -s -d 1 >/dev/null 2>&1 || true
  fi
  if [[ "${DISPLAY_SERVER}" == "wayland" ]]; then
    wlr-randr --output HDMI-A-1 --off 2>/dev/null || true
  else
    DISPLAY=:0 xset dpms force off 2>/dev/null || true
  fi
}

take_screenshot() {
  local out="$1"
  mkdir -p "$(dirname "${out}")"
  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v grim >/dev/null 2>&1; then
    grim "${out}"
  elif command -v scrot >/dev/null 2>&1; then
    DISPLAY=:0 scrot -o "${out}"
  else
    echo "No hay grim ni scrot instalado" >&2
    exit 1
  fi
  chmod 644 "${out}"
}

schedule_weekly_reboot() {
  local day="$1"
  local hhmm="$2"
  local cron_file="/etc/cron.d/rpi-kiosk-reboot"
  if [[ "${day}" -lt 0 ]]; then
    rm -f "${cron_file}"
    return 0
  fi
  local hh="${hhmm%:*}"
  local mm="${hhmm#*:}"
  echo "${mm} ${hh} * * ${day} root /sbin/reboot" > "${cron_file}"
  chmod 644 "${cron_file}"
}

case "${CMD}" in
  rotate) apply_rotation "${2:-0}" "${3:-1.0}" ;;
  power-on) power_on ;;
  power-off) power_off ;;
  screenshot) take_screenshot "${2:-/var/lib/rpi-kiosk/tmp/latest_screen.png}" ;;
  schedule-reboot) schedule_weekly_reboot "${2:-0}" "${3:-03:30}" ;;
  *) echo "Uso: $0 {rotate <deg> [scale]|power-on|power-off|screenshot <out>|schedule-reboot <day> <HH:MM>}" >&2; exit 1 ;;
esac
