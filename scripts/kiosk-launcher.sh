#!/usr/bin/env bash
# Orquestador de pantalla completa real para PiKiosk.
# Soporta X11, Wayland/labwc, auto-arranque seguro al encender y cambio en vivo a URLs web nativas.
set -euo pipefail

USER_UID="$(id -u)"
USER_HOME="${HOME:-/home/$(id -un)}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${USER_UID}}"
if [[ -d "${XDG_RUNTIME_DIR}" && -w "${XDG_RUNTIME_DIR}" ]]; then
  LOCK_FILE="${XDG_RUNTIME_DIR}/rpi-kiosk-launcher.lock"
else
  LOCK_FILE="/tmp/rpi-kiosk-launcher-${USER_UID}.lock"
fi

# Evitar instancias duplicadas si arrancan systemd y autostart de escritorio a la vez
exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  echo "[*] Ya existe una instancia activa de kiosk-launcher.sh; saliendo."
  exit 0
fi

CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
HW_PROFILE="${KIOSK_HW_PROFILE:-/etc/rpi-kiosk/hw-profile.json}"
HTTP_PORT="$(jq -r '.http_port // 8080' "${CONFIG}" 2>/dev/null || echo "8080")"
DISPLAY_OVERRIDE="$(jq -r '.hardware.display_server_override // "auto"' "${CONFIG}" 2>/dev/null || echo "auto")"
PLAYBACK_MODE="$(jq -r '.hardware.playback_mode // "hybrid_auto"' "${CONFIG}" 2>/dev/null || echo "hybrid_auto")"
AUDIO_AUTOPLAY="$(jq -r '.hardware.audio_autoplay // false' "${CONFIG}" 2>/dev/null || echo "false")"

DISPLAY_SERVER="$(jq -r '.display_server // "x11"' "${HW_PROFILE}" 2>/dev/null || echo "x11")"
[[ "${DISPLAY_OVERRIDE}" != "auto" ]] && DISPLAY_SERVER="${DISPLAY_OVERRIDE}"
HW_FAMILY="$(jq -r '.family // ""' "${HW_PROFILE}" 2>/dev/null || echo "")"
MPV_HWDEC="$(jq -r '.mpv_hwdec // "auto-safe"' "${HW_PROFILE}" 2>/dev/null || echo "auto-safe")"
RAM_MB="$(jq -r '.ram_mb // 1024' "${HW_PROFILE}" 2>/dev/null || echo "1024")"
MPV_DEMUX_BUF="32MiB"
if [[ "${RAM_MB}" =~ ^[0-9]+$ ]]; then
  if [[ "${RAM_MB}" -le 600 ]]; then
    MPV_DEMUX_BUF="16MiB"
  elif [[ "${RAM_MB}" -gt 1400 ]]; then
    MPV_DEMUX_BUF="64MiB"
  fi
fi
ROT_CACHE_DIR="/var/lib/rpi-kiosk/cache/rot"
CHROMIUM_EXTRA="$(jq -r '.chromium_extra // ""' "${HW_PROFILE}" 2>/dev/null || echo "")"

HAS_NEON="$(jq -r 'if .has_neon == null then true else .has_neon end' "${HW_PROFILE}" 2>/dev/null || echo "true")"
SYS_ARCH="$(uname -m)"
if [[ "${SYS_ARCH}" == "armv6l" ]] || ([[ "${SYS_ARCH}" != "aarch64" && "${SYS_ARCH}" != "x86_64" ]] && ! grep -qwE 'neon|asimd' /proc/cpuinfo 2>/dev/null); then
  HAS_NEON="false"
fi

CHROME_BIN="$(command -v chromium || command -v chromium-browser || true)"
MPV_BIN="$(command -v mpv || true)"
FEH_BIN="$(command -v feh || true)"
NETSURF_BIN="$(command -v netsurf-gtk || command -v netsurf || true)"
RENDER_PY="/opt/rpi-kiosk/scripts/render-pairing-png.py"
if [[ "${HAS_NEON}" == "true" && -z "${CHROME_BIN}" ]]; then
  echo "[!] No se encontró chromium ni chromium-browser instalado." >&2
  exit 1
fi
if [[ "${HAS_NEON}" == "false" ]]; then
  echo "[*] Hardware sin NEON (ej. Raspberry Pi 1 / Zero W ARMv6): usando modo liviano mpv/feh sin Chromium."
fi

TMP_PROFILE="/dev/shm/rpi-kiosk-chromium-${USER_UID}"
mkdir -p "${TMP_PROFILE}"

has_desktop_manager() {
  systemctl is-active --quiet display-manager.service 2>/dev/null && return 0
  systemctl is-enabled --quiet display-manager.service 2>/dev/null && return 0
  systemctl is-active --quiet lightdm.service 2>/dev/null && return 0
  systemctl is-enabled --quiet lightdm.service 2>/dev/null && return 0
  return 1
}

