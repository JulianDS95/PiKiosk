#!/usr/bin/env bash
# Control de pantalla para PiKiosk: rotación (0/90/180/270), escala, HDMI-CEC, screenshot y reinicio semanal.
set -euo pipefail

CMD="${1:-status}"
CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
DISPLAY_SERVER="$(jq -r '.display_server // "x11"' /etc/rpi-kiosk/hw-profile.json 2>/dev/null || echo 'x11')"
SOCK_USER=""
FOUND_XDG=""
FOUND_WL=""
FOUND_DISP=""
FOUND_XAUTH=""

detect_desktop_env() {
  local wl_sock=""
  for rd in /run/user/*; do
    [[ -d "${rd}" ]] || continue
    wl_sock="$(find "${rd}" -maxdepth 1 -type s -name 'wayland-*' ! -name '*.lock' 2>/dev/null | sort | head -n1 || true)"
    if [[ -n "${wl_sock}" ]]; then
      FOUND_XDG="${rd}"
      FOUND_WL="$(basename "${wl_sock}")"
      SOCK_USER="$(stat -c '%U' "${wl_sock}" 2>/dev/null || true)"
      DISPLAY_SERVER="wayland"
      return 0
    fi
  done

  local x_sock=""
  x_sock="$(find /tmp/.X11-unix -maxdepth 1 -type s -name 'X*' 2>/dev/null | sort | head -n1 || true)"
  if [[ -n "${x_sock}" ]]; then
    local x_num="${x_sock##*/X}"
    FOUND_DISP=":${x_num}"
    SOCK_USER="$(stat -c '%U' "${x_sock}" 2>/dev/null || true)"
    if [[ -n "${SOCK_USER}" && "${SOCK_USER}" != "root" ]]; then
      local uh
      uh="$(eval echo "~${SOCK_USER}")"
      [[ -f "${uh}/.Xauthority" ]] && FOUND_XAUTH="${uh}/.Xauthority"
    fi
    DISPLAY_SERVER="x11"
    return 0
  fi

  if ls /dev/dri/card* >/dev/null 2>&1 || [[ -e /dev/fb0 ]]; then
    DISPLAY_SERVER="drm"
  fi
}

run_in_wayland() {
  if [[ -n "${SOCK_USER}" && "${SOCK_USER}" != "root" && "$(id -u)" -eq 0 ]] && command -v runuser >/dev/null 2>&1; then
    runuser -u "${SOCK_USER}" -- env XDG_RUNTIME_DIR="${FOUND_XDG}" WAYLAND_DISPLAY="${FOUND_WL}" "$@"
  else
    XDG_RUNTIME_DIR="${FOUND_XDG:-${XDG_RUNTIME_DIR:-}}" WAYLAND_DISPLAY="${FOUND_WL:-${WAYLAND_DISPLAY:-}}" "$@"
  fi
}

run_in_x11() {
  local xauth="${FOUND_XAUTH:-${XAUTHORITY:-}}"
  if [[ -n "${xauth}" ]]; then
    DISPLAY="${FOUND_DISP:-:0}" XAUTHORITY="${xauth}" "$@"
  else
    DISPLAY="${FOUND_DISP:-:0}" "$@"
  fi
}

