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

update_kanshi_transform() {
  local out="$1"
  local tf="$2"
  [[ -z "${SOCK_USER}" || "${SOCK_USER}" == "root" ]] && return 0
  local uh
  uh="$(eval echo "~${SOCK_USER}")"
  local kdir="${uh}/.config/kanshi"
  local kcfg="${kdir}/config"
  mkdir -p "${kdir}" 2>/dev/null || true
  python3 - "${kcfg}" "${out}" "${tf}" <<'PYEOF' 2>/dev/null || true
import re, sys, pathlib
p = pathlib.Path(sys.argv[1])
out, tf = sys.argv[2], sys.argv[3]
if not p.exists() or not p.read_text(encoding="utf-8").strip():
    content = (
        "# BEGIN PIKIOSK-ROTATION\n"
        "profile pikiosk {\n"
        f"    output {out} transform {tf}\n"
        "}\n"
        "# END PIKIOSK-ROTATION\n"
    )
    p.write_text(content, encoding="utf-8")
else:
    text = p.read_text(encoding="utf-8")
    lines = text.splitlines()
    changed = False
    found_out = False
    for i, line in enumerate(lines):
        s = line.strip()
        if s.startswith(f"output {out} ") or s == f"output {out}":
            found_out = True
            if re.search(r"\btransform\s+\S+", line):
                new_line = re.sub(r"\btransform\s+\S+", f"transform {tf}", line)
            else:
                new_line = f"{line} transform {tf}"
            if new_line != line:
                lines[i] = new_line
                changed = True
    if not found_out:
        lines.extend([
            "",
            "# BEGIN PIKIOSK-ROTATION",
            "profile pikiosk {",
            f"    output {out} transform {tf}",
            "}",
            "# END PIKIOSK-ROTATION",
        ])
        changed = True
    if changed:
        p.write_text("\n".join(lines) + "\n", encoding="utf-8")
PYEOF
  chown -R "${SOCK_USER}:${SOCK_USER}" "${kdir}" 2>/dev/null || true
  pkill -HUP -u "${SOCK_USER}" -x kanshi >/dev/null 2>&1 || true
}

display_diag() {
  local wl_out="" wl_tf="" x_out="" x_line="" k_running=false k_exists=false hw_state="{}"
  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    wl_out="$(detect_wayland_output)"
    if [[ -n "${wl_out}" ]]; then
      wl_tf="$(run_in_wayland wlr-randr 2>/dev/null | awk -v t="${wl_out}" '/^[^[:space:]]/{in_t=($1==t)} in_t && /Transform:/{print tolower($2); exit}' || true)"
    fi
  elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xrandr >/dev/null 2>&1; then
    x_out="$(detect_x11_output)"
    if [[ -n "${x_out}" ]]; then
      x_line="$(run_in_x11 xrandr --query 2>/dev/null | awk -v t="${x_out}" '$1==t && $2=="connected"{print; exit}' || true)"
    fi
  fi
  pgrep -x kanshi >/dev/null 2>&1 && k_running=true || true
  if [[ -n "${SOCK_USER}" && "${SOCK_USER}" != "root" ]]; then
    local uh
    uh="$(eval echo "~${SOCK_USER}")"
    [[ -f "${uh}/.config/kanshi/config" ]] && k_exists=true || true
  fi
  [[ -f /dev/shm/rpi-kiosk-hw-rot-state ]] && hw_state="$(cat /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || echo '{}')"
  if command -v jq >/dev/null 2>&1; then
    jq -cn \
      --arg display_server "${DISPLAY_SERVER}" \
      --arg output "${wl_out:-${x_out}}" \
      --arg wayland_transform "${wl_tf}" \
      --arg x11_line "${x_line}" \
      --argjson kanshi_running "${k_running}" \
      --argjson kanshi_config_exists "${k_exists}" \
      --arg hw_rot_state "${hw_state}" \
      '{display_server:$display_server,output:$output,wayland_transform:$wayland_transform,x11_line:$x11_line,kanshi_running:$kanshi_running,kanshi_config_exists:$kanshi_config_exists,hw_rot_state:$hw_rot_state}'
  else
    printf '{"display_server":"%s","output":"%s","wayland_transform":"%s","kanshi_running":%s,"kanshi_config_exists":%s}\n' \
      "${DISPLAY_SERVER}" "${wl_out:-${x_out}}" "${wl_tf}" "${k_running}" "${k_exists}"
  fi
}