detect_and_wait_display() {
  local max_wait=90
  if ! has_desktop_manager; then
    max_wait=12
  fi
  local waited=0
  while [[ "${waited}" -lt "${max_wait}" ]]; do
    # 1. Detectar socket Wayland activo (labwc / wayfire)
    if [[ "${DISPLAY_OVERRIDE}" != "x11" && -d "${XDG_RUNTIME_DIR}" ]]; then
      local wl_sock
      wl_sock="$(find "${XDG_RUNTIME_DIR}" -maxdepth 1 -type s -name 'wayland-*' ! -name '*.lock' 2>/dev/null | head -n1 || true)"
      if [[ -n "${wl_sock}" ]]; then
        export WAYLAND_DISPLAY="$(basename "${wl_sock}")"
        DISPLAY_SERVER="wayland"
        echo "[*] Wayland detectado: WAYLAND_DISPLAY=${WAYLAND_DISPLAY} (XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR})"
        return 0
      fi
    fi

    # 2. Detectar cualquier socket X11 activo (:0, :1, etc.)
    local x_sock
    x_sock="$(find /tmp/.X11-unix -maxdepth 1 -type s -name 'X*' 2>/dev/null | sort | head -n1 || true)"
    if [[ -n "${x_sock}" ]]; then
      local x_num="${x_sock##*/X}"
      export DISPLAY=":${x_num}"
      [[ -f "${USER_HOME}/.Xauthority" ]] && export XAUTHORITY="${USER_HOME}/.Xauthority"
      DISPLAY_SERVER="x11"
      echo "[*] X11 detectado: DISPLAY=${DISPLAY}"
      return 0
    fi

    sleep 1
    waited=$((waited + 1))
  done

  # 3. Fallback directo DRM (Raspberry Pi OS Lite sin escritorio)
  if ls /dev/dri/card* >/dev/null 2>&1 || [[ -e /dev/fb0 ]]; then
    DISPLAY_SERVER="drm"
    echo "[*] Sin escritorio X11/Wayland; usando salida directa DRM/framebuffer."
    return 0
  fi

  echo "[!] No se detectó sesión gráfica ni salida DRM tras ${max_wait}s." >&2
  return 1
}

export XCURSOR_THEME="pikiosk-hidden"
export XCURSOR_PATH="/usr/share/icons:${USER_HOME}/.icons"
export XCURSOR_SIZE=1

disable_desktop_chrome() {
  # Detener demonios de notificaciones de escritorio en X11 y Wayland
  pkill -x dunst notify-osd mako swaync xfce4-notifyd lxqt-notificationd 2>/dev/null || true
  if command -v gsettings >/dev/null 2>&1; then
    gsettings set org.gnome.desktop.interface cursor-theme 'pikiosk-hidden' 2>/dev/null || true
    gsettings set org.gnome.desktop.interface cursor-size 1 2>/dev/null || true
  fi
  if [[ "${DISPLAY_SERVER}" == "x11" ]]; then
    xset s off -dpms s noblank 2>/dev/null || true
    command -v xdotool >/dev/null 2>&1 && xdotool mousemove 9999 9999 2>/dev/null || true
    if command -v unclutter >/dev/null 2>&1; then
      pkill -x unclutter 2>/dev/null || true
      unclutter -idle 0 -root -noevents >/dev/null 2>&1 &
    fi
  elif [[ "${DISPLAY_SERVER}" == "wayland" ]]; then
    pkill -x swayidle 2>/dev/null || true
    wlr-randr --output HDMI-A-1 --on 2>/dev/null || true
  fi
}

wait_for_api() {
  for _ in $(seq 1 60); do
    curl -fsS --max-time 2 "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  return 1
}

CHROME_PID=""
stop_child() {
  if [[ -n "${CHROME_PID}" ]] && kill -0 "${CHROME_PID}" 2>/dev/null; then
    kill -TERM "${CHROME_PID}" 2>/dev/null || true
    for _ in $(seq 1 10); do
      kill -0 "${CHROME_PID}" 2>/dev/null || break
      sleep 0.2
    done
    kill -KILL "${CHROME_PID}" 2>/dev/null || true
  fi
  CHROME_PID=""
}
trap 'stop_child; exit 0' INT TERM EXIT

write_clean_chromium_prefs() {
  local prefs="$1"
  mkdir -p "$(dirname "${prefs}")"
  python3 - "${prefs}" <<'PYEOF'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
try:
    data = json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}
except Exception:
    data = {}
data["credentials_enable_service"] = False
data["translate"] = {"enabled": False}
data["translate_blocked_languages"] = ["es", "en", "pt", "fr", "de", "it", "ca", "ja", "zh-CN", "ru"]
data["intl"] = {"accept_languages": "es-AR,es,en"}
data["distribution"] = {"suppress_first_run_bubble": True, "show_welcome_page": False, "skip_first_run_ui": True}
data["session"] = {"restore_on_startup": 4}
prof = data.setdefault("profile", {})
prof["exit_type"] = "Normal"
prof["exited_cleanly"] = True
prof["password_manager_enabled"] = False
dcs = prof.setdefault("default_content_setting_values", {})
for k in ("notifications", "geolocation", "media_stream", "media_stream_mic", "media_stream_camera", "popups", "automatic_downloads", "clipboard", "sensors"):
    dcs[k] = 2
p.write_text(json.dumps(data), encoding="utf-8")
PYEOF
}

