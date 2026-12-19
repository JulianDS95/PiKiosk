#!/usr/bin/env bash
# Orquestador de pantalla completa real para PiKiosk.
# Soporta X11, Wayland/labwc, auto-arranque seguro al encender y cambio en vivo a URLs web nativas.
set -euo pipefail

# Evitar instancias duplicadas si arrancan systemd y autostart de escritorio a la vez
LOCK_FILE="/tmp/rpi-kiosk-launcher.lock"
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
MPV_HWDEC="$(jq -r '.mpv_hwdec // "auto-safe"' "${HW_PROFILE}" 2>/dev/null || echo "auto-safe")"
CHROMIUM_EXTRA="$(jq -r '.chromium_extra // ""' "${HW_PROFILE}" 2>/dev/null || echo "")"

CHROME_BIN="$(command -v chromium || command -v chromium-browser || true)"
if [[ -z "${CHROME_BIN}" ]]; then
  echo "[!] No se encontró chromium ni chromium-browser instalado." >&2
  exit 1
fi

USER_UID="$(id -u)"
USER_HOME="${HOME:-/home/$(id -un)}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${USER_UID}}"

TMP_PROFILE="/dev/shm/rpi-kiosk-chromium-${USER_UID}"
mkdir -p "${TMP_PROFILE}"

detect_and_wait_display() {
  local waited=0
  while [[ "${waited}" -lt 45 ]]; do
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

    # 2. Detectar socket X11 activo (:0 o DISPLAY heredado)
    if [[ -S /tmp/.X11-unix/X0 ]]; then
      export DISPLAY="${DISPLAY:-:0}"
      [[ -f "${USER_HOME}/.Xauthority" ]] && export XAUTHORITY="${USER_HOME}/.Xauthority"
      DISPLAY_SERVER="x11"
      echo "[*] X11 detectado: DISPLAY=${DISPLAY}"
      return 0
    fi

    sleep 1
    waited=$((waited + 1))
  done
  echo "[!] No se detectó sesión gráfica tras 45s; intentando fallback." >&2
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

  echo "[*] Abriendo en Chromium kiosco: ${url}"
  # shellcheck disable=SC2086
  XCURSOR_THEME="pikiosk-hidden" XCURSOR_PATH="/usr/share/icons:${USER_HOME}/.icons" XCURSOR_SIZE=1 \
  "${CHROME_BIN}" --kiosk "${url}" \
    --user-data-dir="${TMP_PROFILE}" \
    --disk-cache-dir="/dev/shm/rpi-kiosk-webcache-${USER_UID}" \
    --disk-cache-size=67108864 \
    --lang=es --accept-lang=es-AR,es \
    --noerrdialogs --disable-infobars --disable-session-crashed-bubble --disable-restore-session-state \
    --disable-features=Translate,TranslateUI,OptimizationHints,MediaRouter,InfiniteSessionRestore,AutofillServerCommunication,PrivacySandboxSettings4,PushMessaging \
    --disable-translate --disable-notifications --deny-permission-prompts --disable-save-password-bubble \
    --disable-popup-blocking --disable-sync --disable-default-apps --disable-component-update --disable-extensions \
    --suppress-message-center-popups --simulate-outdated-no-au="Tue, 31 Dec 2099 23:59:59 GMT" \
    --overscroll-history-navigation=0 --disable-pinch \
    --no-first-run --no-default-browser-check --check-for-update-interval=31536000 \
    --password-store=basic --autoplay-policy=no-user-gesture-required ${mute_flag} \
    ${wayland_flags} ${CHROMIUM_EXTRA} &
  CHROME_PID=$!
}

detect_and_wait_display || exit 1
disable_desktop_chrome
wait_for_api || echo "[!] API tardó en responder; cargando escena local de respaldo."

LOCAL_SCREEN="http://127.0.0.1:${HTTP_PORT}/kiosk-screen.html"
ACTIVE_KEY=""
ACTIVE_IS_NATIVE="0"
LAST_ONLINE="unknown"
MPV_BIN="$(command -v mpv || true)"