verify_wayland_transform() {
  local out="$1"
  local expected="$2"
  local raw actual
  raw="$(run_in_wayland wlr-randr 2>/dev/null || true)"
  [[ -z "${raw}" ]] && return 1
  actual="$(echo "${raw}" | awk -v target="${out}" '
    /^[^[:space:]]/ { in_t = ($1 == target) }
    in_t && /Transform:/ { print tolower($2); exit }
  ')"
  [[ "${actual}" == "$(echo "${expected}" | tr '[:upper:]' '[:lower:]')" ]]
}

verify_x11_rotation() {
  local out="$1"
  local expected="$2"
  local line
  line="$(run_in_x11 xrandr --query 2>/dev/null | awk -v target="${out}" '$1 == target && $2 == "connected" {print; exit}' || true)"
  [[ -z "${line}" ]] && return 1
  if [[ "${expected}" == "normal" ]]; then
    ! echo "${line}" | grep -qE '[[:space:]](left|right|inverted)[[:space:]]*\('
  else
    echo "${line}" | grep -qE "[[:space:]]${expected}[[:space:]]*\("
  fi
}

persist_display_config() {
  local rot="$1"
  local scale="$2"
  local mode="${3:-auto}"
  if [[ -f "${CONFIG}" ]] && command -v jq >/dev/null 2>&1; then
    jq --argjson rot "${rot}" --argjson sc "${scale}" --arg md "${mode}" \
      '.display = ((.display // {}) + {rotation:$rot, scale:$sc, rotation_mode:$md})' "${CONFIG}" > "${CONFIG}.tmp" \
      && chmod --reference="${CONFIG}" "${CONFIG}.tmp" 2>/dev/null || true
    if [[ -f "${CONFIG}.tmp" ]]; then
      chown --reference="${CONFIG}" "${CONFIG}.tmp" 2>/dev/null || true
      mv "${CONFIG}.tmp" "${CONFIG}"
    fi
  fi
}

emit_rotate_json() {
  local ok="$1" rot="$2" scale="$3" mode="$4" hw="$5" method="$6" out="$7" detail="$8"
  printf '{"rot":%s,"mode":"%s","hw_rotated":%s}\n' "${rot}" "${mode}" "${hw}" > /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || true
  chmod 644 /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || true
  if command -v jq >/dev/null 2>&1; then
    jq -cn \
      --argjson ok "${ok}" \
      --argjson rotation "${rot}" \
      --argjson scale "${scale}" \
      --arg rotation_mode "${mode}" \
      --arg display_server "${DISPLAY_SERVER}" \
      --arg output "${out}" \
      --argjson hw_rotated "${hw}" \
      --arg method "${method}" \
      --arg detail "${detail}" \
      '{ok:$ok,rotation:$rotation,scale:$scale,rotation_mode:$rotation_mode,display_server:$display_server,output:$output,hw_rotated:$hw_rotated,method:$method,detail:$detail}'
  else
    printf '{"ok":%s,"rotation":%s,"scale":%s,"rotation_mode":"%s","display_server":"%s","output":"%s","hw_rotated":%s,"method":"%s","detail":"%s"}\n' \
      "${ok}" "${rot}" "${scale}" "${mode}" "${DISPLAY_SERVER}" "${out}" "${hw}" "${method}" "${detail}"
  fi
}

detect_desktop_env