detect_wayland_output() {
  local raw
  raw="$(run_in_wayland wlr-randr 2>/dev/null || true)"
  [[ -z "${raw}" ]] && { echo ""; return 0; }
  local out
  out="$(echo "${raw}" | awk '/^[^[:space:]]/ {name=$1; enabled=($0 ~ /enabled/ || $0 !~ /disabled/); if (enabled && name ~ /^HDMI/) {print name; exit}}')"
  [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/^[^[:space:]]/ {name=$1; if ($0 ~ /enabled/) {print name; exit}}')"
  [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/^HDMI/ {print $1; exit}')"
  [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/^[^[:space:]]/ {print $1; exit}')"
  echo "${out}"
}

detect_x11_output() {
  local raw
  raw="$(run_in_x11 xrandr --query 2>/dev/null || true)"
  [[ -z "${raw}" ]] && { echo ""; return 0; }
  local out
  out="$(echo "${raw}" | awk '/^HDMI.* connected/ {print $1; exit}')"
  [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/ connected/ {print $1; exit}')"
  echo "${out}"
}

persist_display_config() {
  local rot="$1"
  local scale="$2"
  if [[ -f "${CONFIG}" ]] && command -v jq >/dev/null 2>&1; then
    jq --argjson rot "${rot}" --argjson sc "${scale}" \
      '.display = ((.display // {}) + {rotation:$rot, scale:$sc})' "${CONFIG}" > "${CONFIG}.tmp" \
      && chmod --reference="${CONFIG}" "${CONFIG}.tmp" 2>/dev/null || true
    if [[ -f "${CONFIG}.tmp" ]]; then
      chown --reference="${CONFIG}" "${CONFIG}.tmp" 2>/dev/null || true
      mv "${CONFIG}.tmp" "${CONFIG}"
    fi
  fi
}

emit_rotate_json() {
  local ok="$1" rot="$2" scale="$3" hw="$4" method="$5" out="$6" detail="$7"
  if command -v jq >/dev/null 2>&1; then
    jq -n \
      --argjson ok "${ok}" \
      --argjson rotation "${rot}" \
      --argjson scale "${scale}" \
      --arg display_server "${DISPLAY_SERVER}" \
      --arg output "${out}" \
      --argjson hw_rotated "${hw}" \
      --arg method "${method}" \
      --arg detail "${detail}" \
      '{ok:$ok,rotation:$rotation,scale:$scale,display_server:$display_server,output:$output,hw_rotated:$hw_rotated,method:$method,detail:$detail}'
  else
    printf '{"ok":%s,"rotation":%s,"scale":%s,"display_server":"%s","output":"%s","hw_rotated":%s,"method":"%s","detail":"%s"}\n' \
      "${ok}" "${rot}" "${scale}" "${DISPLAY_SERVER}" "${out}" "${hw}" "${method}" "${detail}"
  fi
}

detect_desktop_env

apply_rotation() {
  local rot="$1"
  local scale="${2:-1.0}"
  persist_display_config "${rot}" "${scale}"

  local hw_ok=false
  local method="software_fallback"
  local out=""
  local detail=""
  local err=""

  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="90"
    [[ "${rot}" == "180" ]] && tf="180"
    [[ "${rot}" == "270" ]] && tf="270"
    out="$(detect_wayland_output)"
    [[ -z "${out}" ]] && out="HDMI-A-1"
    if err="$(run_in_wayland wlr-randr --output "${out}" --transform "${tf}" --scale "${scale}" 2>&1)"; then
      hw_ok=true
      method="wlr-randr"
      detail="Rotado via wlr-randr en ${out}"
    elif err="$(run_in_wayland wlr-randr --output "${out}" --transform "${tf}" 2>&1)"; then
      hw_ok=true
      method="wlr-randr"
      detail="Rotado via wlr-randr en ${out}"
    else
      detail="wlr-randr falló en ${out}: ${err:-error desconocido}. Usando rotación en reproductor."
    fi
  elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xrandr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="right"
    [[ "${rot}" == "180" ]] && tf="inverted"
    [[ "${rot}" == "270" ]] && tf="left"
    out="$(detect_x11_output)"
    [[ -z "${out}" ]] && out="HDMI-1"
    if err="$(run_in_x11 xrandr --output "${out}" --rotate "${tf}" 2>&1)"; then
      hw_ok=true
      method="xrandr"
      detail="Rotado via xrandr en ${out}"
    else
      detail="xrandr falló en ${out}: ${err:-error desconocido}. Usando rotación en reproductor."
    fi
  elif [[ "${DISPLAY_SERVER}" == "drm" ]]; then
    method="mpv_drm"
    detail="Salida DRM directa: se aplicará en mpv (--video-rotate=${rot})."
  else
    detail="Sin herramienta de compositor (${DISPLAY_SERVER}); usando rotación automática en reproductor (CSS/mpv)."
  fi

  emit_rotate_json true "${rot}" "${scale}" "${hw_ok}" "${method}" "${out}" "${detail}"
}

power_on() {
  if command -v cec-client >/dev/null 2>&1; then
    echo "on 0" | cec-client -s -d 1 >/dev/null 2>&1 || true
  fi
  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    local out
    out="$(detect_wayland_output)"
    run_in_wayland wlr-randr --output "${out:-HDMI-A-1}" --on 2>/dev/null || true
  elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xset >/dev/null 2>&1; then
    run_in_x11 xset dpms force on 2>/dev/null || true
  fi
}

power_off() {
  if command -v cec-client >/dev/null 2>&1; then
    echo "standby 0" | cec-client -s -d 1 >/dev/null 2>&1 || true
  fi
  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    local out
    out="$(detect_wayland_output)"
    run_in_wayland wlr-randr --output "${out:-HDMI-A-1}" --off 2>/dev/null || true
  elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xset >/dev/null 2>&1; then
    run_in_x11 xset dpms force off 2>/dev/null || true
  fi
}

take_screenshot() {
  local out="$1"
  mkdir -p "$(dirname "${out}")"
  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v grim >/dev/null 2>&1; then
    run_in_wayland grim "${out}"
  elif command -v scrot >/dev/null 2>&1; then
    run_in_x11 scrot -o "${out}"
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
