#!/usr/bin/env bash
# Actualización OTA segura desde Git con rollback automático si el healthcheck falla.
set -euo pipefail

REPO_DIR="/opt/rpi-kiosk"
CONFIG="/etc/rpi-kiosk/kiosk.json"
HTTP_PORT="$(jq -r '.http_port // 8080' "${CONFIG}")"

if [[ ! -d "${REPO_DIR}/.git" ]]; then
  echo '{"ok":false,"error":"El directorio /opt/rpi-kiosk no es un repositorio Git."}'
  exit 0
fi

PREV_COMMIT="$(git -C "${REPO_DIR}" rev-parse HEAD)"
git -C "${REPO_DIR}" fetch --quiet origin main
TARGET_COMMIT="$(git -C "${REPO_DIR}" rev-parse origin/main)"

if [[ "${PREV_COMMIT}" == "${TARGET_COMMIT}" ]]; then
  echo '{"ok":true,"updated":false,"commit":"'"${PREV_COMMIT:0:7}"'","message":"Ya estás en la última versión."}'
  exit 0
fi

git -C "${REPO_DIR}" merge --ff-only origin/main >/dev/null
systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
sleep 4

if curl -fsS "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1; then
  echo '{"ok":true,"updated":true,"commit":"'"${TARGET_COMMIT:0:7}"'"}'
else
  git -C "${REPO_DIR}" reset --hard "${PREV_COMMIT}" >/dev/null
  systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
  echo '{"ok":false,"rollback":true,"restored":"'"${PREV_COMMIT:0:7}"'"}'
fi