apply_rotation() {
  local rot="$1"
  local scale="${2:-1.0}"
  local mode="${3:-auto}"
  case "${mode}" in auto|hardware|software) ;; *) mode="auto" ;; esac
  persist_display_config "${rot}" "${scale}" "${mode}"

  local hw_ok=false
  local method="software_fallback"
  local out=""
  local detail=""
  local err=""

  if [[ "${mode}" == "software" ]]; then
    if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
      out="$(detect_wayland_output)"
      update_kanshi_transform "${out:-HDMI-A-1}" "normal"
      run_in_wayland wlr-randr --output "${out:-HDMI-A-1}" --transform normal >/dev/null 2>&1 || true
    elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xrandr >/dev/null 2>&1; then
      out="$(detect_x11_output)"
      run_in_x11 xrandr --output "${out:-HDMI-1}" --rotate normal >/dev/null 2>&1 || true
    fi
    method="software_forced"
    detail="Rotación forzada en reproductor (CSS/mpv)."
    emit_rotate_json true "${rot}" "${scale}" "${mode}" false "${method}" "${out}" "${detail}"
    return 0
  fi

  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="90"
    [[ "${rot}" == "180" ]] && tf="180"
    [[ "${rot}" == "270" ]] && tf="270"
    out="$(detect_wayland_output)"
    [[ -z "${out}" ]] && out="HDMI-A-1"
    update_kanshi_transform "${out}" "${tf}"
    if err="$(run_in_wayland wlr-randr --output "${out}" --transform "${tf}" --scale "${scale}" 2>&1)" \
       || err="$(run_in_wayland wlr-randr --output "${out}" --transform "${tf}" 2>&1)"; then
      sleep 0.35
      if verify_wayland_transform "${out}" "${tf}"; then
        hw_ok=true
        method="wlr-randr"
        detail="Verificado via wlr-randr en ${out} (${tf})."
      else
        detail="wlr-randr respondió OK pero ${out} no quedó en ${tf} (posible kanshi/labwc); usando respaldo CSS/mpv."
      fi
    else
      detail="wlr-randr falló en ${out}: ${err:-error desconocido}. Usando respaldo CSS/mpv."
    fi
  elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xrandr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="right"
    [[ "${rot}" == "180" ]] && tf="inverted"
    [[ "${rot}" == "270" ]] && tf="left"
    out="$(detect_x11_output)"
    [[ -z "${out}" ]] && out="HDMI-1"
    if err="$(run_in_x11 xrandr --output "${out}" --rotate "${tf}" 2>&1)"; then
      sleep 0.25
      if verify_x11_rotation "${out}" "${tf}"; then
        hw_ok=true
        method="xrandr"
        detail="Verificado via xrandr en ${out} (${tf})."
      else
        detail="xrandr no confirmó ${tf} en ${out}; usando respaldo CSS/mpv."
      fi
    else
      detail="xrandr falló en ${out}: ${err:-error desconocido}. Usando respaldo CSS/mpv."
    fi
  elif [[ "${DISPLAY_SERVER}" == "drm" ]]; then
    method="mpv_drm"
    detail="Salida DRM directa: se aplicará en mpv (--video-rotate=${rot})."
  else
    detail="Sin herramienta de compositor (${DISPLAY_SERVER}); usando rotación automática en reproductor (CSS/mpv)."
  fi

  emit_rotate_json true "${rot}" "${scale}" "${mode}" "${hw_ok}" "${method}" "${out}" "${detail}"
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
  rotate) apply_rotation "${2:-0}" "${3:-1.0}" "${4:-auto}" ;;
  power-on) power_on ;;
  power-off) power_off ;;
  screenshot) take_screenshot "${2:-/var/lib/rpi-kiosk/tmp/latest_screen.png}" ;;
  schedule-reboot) schedule_weekly_reboot "${2:-0}" "${3:-03:30}" ;;
  diag) display_diag ;;
  *) echo "Uso: $0 {rotate <deg> [scale] [mode]|power-on|power-off|screenshot <out>|schedule-reboot <day> <HH:MM>|diag}" >&2; exit 1 ;;
esac
