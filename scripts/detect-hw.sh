#!/usr/bin/env bash
# Detecta modelo de Raspberry Pi, RAM, arquitectura y servidor gráfico (X11 vs Wayland/labwc).
set -euo pipefail

MODEL_RAW="$(tr -d '\0' </proc/device-tree/model 2>/dev/null || echo 'Generic Linux')"
ARCH="$(uname -m)"
RAM_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
RAM_MB="$((RAM_KB / 1024))"

FAMILY="pi4"
case "${MODEL_RAW}" in
  *"Pi Zero 2"*) FAMILY="zero2w" ;;
  *"Pi Model B"*|*"Pi Model A"*|*"Pi 1"*|*"Pi Zero"*) FAMILY="pi1_armv6" ;;
  *"Pi 2"*) FAMILY="pi2" ;;
  *"Pi 3"*) FAMILY="pi3" ;;
  *"Pi 4"*) FAMILY="pi4" ;;
  *"Pi 5"*) FAMILY="pi5" ;;
esac

HAS_NEON=true
if [[ "${ARCH}" == "armv6l" ]] || [[ "${FAMILY}" == "pi1_armv6" ]]; then
  HAS_NEON=false
elif [[ "${ARCH}" != "aarch64" && "${ARCH}" != "x86_64" ]]; then
  grep -qwE 'neon|asimd' /proc/cpuinfo 2>/dev/null || HAS_NEON=false
fi

DISPLAY_SERVER="drm"
if [[ -n "${WAYLAND_DISPLAY:-}" ]] || pgrep -x labwc >/dev/null 2>&1 || pgrep -x wayfire >/dev/null 2>&1; then
  DISPLAY_SERVER="wayland"
elif [[ -n "${DISPLAY:-}" ]] || pgrep -x Xorg >/dev/null 2>&1; then
  DISPLAY_SERVER="x11"
fi

case "${FAMILY}" in
  pi1_armv6)
    VIDEO_BACKEND="mpv_no_neon"
    MPV_HWDEC="auto-safe"
    MAX_RES="1280x720"
    CACHE_REC_MB=1024
    CHROMIUM_EXTRA=""
    ;;
  pi2|zero2w)
    VIDEO_BACKEND="mpv_drm"
    MPV_HWDEC="v4l2m2m-copy"
    MAX_RES="1280x720"
    CACHE_REC_MB=1024
    CHROMIUM_EXTRA="--enable-low-end-device-mode --disable-gpu-compositing --js-flags=--max-old-space-size=256"
    ;;
  pi3)
    VIDEO_BACKEND="mpv_preferred"
    MPV_HWDEC="v4l2m2m-copy"
    MAX_RES="1920x1080"
    CACHE_REC_MB=1536
    CHROMIUM_EXTRA="--disable-gpu-rasterization --disable-gpu-memory-buffer-video-frames --disable-accelerated-video-decode --js-flags=--max-old-space-size=384"
    ;;
  pi4)
    VIDEO_BACKEND="hybrid"
    MPV_HWDEC="drm-copy"
    MAX_RES="1920x1080"
    CACHE_REC_MB=4096
    CHROMIUM_EXTRA="--enable-features=UseOzonePlatform --ozone-platform-hint=auto --enable-accelerated-video-decode"
    ;;
  pi5)
    VIDEO_BACKEND="hybrid"
    MPV_HWDEC="drm-copy"
    MAX_RES="3840x2160"
    CACHE_REC_MB=8192
    CHROMIUM_EXTRA="--enable-features=UseOzonePlatform --ozone-platform-hint=auto --ignore-gpu-blocklist"
    ;;
esac

if [[ "${HAS_NEON}" == "false" ]]; then
  VIDEO_BACKEND="mpv_no_neon"
  MPV_HWDEC="auto-safe"
  CHROMIUM_EXTRA=""
elif [[ "${RAM_MB}" -le 600 ]]; then
  VIDEO_BACKEND="mpv_drm"
  CHROMIUM_EXTRA="--enable-low-end-device-mode --disable-gpu-compositing --js-flags=--max-old-space-size=192"
fi

jq -n \
  --arg model "${MODEL_RAW}" \
  --arg family "${FAMILY}" \
  --arg arch "${ARCH}" \
  --argjson ram_mb "${RAM_MB}" \
  --argjson has_neon "${HAS_NEON}" \
  --arg display_server "${DISPLAY_SERVER}" \
  --arg video_backend "${VIDEO_BACKEND}" \
  --arg mpv_hwdec "${MPV_HWDEC}" \
  --arg max_res "${MAX_RES}" \
  --argjson cache_rec_mb "${CACHE_REC_MB}" \
  --arg chromium_extra "${CHROMIUM_EXTRA}" \
  '{model:$model,family:$family,arch:$arch,ram_mb:$ram_mb,has_neon:$has_neon,display_server:$display_server,video_backend:$video_backend,mpv_hwdec:$mpv_hwdec,max_res:$max_res,cache_rec_mb:$cache_rec_mb,chromium_extra:$chromium_extra}'
