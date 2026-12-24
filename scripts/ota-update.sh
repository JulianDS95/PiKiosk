#!/usr/bin/env bash
# Actualización automática OTA desde GitHub con lock, sincronización completa, ota_status.json y rollback.
set -euo pipefail

LOCK_FILE="/tmp/rpi-kiosk-ota.lock"
exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  echo '{"ok":true,"busy":true,"message":"Ya hay una verificación OTA en curso."}'
  exit 0
fi

APP_DIR="/opt/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
CONFIG="${ETC_DIR}/kiosk.json"
STATUS_FILE="/var/lib/rpi-kiosk/state/ota_status.json"
HTTP_PORT="$(jq -r '.http_port // 8080' "${CONFIG}" 2>/dev/null || echo "8080")"
REPO_URL="$(jq -r '.maintenance.ota_repo_url // "https://github.com/JulianDS95/PiKiosk.git"' "${CONFIG}" 2>/dev/null || echo "https://github.com/JulianDS95/PiKiosk.git")"
REPO_DIR=""
NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

write_status() {
  local ok="$1" updated="$2" commit="$3" msg="$4" install_changed="${5:-false}"
  mkdir -p "$(dirname "${STATUS_FILE}")"
  jq -n --argjson ok "${ok}" --argjson updated "${updated}" --argjson install_changed "${install_changed}" \
    --arg commit "${commit}" --arg last_check "${NOW_UTC}" --arg message "${msg}" --arg repo "${REPO_DIR}" \
    '{ok:$ok,updated:$updated,install_changed:$install_changed,commit:$commit,last_check:$last_check,message:$message,repo_dir:$repo}' > "${STATUS_FILE}.tmp"
  mv "${STATUS_FILE}.tmp" "${STATUS_FILE}"
  chown kiosk:kiosk "${STATUS_FILE}" 2>/dev/null || true
}

if [[ -f "${ETC_DIR}/source-repo.txt" ]]; then
  CANDIDATE="$(tr -d '[:space:]' < "${ETC_DIR}/source-repo.txt")"
  [[ -d "${CANDIDATE}/.git" ]] && REPO_DIR="${CANDIDATE}"
