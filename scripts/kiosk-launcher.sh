#!/usr/bin/env bash
# Orquestador de pantalla completa real para rpi-kiosk-offline.
# Soporta X11, Wayland/labwc, DRM/KMS, rotación, HDMI-CEC y apertura nativa para URLs con X-Frame-Options.
set -euo pipefail

CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
HW_PROFILE="${KIOSK_HW_PROFILE:-/etc/rpi-kiosk/hw-profile.json}"
HTTP_PORT="$(jq -r '.http_port // 8080' "${CONFIG}")"
DISPLAY_OVERRIDE="$(jq -r '.hardware.display_server_override // "auto"' "${CONFIG}")"
PLAYBACK_MODE="$(jq -r '.hardware.playback_mode // "hybrid_auto"' "${CONFIG}")"
AUDIO_AUTOPLAY="$(jq -r '.hardware.audio_autoplay // false' "${CONFIG}")"

DISPLAY_SERVER="$(jq -r '.display_server // "x11"' "${HW_PROFILE}")"
[[ "${DISPLAY_OVERRIDE}" != "auto" ]] && DISPLAY_SERVER="${DISPLAY_OVERRIDE}"
MPV_HWDEC="$(jq -r '.mpv_hwdec // "auto-safe"' "${HW_PROFILE}")"
CHROMIUM_EXTRA="$(jq -r '.chromium_extra // ""' "${HW_PROFILE}")"
FAMILY="$(jq -r '.family // "pi4"' "${HW_PROFILE}")"

CHROME_BIN="$(command -v chromium || command -v chromium-browser || true)"
TMP_PROFILE="/dev/shm/rpi-kiosk-chromium"
mkdir -p "${TMP_PROFILE}"

disable_desktop_chrome() {
  if [[ "${DISPLAY_SERVER}" == "x11" ]]; then
    export DISPLAY="${DISPLAY:-:0}"
    xset s off -dpms s noblank 2>/dev/null || true
    unclutter -idle 0.1 -root >/dev/null 2>&1 &
    pkill -x dunst notify-osd lxpanel wf-panel-pi 2>/dev/null || true
  elif [[ "${DISPLAY_SERVER}" == "wayland" ]]; then
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    pkill -x swayidle mako wf-panel-pi 2>/dev/null || true
    wlr-randr --output HDMI-A-1 --on 2>/dev/null || true
  fi
}

wait_for_api() {
  for _ in $(seq 1 40); do
    curl -fsS "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  return 1
}

launch_chromium_kiosk() {
  local url="$1"
  local mute_flag="--mute-audio"
  [[ "${AUDIO_AUTOPLAY}" == "true" ]] && mute_flag=""

  local prefs="${TMP_PROFILE}/Default/Preferences"
  mkdir -p "$(dirname "${prefs}")"
  [[ -f "${prefs}" ]] && sed -i 's/"exited_cleanly":false/"exited_cleanly":true/g; s/"exit_type":"Crashed"/"exit_type":"Normal"/g' "${prefs}" || true

  # shellcheck disable=SC2086
  exec "${CHROME_BIN}" --kiosk "${url}" \
    --user-data-dir="${TMP_PROFILE}" \
    --disk-cache-dir="/dev/shm/rpi-kiosk-webcache" \
    --disk-cache-size=67108864 \
    --noerrdialogs --disable-infobars --disable-session-crashed-bubble \
    --disable-features=TranslateUI,OptimizationHints,MediaRouter \
    --disable-notifications --overscroll-history-navigation=0 \
    --no-first-run --check-for-update-interval=31536000 \
    --password-store=basic --autoplay-policy=no-user-gesture-required ${mute_flag} \
    ${CHROMIUM_EXTRA}
}

disable_desktop_chrome
wait_for_api || echo "[!] API tardó en responder; cargando escena de respaldo."

# Si el ítem activo es una web que bloquea iframes (X-Frame-Options/CSP), abrirla nativa en Chromium
CUR_JSON="$(curl -fsS "http://127.0.0.1:${HTTP_PORT}/api/player/current" || echo '{}')"
EMBED_MODE="$(echo "${CUR_JSON}" | jq -r '.item.embed_mode // "iframe"')"
DIRECT_URL="$(echo "${CUR_JSON}" | jq -r '.item.play_url // ""')"

if [[ "${PLAYBACK_MODE}" == "native_mpv" ]]; then
  MEDIA_PATH="$(echo "${CUR_JSON}" | jq -r '.local_path // ""')"
  if [[ -n "${MEDIA_PATH}" ]]; then
    exec mpv --fs --no-osc --no-osd-bar --osd-level=0 --really-quiet \
      --cursor-autohide=always --hwdec="${MPV_HWDEC}" --loop-playlist=inf "${MEDIA_PATH}"
  fi
fi

if [[ "${EMBED_MODE}" == "chromium_native" && -n "${DIRECT_URL}" ]]; then
  launch_chromium_kiosk "${DIRECT_URL}"
else
  launch_chromium_kiosk "http://127.0.0.1:${HTTP_PORT}/kiosk-screen.html"
fi