start_chromium_bg() {
  local url="$1"
  local mute_flag="--mute-audio"
  [[ "${AUDIO_AUTOPLAY}" == "true" ]] && mute_flag=""

  local wayland_flags=""
  if [[ "${DISPLAY_SERVER}" == "wayland" ]]; then
    wayland_flags="--ozone-platform=wayland --enable-features=UseOzonePlatform"
  else
    wayland_flags="--ozone-platform=x11"
  fi

  local prefs="${TMP_PROFILE}/Default/Preferences"
  write_clean_chromium_prefs "${prefs}"
  rm -f "${TMP_PROFILE}/SingletonLock" "${TMP_PROFILE}/SingletonSocket" "${TMP_PROFILE}/SingletonCookie" 2>/dev/null || true

  local extra_flags="${CHROMIUM_EXTRA}"
  local chrome_exec="${CHROME_BIN}"
  local hw_family
  hw_family="$(jq -r '.family // ""' "${HW_PROFILE}" 2>/dev/null || echo "")"
  if [[ "${hw_family}" == "pi3" || "${hw_family}" == "pi2" || "${hw_family}" == "zero2w" ]]; then
    # Omitir el wrapper /usr/bin/chromium de RPi OS que inyecta --enable-gpu-rasterization --use-angle=gles --force-renderer-accessibility
    if [[ -x /usr/lib/chromium/chromium ]]; then
      chrome_exec="/usr/lib/chromium/chromium"
    fi
    # En Pi 3B+ / Trixie (VideoCore IV), --enable-gpu-rasterization + --enable-low-end-device-mode + GMB/V4L2 causan pantallazos negros
    extra_flags="$(echo "${extra_flags}" | sed 's/--enable-low-end-device-mode//g; s/--enable-gpu-rasterization//g')"
    [[ "${extra_flags}" != *"--disable-gpu-rasterization"* ]] && extra_flags="${extra_flags} --disable-gpu-rasterization"
    [[ "${extra_flags}" != *"--disable-gpu-memory-buffer-video-frames"* ]] && extra_flags="${extra_flags} --disable-gpu-memory-buffer-video-frames"
    [[ "${extra_flags}" != *"--disable-accelerated-video-decode"* ]] && extra_flags="${extra_flags} --disable-accelerated-video-decode"
  fi

  echo "[*] Abriendo en Chromium kiosco (${chrome_exec}): ${url}"
  # shellcheck disable=SC2086
  XCURSOR_THEME="pikiosk-hidden" XCURSOR_PATH="/usr/share/icons:${USER_HOME}/.icons" XCURSOR_SIZE=1 \
  "${chrome_exec}" --kiosk "${url}" \
    --user-data-dir="${TMP_PROFILE}" \
    --disk-cache-dir="/dev/shm/rpi-kiosk-webcache-${USER_UID}" \
    --disk-cache-size=67108864 \
    --media-cache-size=67108864 \
    --lang=es --accept-lang=es-AR,es \
    --noerrdialogs --disable-infobars --disable-session-crashed-bubble --disable-restore-session-state \
    --disable-features=Translate,TranslateUI,OptimizationHints,MediaRouter,InfiniteSessionRestore,AutofillServerCommunication,PrivacySandboxSettings4,PushMessaging \
    --disable-translate --disable-notifications --deny-permission-prompts --disable-save-password-bubble \
    --disable-popup-blocking --disable-sync --disable-default-apps --disable-component-update --disable-extensions \
    --suppress-message-center-popups --simulate-outdated-no-au="Tue, 31 Dec 2099 23:59:59 GMT" \
    --overscroll-history-navigation=0 --disable-pinch \
    --disable-renderer-backgrounding --disable-background-timer-throttling --disable-backgrounding-occluded-windows \
    --no-first-run --no-default-browser-check --check-for-update-interval=31536000 \
    --password-store=basic --autoplay-policy=no-user-gesture-required ${mute_flag} \
    ${wayland_flags} ${extra_flags} &
  CHROME_PID=$!
}

detect_and_wait_display || exit 1
disable_desktop_chrome
wait_for_api || echo "[!] API tardó en responder; cargando escena local de respaldo."

