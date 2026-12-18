#!/usr/bin/env bash
# Orquestador de pantalla completa real para rpi-kiosk-offline.
# Soporta X11, Wayland/labwc y DRM/KMS directo (sin parpadeo negro, cursor ni DPMS).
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

# Desactivar DPMS, protector de pantalla, notificaciones y ocultar cursor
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

# Esperar a que el backend local responda antes de abrir pantalla
wait_for_api() {
  for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

# Reproductor nativo mpv con aceleración hardware y precarga sin parpadeo
play_with_mpv() {
  local target="$1"
  local audio_flag="--mute=yes"
  [[ "${AUDIO_AUTOPLAY}" == "true" ]] && audio_flag="--mute=no"

  local vo_args=(--vo=gpu --gpu-context=drm)
  [[ "${DISPLAY_SERVER}" == "wayland" ]] && vo_args=(--vo=gpu --gpu-context=wayland)
  [[ "${DISPLAY_SERVER}" == "x11" ]] && vo_args=(--vo=gpu --gpu-context=x11)

  # Perfil conservador para Pi 2 / Pi 3 / Zero 2 W
  local extra_mpv=()
  if [[ "${FAMILY}" == "pi2" || "${FAMILY}" == "pi3" || "${FAMILY}" == "zero2w" ]]; then
    extra_mpv=(--demuxer-max-bytes=16M --demuxer-max-back-bytes=4M --profile=fast)
  else
    extra_mpv=(--demuxer-max-bytes=64M --demuxer-max-back-bytes=16M)
  fi

  mpv --fs --no-osc --no-osd-bar --osd-level=0 --really-quiet \
    --cursor-autohide=always --keep-open=no --image-display-duration=inf \
    --hwdec="${MPV_HWDEC}" "${vo_args[@]}" "${audio_flag}" "${extra_mpv[@]}" \
    --loop-playlist=inf "${target}"
}

# Chromium kiosco real (sin infobars, diálogos de restauración, notificaciones ni traducción)
launch_chromium_kiosk() {
  local url="$1"
  local autoplay_policy="--autoplay-policy=no-user-gesture-required"
  local mute_flag="--mute-audio"
  [[ "${AUDIO_AUTOPLAY}" == "true" ]] && mute_flag=""

  # Limpiar bandera "Crashed" para que jamás salga diálogo de "Restaurar páginas"
  local prefs="${TMP_PROFILE}/Default/Preferences"
  mkdir -p "$(dirname "${prefs}")"
  if [[ -f "${prefs}" ]]; then
    sed -i 's/"exited_cleanly":false/"exited_cleanly":true/g; s/"exit_type":"Crashed"/"exit_type":"Normal"/g' "${prefs}" || true
  fi

  # shellcheck disable=SC2086
  exec "${CHROME_BIN}" \
    --kiosk "${url}" \
    --user-data-dir="${TMP_PROFILE}" \
    --disk-cache-dir="/dev/shm/rpi-kiosk-webcache" \
    --disk-cache-size=67108864 \
    --noerrdialogs --disable-infobars --disable-session-crashed-bubble \
    --disable-features=TranslateUI,OptimizationHints,MediaRouter \
    --disable-notifications --overscroll-history-navigation=0 \
    --no-first-run --check-for-update-interval=31536000 \
    --password-store=basic "${autoplay_policy}" ${mute_flag} \
    ${CHROMIUM_EXTRA}
}

disable_desktop_chrome
wait_for_api || echo "[!] API tardó en responder; cargando escena de respaldo."

# En modo nativo mpv (recomendado en Pi 2/3/Zero 2 W), alternar dinámicamente vía API
if [[ "${PLAYBACK_MODE}" == "native_mpv" ]]; then
  while true; do
    NEXT_JSON="$(curl -fsS "http://127.0.0.1:${HTTP_PORT}/api/player/current" || echo '{}')"
    IS_PAIRING="$(echo "${NEXT_JSON}" | jq -r '.pairing_required // false')"
    MEDIA_PATH="$(echo "${NEXT_JSON}" | jq -r '.local_path // ""')"

    if [[ "${IS_PAIRING}" == "true" || -z "${MEDIA_PATH}" ]]; then
      if [[ -n "${CHROME_BIN}" ]]; then
        launch_chromium_kiosk "http://127.0.0.1:${HTTP_PORT}/kiosk-screen.html"
      else
        sleep 3
      fi
    else
      play_with_mpv "${MEDIA_PATH}" || sleep 2
    fi
  done
else
  # Modo híbrido / Chromium kiosco: kiosk-screen.html gestiona QR, preload y cross-fade sin parpadeo negro
  launch_chromium_kiosk "http://127.0.0.1:${HTTP_PORT}/kiosk-screen.html"
fi