start_mpv_bg() {
  local muted="$1"
  shift
  local mpv_mute="--mute=yes"
  [[ "${muted}" == "false" ]] && mpv_mute="--mute=no"
  local loop_flag="--loop-playlist=inf"
  [[ "$#" -eq 1 ]] && loop_flag="--loop-file=inf"
  echo "[*] Reproduciendo en mpv nativo ($# video/s, 0 frames negros, bajo consumo RAM)"
  "${MPV_BIN}" --fs --no-osc --no-osd-bar --osd-level=0 --really-quiet \
    --cursor-autohide=always --hwdec="${MPV_HWDEC}" ${mpv_mute} \
    ${loop_flag} --gapless-audio=yes \
    --keep-open=no --image-display-duration=inf "$@" &
  CHROME_PID=$!
}

while true; do
  STATE_JSON="$(curl -fsS --max-time 2 "http://127.0.0.1:${HTTP_PORT}/api/player/state" 2>/dev/null || echo '{}')"
  MODE="$(echo "${STATE_JSON}" | jq -r '.mode // "schedule"')"
  PAIRING_REQ="$(echo "${STATE_JSON}" | jq -r '.pairing_required // false')"
  PAUSED="$(echo "${STATE_JSON}" | jq -r '.paused // false')"
  MUTED="$(echo "${STATE_JSON}" | jq -r '.muted // true')"
  MANUAL_URL="$(echo "${STATE_JSON}" | jq -r '.manual_url // ""')"
  EMBED_MODE="$(echo "${STATE_JSON}" | jq -r '.manual_embed_mode // "iframe"')"
  RELOAD_SEQ="$(echo "${STATE_JSON}" | jq -r '.reload_seq // 0')"
  ONLINE="$(echo "${STATE_JSON}" | jq -r '.online // false')"
  ALL_LOCAL_VIDEOS="$(echo "${STATE_JSON}" | jq -r '.all_local_videos // false')"

  # Usar mpv nativo automáticamente para loops de solo videos locales (mejor RAM, 0 frames negros, sin cursor)
  if [[ -n "${MPV_BIN}" && "${MODE}" == "schedule" && "${PAIRING_REQ}" != "true" && "${PAUSED}" != "true" ]] && \
     [[ "${ALL_LOCAL_VIDEOS}" == "true" || "${PLAYBACK_MODE}" == "native_mpv" ]]; then
    mapfile -t VIDEO_LIST < <(echo "${STATE_JSON}" | jq -r '.playlist_paths[]?' | while IFS= read -r p; do [[ -f "$p" ]] && echo "$p"; done)
    if [[ "${#VIDEO_LIST[@]}" -gt 0 ]]; then
      LIST_SIG="$(printf '%s|' "${VIDEO_LIST[@]}")"
      DESIRED_KEY="mpv|${MUTED}|${RELOAD_SEQ}|${LIST_SIG}"
      if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
        stop_child
        ACTIVE_KEY="${DESIRED_KEY}"
        ACTIVE_IS_NATIVE="0"
        start_mpv_bg "${MUTED}" "${VIDEO_LIST[@]}"
      fi
      LAST_ONLINE="${ONLINE}"
      sleep 2
      continue
    fi
  fi

  TARGET_URL="${LOCAL_SCREEN}"
  IS_NATIVE="0"
  if [[ "${PAIRING_REQ}" != "true" && "${MODE}" == "url" && -n "${MANUAL_URL}" && "${MANUAL_URL}" != /widgets/* && "${EMBED_MODE}" == "chromium_native" ]]; then
    TARGET_URL="${MANUAL_URL}"
    IS_NATIVE="1"
  fi

  # En modo nativo reiniciamos si cambia URL, reload_seq o si vuelve Internet (offline -> online)
  if [[ "${IS_NATIVE}" == "1" ]]; then
    NET_RECOVER=""
    if [[ "${LAST_ONLINE}" == "false" && "${ONLINE}" == "true" ]]; then
      NET_RECOVER="|netup-$(date +%s)"
      echo "[*] Internet recuperado; recargando página web nativa."
    fi
    DESIRED_KEY="native|${TARGET_URL}|${RELOAD_SEQ}${NET_RECOVER}"
  else
    DESIRED_KEY="local|${TARGET_URL}"
  fi

  if [[ "${DESIRED_KEY}" != "${ACTIVE_KEY}" ]] || [[ -z "${CHROME_PID}" ]] || ! kill -0 "${CHROME_PID}" 2>/dev/null; then
    stop_child
    ACTIVE_KEY="${DESIRED_KEY}"
    ACTIVE_IS_NATIVE="${IS_NATIVE}"
    start_chromium_bg "${TARGET_URL}"
  fi

  LAST_ONLINE="${ONLINE}"
  sleep 2
done
