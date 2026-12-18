#!/usr/bin/env bash
# Actualización OTA segura desde Git con rollback automático si el healthcheck falla.
set -euo pipefail

APP_DIR="/opt/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
CONFIG="${ETC_DIR}/kiosk.json"
HTTP_PORT="$(jq -r '.http_port // 8080' "${CONFIG}" 2>/dev/null || echo "8080")"
REPO_DIR=""

if [[ -f "${ETC_DIR}/source-repo.txt" ]]; then
  CANDIDATE="$(tr -d '[:space:]' < "${ETC_DIR}/source-repo.txt")"
  [[ -d "${CANDIDATE}/.git" ]] && REPO_DIR="${CANDIDATE}"
fi
if [[ -z "${REPO_DIR}" ]]; then
  for d in "${APP_DIR}" /home/*/PiKiosk; do
    if [[ -d "${d}/.git" ]]; then REPO_DIR="${d}"; break; fi
  done
fi

if [[ -z "${REPO_DIR}" ]]; then
  echo '{"ok":false,"error":"No se encontró el repositorio Git (reinstala con sudo ./install.sh desde ~/PiKiosk)."}'
  exit 0
fi

PREV_COMMIT="$(git -C "${REPO_DIR}" rev-parse HEAD)"
BRANCH="$(git -C "${REPO_DIR}" rev-parse --abbrev-ref HEAD || echo "main")"
git -C "${REPO_DIR}" fetch --quiet origin "${BRANCH}"
TARGET_COMMIT="$(git -C "${REPO_DIR}" rev-parse "origin/${BRANCH}")"

if [[ "${PREV_COMMIT}" == "${TARGET_COMMIT}" ]]; then
  echo '{"ok":true,"updated":false,"commit":"'"${PREV_COMMIT:0:7}"'","message":"Ya estás en la última versión."}'
  exit 0
fi

git -C "${REPO_DIR}" merge --ff-only "origin/${BRANCH}" >/dev/null
if [[ "${REPO_DIR}" != "${APP_DIR}" ]]; then
  cp -a "${REPO_DIR}/backend" "${REPO_DIR}/frontend" "${REPO_DIR}/scripts" "${APP_DIR}/"
  chmod +x "${APP_DIR}"/scripts/*.sh "${APP_DIR}"/scripts/*.py
  chown -R kiosk:kiosk "${APP_DIR}"
fi
rm -rf /dev/shm/rpi-kiosk-webcache* 2>/dev/null || true
systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
sleep 4

if curl -fsS "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1; then
  echo '{"ok":true,"updated":true,"commit":"'"${TARGET_COMMIT:0:7}"'"}'
else
  git -C "${REPO_DIR}" reset --hard "${PREV_COMMIT}" >/dev/null
  if [[ "${REPO_DIR}" != "${APP_DIR}" ]]; then
    cp -a "${REPO_DIR}/backend" "${REPO_DIR}/frontend" "${REPO_DIR}/scripts" "${APP_DIR}/"
    chmod +x "${APP_DIR}"/scripts/*.sh "${APP_DIR}"/scripts/*.py
    chown -R kiosk:kiosk "${APP_DIR}"
  fi
  systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
  echo '{"ok":false,"rollback":true,"restored":"'"${PREV_COMMIT:0:7}"'"}'
fi