DISPLAY_STATE_FILE="/var/lib/rpi-kiosk/state/display_settings.json"
read_saved_rotation() {
  local r=""
  [[ -f "${DISPLAY_STATE_FILE}" ]] && r="$(jq -r '.rotation // empty' "${DISPLAY_STATE_FILE}" 2>/dev/null || true)"
  [[ -z "${r}" && -f "${CONFIG}" ]] && r="$(jq -r '.display.rotation // empty' "${CONFIG}" 2>/dev/null || true)"
  echo "${r:-0}"
}
read_saved_scale() {
  local s=""
  [[ -f "${DISPLAY_STATE_FILE}" ]] && s="$(jq -r '.scale // empty' "${DISPLAY_STATE_FILE}" 2>/dev/null || true)"
  [[ -z "${s}" && -f "${CONFIG}" ]] && s="$(jq -r '.display.scale // empty' "${CONFIG}" 2>/dev/null || true)"
  echo "${s:-1.0}"
}
read_saved_rot_mode() {
  local m=""
  [[ -f "${DISPLAY_STATE_FILE}" ]] && m="$(jq -r '.rotation_mode // empty' "${DISPLAY_STATE_FILE}" 2>/dev/null || true)"
  [[ -z "${m}" && -f "${CONFIG}" ]] && m="$(jq -r '.display.rotation_mode // empty' "${CONFIG}" 2>/dev/null || true)"
  case "${m}" in auto|hardware|software) echo "${m}" ;; *) echo "auto" ;; esac
}
HW_ROTATED="false"
apply_output_rotation() {
  local rot="$1"
  local scale="${2:-1.0}"
  local mode="${3:-auto}"
  HW_ROTATED="false"
  if [[ "${mode}" == "software" ]]; then
    if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
      local raw out
      raw="$(wlr-randr 2>/dev/null || true)"
      out="$(echo "${raw}" | awk '/^[^[:space:]]/ {name=$1; if (name ~ /^HDMI/) {print name; exit}}')"
      wlr-randr --output "${out:-HDMI-A-1}" --transform normal >/dev/null 2>&1 || true
    elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xrandr >/dev/null 2>&1; then
      local raw out
      raw="$(xrandr --query 2>/dev/null || true)"
      out="$(echo "${raw}" | awk '/^HDMI.* connected/ {print $1; exit}')"
      xrandr --output "${out:-HDMI-1}" --rotate normal >/dev/null 2>&1 || true
    fi
    printf '{"rot":%s,"mode":"%s","hw_rotated":false}\n' "${rot}" "${mode}" > /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || true
    chmod 644 /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || true
    return 0
  fi

  if [[ "${DISPLAY_SERVER}" == "wayland" ]] && command -v wlr-randr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="90"
    [[ "${rot}" == "180" ]] && tf="180"
    [[ "${rot}" == "270" ]] && tf="270"
    local raw out target_out actual
    raw="$(wlr-randr 2>/dev/null || true)"
    out="$(echo "${raw}" | awk '/^[^[:space:]]/ {name=$1; enabled=($0 ~ /enabled/ || $0 !~ /disabled/); if (enabled && name ~ /^HDMI/) {print name; exit}}')"
    [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/^[^[:space:]]/ {name=$1; if ($0 ~ /enabled/) {print name; exit}}')"
    [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/^HDMI/ {print $1; exit}')"
    [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/^[^[:space:]]/ {print $1; exit}')"
    target_out="${out:-HDMI-A-1}"
    actual="$(echo "${raw}" | awk -v t="${target_out}" '/^[^[:space:]]/{in_t=($1==t)} in_t && /Transform:/{print tolower($2); exit}' || true)"
    if [[ "${actual}" == "${tf}" ]]; then
      HW_ROTATED="true"
    elif wlr-randr --output "${target_out}" --transform "${tf}" --scale "${scale}" >/dev/null 2>&1 \
       || wlr-randr --output "${target_out}" --transform "${tf}" >/dev/null 2>&1; then
      sleep 0.35
      actual="$(wlr-randr 2>/dev/null | awk -v t="${target_out}" '/^[^[:space:]]/{in_t=($1==t)} in_t && /Transform:/{print tolower($2); exit}' || true)"
      [[ "${actual}" == "${tf}" ]] && HW_ROTATED="true"
    fi
  elif [[ "${DISPLAY_SERVER}" == "x11" ]] && command -v xrandr >/dev/null 2>&1; then
    local tf="normal"
    [[ "${rot}" == "90" ]] && tf="right"
    [[ "${rot}" == "180" ]] && tf="inverted"
    [[ "${rot}" == "270" ]] && tf="left"
    local raw out target_out line
    raw="$(xrandr --query 2>/dev/null || true)"
    out="$(echo "${raw}" | awk '/^HDMI.* connected/ {print $1; exit}')"
    [[ -z "${out}" ]] && out="$(echo "${raw}" | awk '/ connected/ {print $1; exit}')"
    target_out="${out:-HDMI-1}"
    line="$(echo "${raw}" | awk -v t="${target_out}" '$1==t && $2=="connected"{print; exit}' || true)"
    if [[ "${tf}" == "normal" ]] && ! echo "${line}" | grep -qE '[[:space:]](left|right|inverted)[[:space:]]*\('; then
      HW_ROTATED="true"
    elif [[ "${tf}" != "normal" ]] && echo "${line}" | grep -qE "[[:space:]]${tf}[[:space:]]*\("; then
      HW_ROTATED="true"
    elif xrandr --output "${target_out}" --rotate "${tf}" >/dev/null 2>&1; then
      sleep 0.25
      line="$(xrandr --query 2>/dev/null | awk -v t="${target_out}" '$1==t && $2=="connected"{print; exit}' || true)"
      if [[ "${tf}" == "normal" ]]; then
        ! echo "${line}" | grep -qE '[[:space:]](left|right|inverted)[[:space:]]*\(' && HW_ROTATED="true"
      elif echo "${line}" | grep -qE "[[:space:]]${tf}[[:space:]]*\("; then
        HW_ROTATED="true"
      fi
    fi
  fi
  printf '{"rot":%s,"mode":"%s","hw_rotated":%s}\n' "${rot}" "${mode}" "${HW_ROTATED}" > /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || true
  chmod 644 /dev/shm/rpi-kiosk-hw-rot-state 2>/dev/null || true
}

CURRENT_ROT="$(read_saved_rotation)"
CURRENT_SCALE="$(read_saved_scale)"
CURRENT_ROT_MODE="$(read_saved_rot_mode)"
LAST_ROT_SIG="${CURRENT_ROT}|${CURRENT_SCALE}|${CURRENT_ROT_MODE}"
apply_output_rotation "${CURRENT_ROT}" "${CURRENT_SCALE}" "${CURRENT_ROT_MODE}"

LOCAL_SCREEN="http://127.0.0.1:${HTTP_PORT}/kiosk-screen.html"
ACTIVE_KEY=""
ACTIVE_IS_NATIVE="0"
LAST_ONLINE="unknown"
MPV_BIN="$(command -v mpv || true)"
RUNTIME_TMP="/dev/shm"
[[ -d "${XDG_RUNTIME_DIR}" && -w "${XDG_RUNTIME_DIR}" ]] && RUNTIME_TMP="${XDG_RUNTIME_DIR}"
PAIRING_PNG="${RUNTIME_TMP}/rpi-kiosk-pairing-${USER_UID}.png"
INFO_PNG="${RUNTIME_TMP}/rpi-kiosk-info-${USER_UID}.png"
LAST_PAIRING_SIG=""

pick_python_with_pil() {
  if [[ -x /opt/rpi-kiosk/venv/bin/python3 ]] && /opt/rpi-kiosk/venv/bin/python3 -c "import PIL, qrcode" >/dev/null 2>&1; then
    echo "/opt/rpi-kiosk/venv/bin/python3"
  else
    echo "python3"
  fi
}

render_pairing_card() {
  local ip="$1" url="$2" host="$3" ap_ssid="$4" online="$5"
  local py_bin
  py_bin="$(pick_python_with_pil)"
  mkdir -p "$(dirname "${PAIRING_PNG}")"
  "${py_bin}" "${RENDER_PY}" --pairing "${ip}" "${url}" "${host}" "${ap_ssid}" "${online}" "${PAIRING_PNG}" >/dev/null 2>&1 || true
}

render_info_card() {
  local title="$1" subtitle="$2" detail="$3"
  local py_bin
  py_bin="$(pick_python_with_pil)"
  mkdir -p "$(dirname "${INFO_PNG}")"
  "${py_bin}" "${RENDER_PY}" --info "${title}" "${subtitle}" "${detail}" "${INFO_PNG}" >/dev/null 2>&1 || true
}

start_image_bg() {
  local delay="$1"
  shift
  local use_feh=false
  if [[ -n "${FEH_BIN}" && "${DISPLAY_SERVER}" == "x11" ]]; then
    if [[ "${CURRENT_ROT}" == "0" || "${HW_ROTATED}" == "true" ]]; then
      use_feh=true
    fi
  fi
  if [[ "${use_feh}" == "true" ]]; then
    if [[ "$#" -eq 1 ]]; then
      "${FEH_BIN}" --fullscreen --hide-pointer --auto-zoom --borderless --no-menus --reload 3 "$@" &
    else
      "${FEH_BIN}" --fullscreen --hide-pointer --auto-zoom --borderless --no-menus --slideshow-delay "${delay}" "$@" &
    fi
    CHROME_PID=$!
  elif [[ -n "${MPV_BIN}" ]]; then
    local vo_flag=""
    local rot_flag=""
    [[ "${DISPLAY_SERVER}" == "drm" ]] && vo_flag="--vo=drm"
    if [[ "${HW_ROTATED}" != "true" && "${CURRENT_ROT}" != "0" ]]; then
      rot_flag="--video-rotate=${CURRENT_ROT}"
    fi
    local loop_flag="--loop-playlist=inf"
    [[ "$#" -eq 1 ]] && loop_flag="--loop-file=inf"
    "${MPV_BIN}" ${vo_flag} ${rot_flag} --fs --no-osc --no-osd-bar --osd-level=0 --really-quiet \
      --cursor-autohide=always --background-color=#0f172a --force-window=immediate \
      --panscan=0 --keepaspect=yes --framedrop=vo \
      --cache=yes --demuxer-max-bytes="${MPV_DEMUX_BUF}" --demuxer-max-back-bytes="${MPV_DEMUX_BUF}" \
      --demuxer-seekable-cache=yes --prefetch-playlist=yes \
      --image-display-duration="${delay}" ${loop_flag} "$@" &
    CHROME_PID=$!
  fi
}

SEAMLESS_LUA="${RUNTIME_TMP}/pikiosk-seamless-${USER_UID}.lua"
write_seamless_lua() {
  cat >"${SEAMLESS_LUA}" <<'LUAEOF'
-- PiKiosk: evita el parpadeo negro al llegar al final del video (EOF)
-- Salta al inicio o al siguiente archivo ANTES de vaciar el decodificador.
local jumping = false
local last_jump_at = 0

local function do_loop_jump()
  local now = mp.get_time()
  if jumping or (now - last_jump_at) < 0.45 then return end
  if mp.get_property_bool("pause", false) then return end
  jumping = true
  last_jump_at = now
  local count = mp.get_property_number("playlist-count", 1) or 1
  local pos = mp.get_property_number("playlist-pos", 0) or 0
  if count <= 1 then
    mp.commandv("seek", 0, "absolute", "keyframes")
    mp.set_property_bool("pause", false)
  elseif pos + 1 >= count then
    mp.commandv("playlist-play-index", 0)
    mp.set_property_bool("pause", false)
  else
    mp.commandv("playlist-next", "force")
    mp.set_property_bool("pause", false)
  end
  mp.add_timeout(0.25, function() jumping = false end)
end

mp.observe_property("eof-reached", "bool", function(_, v)
  if v == true then do_loop_jump() end
end)

mp.observe_property("time-remaining", "number", function(_, rem)
  if rem == nil or jumping then return end
  local dur = mp.get_property_number("duration", 0) or 0
  if dur > 1.0 and rem <= 0.16 then
    do_loop_jump()
  end
end)

mp.register_event("file-loaded", function()
  jumping = false
end)
LUAEOF
}

start_mpv_bg() {
  local muted="$1"
  local pre_rotated="$2"
  shift 2
  local vo_flag="--vo=gpu"
  local rot_flag=""
  [[ "${DISPLAY_SERVER}" == "drm" ]] && vo_flag="--vo=drm"
  if [[ "${pre_rotated}" != "1" && "${HW_ROTATED}" != "true" && "${CURRENT_ROT}" != "0" ]]; then
    rot_flag="--video-rotate=${CURRENT_ROT}"
  fi
  local mpv_mute="--mute=yes"
  [[ "${muted}" == "false" ]] && mpv_mute="--mute=no"
  local script_flag=""
  write_seamless_lua 2>/dev/null || true
  if [[ -f "${SEAMLESS_LUA}" ]]; then
    script_flag="--script=${SEAMLESS_LUA}"
  fi
  local fallback_loop=""
  if [[ -z "${script_flag}" ]]; then
    fallback_loop="--loop-playlist=inf"
    [[ "$#" -eq 1 ]] && fallback_loop="--loop-file=inf"
  fi
  # Evitar pantallazo verde de 1-2 frames (planos U/V en cero) de v4l2m2m-copy en Pi 2/3/Zero 2 W incluso con hw-profile.json previo
  local eff_hwdec="${MPV_HWDEC}"
  if [[ "${eff_hwdec}" == "v4l2m2m-copy" && "${HW_FAMILY}" =~ ^(pi2|pi3|zero2w)$ ]]; then
    eff_hwdec="no"
  fi
  echo "[*] Reproduciendo en mpv nativo ($# archivo/s, rot=${CURRENT_ROT}, hw_rot=${HW_ROTATED}, prerot=${pre_rotated}, hwdec=${eff_hwdec}, buf=${MPV_DEMUX_BUF}, seamless=lua)"
  "${MPV_BIN}" ${vo_flag} ${rot_flag} ${script_flag} --fs --no-osc --no-osd-bar --osd-level=0 --msg-level=all=error \
    --cursor-autohide=always --hwdec="${eff_hwdec}" ${mpv_mute} \
    --background-color=#0f172a --force-window=immediate \
    --panscan=0 --keepaspect=yes --framedrop=vo --hr-seek=no \
    --cache=yes --demuxer-max-bytes="${MPV_DEMUX_BUF}" --demuxer-max-back-bytes="${MPV_DEMUX_BUF}" \
    --demuxer-readahead-secs=15 --demuxer-seekable-cache=yes \
    --prefetch-playlist=yes --gapless-audio=yes --audio-stream-silence=yes \
    --keep-open=always --keep-open-pause=no ${fallback_loop} --image-display-duration=12 "$@" &
  CHROME_PID=$!
}

STATE_ETAG=""
STATE_TMP="${RUNTIME_TMP}/rpi-kiosk-state-${USER_UID}.json"
STATE_HDR="${RUNTIME_TMP}/rpi-kiosk-state-${USER_UID}.hdr"
STATE_IDLE_COUNT=0
MODE="schedule"
PAIRING_REQ="false"
PAUSED="false"
MUTED="true"
MANUAL_URL=""
EMBED_MODE="iframe"
RELOAD_SEQ="0"
ONLINE="false"
ALL_LOCAL_VIDEOS="false"
ALL_LOCAL_IMAGES="false"
IMG_DELAY="12"
P_IP="192.168.42.1"
P_URL="http://192.168.42.1:${HTTP_PORT}"
P_HOST="pikiosk"
P_AP=""
API_ROT=""
API_SCALE=""
API_ROT_MODE="auto"
CACHED_WEB_URL=""
RESOLVED_URL=""
NATIVE_URL=""
DOOHMAIN_MPV="false"
NATIVE_ROT_SIG=""
STATE_MEDIA_LINES=""
STATE_VIDEO_LINES=""

while true; do
  ETAG_ARGS=()
  [[ -n "${STATE_ETAG}" ]] && ETAG_ARGS=(-H "If-None-Match: ${STATE_ETAG}")
  HTTP_CODE="$(curl -sS --max-time 2 -D "${STATE_HDR}" -o "${STATE_TMP}" -w '%{http_code}' "${ETAG_ARGS[@]}" "http://127.0.0.1:${HTTP_PORT}/api/player/state" 2>/dev/null || echo '000')"

  if [[ "${HTTP_CODE}" == "304" ]]; then
    STATE_IDLE_COUNT=$((STATE_IDLE_COUNT + 1))
  elif [[ "${HTTP_CODE}" == "200" && -s "${STATE_TMP}" ]]; then
    STATE_IDLE_COUNT=0
    NEW_ETAG="$(awk 'tolower($1)=="etag:"{sub(/^[^:]+:[[:space:]]*/,""); sub(/\r$/,""); print; exit}' "${STATE_HDR}" 2>/dev/null || true)"
    [[ -n "${NEW_ETAG}" ]] && STATE_ETAG="${NEW_ETAG}"
    PARSED_VARS="$(jq -r '
      "MODE=" + ((.mode // "schedule") | tostring | @sh),
      "PAIRING_REQ=" + ((if .pairing_required == true then "true" else "false" end) | @sh),
      "PAUSED=" + ((if .paused == true then "true" else "false" end) | @sh),
      "MUTED=" + ((if .muted == false then "false" else "true" end) | @sh),
      "MANUAL_URL=" + ((.manual_url // "") | tostring | @sh),
      "CACHED_WEB_URL=" + ((.cached_web_url // "") | tostring | @sh),
      "RESOLVED_URL=" + ((.resolved_url // "") | tostring | @sh),
      "NATIVE_URL=" + ((.native_url // "") | tostring | @sh),
      "DOOHMAIN_MPV=" + ((if .doohmain_mpv == true then "true" else "false" end) | @sh),
      "EMBED_MODE=" + ((.manual_embed_mode // "iframe") | tostring | @sh),
      "RELOAD_SEQ=" + ((.reload_seq // 0) | tostring | @sh),
      "ONLINE=" + ((if .online == true then "true" else "false" end) | @sh),
      "ALL_LOCAL_VIDEOS=" + ((if .all_local_videos == true then "true" else "false" end) | @sh),
      "ALL_LOCAL_IMAGES=" + ((if .all_local_images == true then "true" else "false" end) | @sh),
      "IMG_DELAY=" + ((.image_duration_sec // 12) | tostring | @sh),
      "P_IP=" + ((.pairing_ip // "192.168.42.1") | tostring | @sh),
      "P_URL=" + ((.pairing_url // "http://192.168.42.1:8080") | tostring | @sh),
      "P_HOST=" + ((.pairing_hostname // "pikiosk") | tostring | @sh),
      "P_AP=" + ((.ap_ssid // "") | tostring | @sh),
      "API_ROT=" + ((if .rotation == null then "" else (.rotation | tostring) end) | @sh),
      "API_SCALE=" + ((if .scale == null then "" else (.scale | tostring) end) | @sh),
      "API_ROT_MODE=" + ((.rotation_mode // "auto") | tostring | @sh),
      "STATE_MEDIA_LINES=" + (((.media_paths // []) | join("\n")) | @sh),
      "STATE_VIDEO_LINES=" + (((.playlist_paths // []) | join("\n")) | @sh)
    ' "${STATE_TMP}" 2>/dev/null || true)"
    if [[ -n "${PARSED_VARS}" ]]; then
      eval "${PARSED_VARS}"
    fi
  else
    STATE_ETAG=""
    STATE_IDLE_COUNT=0
  fi

  if [[ -n "${API_ROT}" ]]; then
    CURRENT_ROT="${API_ROT}"
    CURRENT_SCALE="${API_SCALE:-1.0}"
    CURRENT_ROT_MODE="${API_ROT_MODE:-auto}"
    ROT_SIG="${CURRENT_ROT}|${CURRENT_SCALE}|${CURRENT_ROT_MODE}"
    if [[ "${ROT_SIG}" != "${LAST_ROT_SIG}" ]]; then
      LAST_ROT_SIG="${ROT_SIG}"
      apply_output_rotation "${CURRENT_ROT}" "${CURRENT_SCALE}" "${CURRENT_ROT_MODE}"
    fi
  fi

  POLL_SLEEP=2
  [[ "${STATE_IDLE_COUNT}" -ge 3 ]] && POLL_SLEEP=3

  # Modo sin NEON (Raspberry Pi 1 / Zero W ARMv6) o DRM sin escritorio (Pi OS Lite): nunca abrir Chromium
  if [[ "${HAS_NEON}" == "false" || "${DISPLAY_SERVER}" == "drm" ]]; then
    if [[ "${MODE}" == "url" && -n "${MANUAL_URL}" && "${PAIRING_REQ}" != "true" ]]; then
      if [[ -n "${NETSURF_BIN}" ]]; then
        DESIRED_KEY="netsurf|${MANUAL_URL}|${RELOAD_SEQ}"
        if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
          stop_child
          ACTIVE_KEY="${DESIRED_KEY}"
          "${NETSURF_BIN}" -f "${MANUAL_URL}" &
          CHROME_PID=$!
        fi
      else
        DESIRED_KEY="no_neon_url|${MANUAL_URL}"
        if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
          stop_child
          ACTIVE_KEY="${DESIRED_KEY}"
          render_info_card "Web no disponible en Pi 1 (sin NEON)" "Este modelo ARMv6 no soporta Chromium moderno. Sube imágenes o videos desde el portal." "${MANUAL_URL}"
          start_image_bg 60 "${INFO_PNG}"
        fi
      fi
      sleep 2
      continue
    fi

    if [[ "${MODE}" == "schedule" && "${PAIRING_REQ}" != "true" && "${PAUSED}" != "true" ]]; then
      mapfile -t MEDIA_LIST < <(printf '%s\n' "${STATE_MEDIA_LINES}" | while IFS= read -r p; do [[ -n "$p" && -f "$p" ]] && echo "$p"; done)
      if [[ "${#MEDIA_LIST[@]}" -gt 0 ]]; then
        LIST_SIG="$(printf '%s|' "${MEDIA_LIST[@]}")"
        if [[ "${ALL_LOCAL_IMAGES}" == "true" && -n "${FEH_BIN}" && ( "${CURRENT_ROT}" == "0" || "${HW_ROTATED}" == "true" ) ]]; then
          DESIRED_KEY="feh|${IMG_DELAY}|${RELOAD_SEQ}|${LIST_SIG}"
          if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
            stop_child
            ACTIVE_KEY="${DESIRED_KEY}"
            start_image_bg "${IMG_DELAY}" "${MEDIA_LIST[@]}"
          fi
        else
          DESIRED_KEY="mpv_arm6|${MUTED}|${CURRENT_ROT}|${HW_ROTATED}|${RELOAD_SEQ}|${LIST_SIG}"
          if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
            stop_child
            ACTIVE_KEY="${DESIRED_KEY}"
            start_mpv_bg "${MUTED}" "0" "${MEDIA_LIST[@]}"
          fi
        fi
        sleep "${POLL_SLEEP}"
        continue
      fi
    fi

    P_SIG="${P_IP}|${P_URL}|${P_HOST}|${P_AP}|${ONLINE}"
    if [[ "${P_SIG}" != "${LAST_PAIRING_SIG}" || ! -f "${PAIRING_PNG}" ]]; then
      LAST_PAIRING_SIG="${P_SIG}"
      render_pairing_card "${P_IP}" "${P_URL}" "${P_HOST}" "${P_AP}" "${ONLINE}"
    fi
    DESIRED_KEY="qr_png|${CURRENT_ROT}|${HW_ROTATED}|${P_SIG}"
    if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
      stop_child
      ACTIVE_KEY="${DESIRED_KEY}"
      start_image_bg 60 "${PAIRING_PNG}"
    fi
    sleep "${POLL_SLEEP}"
    continue
  fi

  # Usar mpv nativo automáticamente para loops de solo videos locales o escenas Doohmain cacheadas (mejor RAM, 0 frames negros, sin cursor)
  if [[ -n "${MPV_BIN}" && "${PAIRING_REQ}" != "true" && "${PAUSED}" != "true" ]] && \
     [[ ( "${MODE}" == "schedule" && ( "${ALL_LOCAL_VIDEOS}" == "true" || "${PLAYBACK_MODE}" == "native_mpv" ) ) || ( "${DOOHMAIN_MPV}" == "true" && "${ALL_LOCAL_VIDEOS}" == "true" ) ]]; then
    mapfile -t VIDEO_LIST < <(printf '%s\n' "${STATE_VIDEO_LINES}" | while IFS= read -r p; do [[ -n "$p" && -f "$p" ]] && echo "$p"; done)
    if [[ "${#VIDEO_LIST[@]}" -gt 0 ]]; then
      if [[ "${ACTIVE_IS_NATIVE}" == "1" ]]; then
        NATIVE_ROT_SIG=""
        apply_output_rotation "${CURRENT_ROT}" "${CURRENT_SCALE}" "${CURRENT_ROT_MODE}"
      fi
      # Si estamos en fallback software y ya existen copias pre-rotadas en caché, usarlas para 0% CPU de rotación
      PLAY_LIST=("${VIDEO_LIST[@]}")
      PRE_ROTATED="0"
      if [[ "${HW_ROTATED}" != "true" && "${CURRENT_ROT}" != "0" && -d "${ROT_CACHE_DIR}" ]]; then
        BAKED_LIST=()
        ALL_BAKED="true"
        for vp in "${VIDEO_LIST[@]}"; do
          bp="${ROT_CACHE_DIR}/r${CURRENT_ROT}_$(basename "${vp}")"
          if [[ -s "${bp}" && "${bp}" -nt "${vp}" ]]; then
            BAKED_LIST+=("${bp}")
          else
            ALL_BAKED="false"
            break
          fi
        done
        if [[ "${ALL_BAKED}" == "true" && "${#BAKED_LIST[@]}" -eq "${#VIDEO_LIST[@]}" ]]; then
          PLAY_LIST=("${BAKED_LIST[@]}")
          PRE_ROTATED="1"
        fi
      fi
      LIST_SIG="$(printf '%s|' "${PLAY_LIST[@]}")"
      DESIRED_KEY="mpv|${MUTED}|${CURRENT_ROT}|${HW_ROTATED}|${PRE_ROTATED}|${RELOAD_SEQ}|${LIST_SIG}"
      if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
        stop_child
        ACTIVE_KEY="${DESIRED_KEY}"
        ACTIVE_IS_NATIVE="0"
        start_mpv_bg "${MUTED}" "${PRE_ROTATED}" "${PLAY_LIST[@]}"
      fi
      LAST_ONLINE="${ONLINE}"
      sleep "${POLL_SLEEP}"
      continue
    fi
  fi

  TARGET_URL="${LOCAL_SCREEN}"
  IS_NATIVE="0"
  if [[ "${PAIRING_REQ}" != "true" && -n "${NATIVE_URL}" && "${ONLINE}" == "true" ]]; then
    TARGET_URL="${NATIVE_URL}"
    IS_NATIVE="1"
  elif [[ "${PAIRING_REQ}" != "true" && "${MODE}" == "url" && -n "${MANUAL_URL}" && "${MANUAL_URL}" != /widgets/* && "${EMBED_MODE}" == "chromium_native" ]]; then
    if [[ "${ONLINE}" == "false" && -n "${CACHED_WEB_URL}" ]]; then
      echo "[*] Sin Internet; usando snapshot offline en caché (${CACHED_WEB_URL})."
      TARGET_URL="${LOCAL_SCREEN}"
      IS_NATIVE="0"
    else
      TARGET_URL="${RESOLVED_URL:-${MANUAL_URL}}"
      IS_NATIVE="1"
    fi
  fi

  # En modo nativo Chromium no aplica rotación CSS: rotar salida por hardware (wlr-randr/xrandr)
  if [[ "${IS_NATIVE}" == "1" ]]; then
    if [[ "${CURRENT_ROT}" != "0" && "${HW_ROTATED}" != "true" ]]; then
      TRY_SIG="${CURRENT_ROT}|${CURRENT_SCALE}"
      if [[ "${TRY_SIG}" != "${NATIVE_ROT_SIG}" ]]; then
        NATIVE_ROT_SIG="${TRY_SIG}"
        echo "[*] Modo nativo con rotación ${CURRENT_ROT}°: aplicando rotación por hardware."
        apply_output_rotation "${CURRENT_ROT}" "${CURRENT_SCALE}" "hardware"
      fi
    fi
    NET_RECOVER=""
    if [[ "${LAST_ONLINE}" == "false" && "${ONLINE}" == "true" ]]; then
      NET_RECOVER="|netup-$(date +%s)"
      echo "[*] Internet recuperado; recargando página web nativa."
    fi
    DESIRED_KEY="native|${TARGET_URL}|${RELOAD_SEQ}${NET_RECOVER}"
  else
    if [[ "${ACTIVE_IS_NATIVE}" == "1" ]]; then
      NATIVE_ROT_SIG=""
      apply_output_rotation "${CURRENT_ROT}" "${CURRENT_SCALE}" "${CURRENT_ROT_MODE}"
    fi
    DESIRED_KEY="local|${TARGET_URL}"
  fi

  if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
    stop_child
    ACTIVE_KEY="${DESIRED_KEY}"
    ACTIVE_IS_NATIVE="${IS_NATIVE}"
    start_chromium_bg "${TARGET_URL}"
  fi

  LAST_ONLINE="${ONLINE}"
  sleep "${POLL_SLEEP}"
done