fi
if [[ -z "${REPO_DIR}" ]]; then
  for d in /opt/rpi-kiosk-src /home/*/PiKiosk "${APP_DIR}"; do
    if [[ -d "${d}/.git" ]]; then REPO_DIR="${d}"; break; fi
  done
fi
if [[ -z "${REPO_DIR}" && -n "${REPO_URL}" ]]; then
  REPO_DIR="/opt/rpi-kiosk-src"
  if GIT_TERMINAL_PROMPT=0 timeout 45 git clone --depth 1 "${REPO_URL}" "${REPO_DIR}" >/dev/null 2>&1; then
    echo "${REPO_DIR}" > "${ETC_DIR}/source-repo.txt"
  else
    write_status false false "—" "Sin conexión para clonar ${REPO_URL}"
    echo '{"ok":false,"error":"No se pudo clonar el repositorio de GitHub."}'
    exit 0
  fi
fi

if [[ -z "${REPO_DIR}" ]]; then
  write_status false false "—" "Sin repositorio Git configurado"
  echo '{"ok":false,"error":"No se encontró repositorio Git."}'
  exit 0
fi

git config --global --add safe.directory "${REPO_DIR}" >/dev/null 2>&1 || true
PREV_COMMIT="$(git -C "${REPO_DIR}" rev-parse HEAD)"
BRANCH="$(git -C "${REPO_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")"
[[ "${BRANCH}" == "HEAD" ]] && BRANCH="main"

if ! GIT_TERMINAL_PROMPT=0 timeout 25 git -C "${REPO_DIR}" fetch --quiet origin "${BRANCH}" 2>/dev/null; then
  write_status true false "${PREV_COMMIT:0:7}" "Sin conexión a GitHub (versión local activa)"
  echo '{"ok":true,"updated":false,"offline":true,"commit":"'"${PREV_COMMIT:0:7}"'"}'
  exit 0
fi

TARGET_COMMIT="$(git -C "${REPO_DIR}" rev-parse "origin/${BRANCH}")"
if [[ "${PREV_COMMIT}" == "${TARGET_COMMIT}" ]]; then
  write_status true false "${PREV_COMMIT:0:7}" "Actualizado (sin commits nuevos)"
  echo '{"ok":true,"updated":false,"commit":"'"${PREV_COMMIT:0:7}"'","message":"Ya estás en la última versión."}'
  exit 0
fi

PREV_REQ_HASH="$(sha256sum "${APP_DIR}/backend/requirements.txt" 2>/dev/null | awk '{print $1}' || echo "")"

sync_files() {
  if [[ "${REPO_DIR}" != "${APP_DIR}" ]]; then
    cp -a "${REPO_DIR}/backend" "${REPO_DIR}/frontend" "${REPO_DIR}/scripts" "${APP_DIR}/"
    chmod +x "${APP_DIR}"/scripts/*.sh "${APP_DIR}"/scripts/*.py
    chown -R kiosk:kiosk "${APP_DIR}"
  fi
}

INSTALL_CHANGED="false"
if git -C "${REPO_DIR}" diff --name-only "${PREV_COMMIT}" "${TARGET_COMMIT}" 2>/dev/null | grep -qE '^(install\.sh|config/systemd/)'; then
  INSTALL_CHANGED="true"
fi

git -C "${REPO_DIR}" reset --hard "origin/${BRANCH}" >/dev/null
sync_files

NEW_REQ_HASH="$(sha256sum "${APP_DIR}/backend/requirements.txt" 2>/dev/null | awk '{print $1}' || echo "")"
if [[ "${NEW_REQ_HASH}" != "${PREV_REQ_HASH}" && -x "${APP_DIR}/venv/bin/pip" ]]; then
  "${APP_DIR}/venv/bin/pip" install -r "${APP_DIR}/backend/requirements.txt" -q >/dev/null 2>&1 || true
fi

# Conservar usuario real de pantalla al actualizar servicios systemd
if [[ -d "${REPO_DIR}/config/systemd" ]]; then
  DISP_USER="$(grep -E '^User=' /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null | head -n1 | cut -d= -f2 || echo "pi")"
  DISP_UID="$(id -u "${DISP_USER}" 2>/dev/null || echo "1000")"
  cp "${REPO_DIR}"/config/systemd/*.service "${REPO_DIR}"/config/systemd/*.timer /etc/systemd/system/ 2>/dev/null || true
  sed -i "s/^User=kiosk$/User=${DISP_USER}/" /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null || true
  sed -i "s/^Group=kiosk$/Group=${DISP_USER}/" /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null || true
  sed -i "s|^Environment=XDG_RUNTIME_DIR=.*|Environment=XDG_RUNTIME_DIR=/run/user/${DISP_UID}|" /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null || true
  rm -f /etc/systemd/system/graphical.target.wants/rpi-kiosk-display.service 2>/dev/null || true
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable rpi-kiosk-api.service rpi-kiosk-display.service rpi-kiosk-ap-watchdog.timer rpi-kiosk-ota.timer 2>/dev/null || true
fi

rm -rf /dev/shm/rpi-kiosk-webcache* 2>/dev/null || true
systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service

HEALTH_OK=0
for _ in $(seq 1 12); do
  sleep 1
  if curl -fsS --max-time 2 "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1; then
    HEALTH_OK=1
    break
  fi
done

if [[ "${HEALTH_OK}" -eq 1 ]]; then
  write_status true true "${TARGET_COMMIT:0:7}" "Actualizado automáticamente desde GitHub" "${INSTALL_CHANGED}"
  echo '{"ok":true,"updated":true,"commit":"'"${TARGET_COMMIT:0:7}"'","install_changed":'"${INSTALL_CHANGED}"'}'
else
  git -C "${REPO_DIR}" reset --hard "${PREV_COMMIT}" >/dev/null
  sync_files
  systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service
  write_status false false "${PREV_COMMIT:0:7}" "Rollback aplicado tras fallo de healthcheck" false
  echo '{"ok":false,"rollback":true,"restored":"'"${PREV_COMMIT:0:7}"'"}'
fi
