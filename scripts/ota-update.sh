#!/usr/bin/env bash
# Actualización automática y manual OTA desde GitHub con safe.directory, validación, ota_status.json y rollback.
set -euo pipefail

CMD="${1:-update}"
APP_DIR="/opt/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
CONFIG="${ETC_DIR}/kiosk.json"
STATUS_FILE="/var/lib/rpi-kiosk/state/ota_status.json"
LOCK_FILE="/tmp/rpi-kiosk-ota.lock"
HTTP_PORT="$(jq -r '.http_port // 8080' "${CONFIG}" 2>/dev/null || echo "8080")"
REPO_URL="$(jq -r '.maintenance.ota_repo_url // "https://github.com/JulianDS95/PiKiosk.git"' "${CONFIG}" 2>/dev/null || echo "https://github.com/JulianDS95/PiKiosk.git")"
REPO_DIR=""
NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

write_status() {
  local ok="$1" updated="$2" commit="$3" msg="$4" install_changed="${5:-false}"
  mkdir -p "$(dirname "${STATUS_FILE}")"
  if command -v jq >/dev/null 2>&1; then
    jq -cn --argjson ok "${ok}" --argjson updated "${updated}" --argjson install_changed "${install_changed}" \
      --arg commit "${commit}" --arg last_check "${NOW_UTC}" --arg message "${msg}" --arg repo "${REPO_DIR}" \
      '{ok:$ok,updated:$updated,install_changed:$install_changed,commit:$commit,last_check:$last_check,message:$message,repo_dir:$repo}' > "${STATUS_FILE}.tmp"
  else
    printf '{"ok":%s,"updated":%s,"install_changed":%s,"commit":"%s","last_check":"%s","message":"%s","repo_dir":"%s"}\n' \
      "${ok}" "${updated}" "${install_changed}" "${commit}" "${NOW_UTC}" "${msg//\"/}" "${REPO_DIR}" > "${STATUS_FILE}.tmp"
  fi
  mv "${STATUS_FILE}.tmp" "${STATUS_FILE}"
  chown kiosk:kiosk "${STATUS_FILE}" 2>/dev/null || true
}

emit_json() {
  local ok="$1" updated="$2" commit="$3" msg="$4" install_changed="${5:-false}" extra="${6:-}"
  if command -v jq >/dev/null 2>&1; then
    jq -cn --argjson ok "${ok}" --argjson updated "${updated}" --argjson install_changed "${install_changed}" \
      --arg commit "${commit}" --arg message "${msg}" --arg repo "${REPO_DIR}" --arg detail "${extra}" \
      '{ok:$ok,updated:$updated,install_changed:$install_changed,commit:$commit,message:$message,repo_dir:$repo,detail:$detail}'
  else
    printf '{"ok":%s,"updated":%s,"commit":"%s","message":"%s"}\n' "${ok}" "${updated}" "${commit}" "${msg//\"/}"
  fi
}

if [[ "${CMD}" == "status" ]]; then
  if [[ -f "${STATUS_FILE}" ]]; then
    cat "${STATUS_FILE}"
  else
    emit_json true false "—" "Sin verificaciones OTA registradas aún." false
  fi
  exit 0
fi

if [[ "${CMD}" != "update" && "${CMD}" != "force" ]]; then
  echo "Uso: $0 {update|force|status}" >&2
  exit 1
fi

FORCE=0
[[ "${CMD}" == "force" ]] && FORCE=1

exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  emit_json true false "—" "Ya hay una verificación OTA en curso." false
  exit 0
fi

if ! command -v git >/dev/null 2>&1; then
  write_status false false "—" "git no está instalado en este equipo."
  emit_json false false "—" "git no está instalado. Instala con: sudo apt install -y git"
  exit 1
fi

# 1. Localizar repositorio Git existente
if [[ -f "${ETC_DIR}/source-repo.txt" ]]; then
  CANDIDATE="$(tr -d '[:space:]' < "${ETC_DIR}/source-repo.txt")"
  if [[ -n "${CANDIDATE}" && -d "${CANDIDATE}/.git" ]]; then
    REPO_DIR="${CANDIDATE}"
  fi
fi

if [[ -z "${REPO_DIR}" ]]; then
  for d in /opt/rpi-kiosk-src /home/*/PiKiosk "${APP_DIR}"; do
    if [[ -d "${d}/.git" ]]; then
      REPO_DIR="${d}"
      echo "${REPO_DIR}" > "${ETC_DIR}/source-repo.txt" 2>/dev/null || true
      break
    fi
  done
fi

# 2. Si no existe repo local, clonarlo desde GitHub
if [[ -z "${REPO_DIR}" ]]; then
  if [[ -z "${REPO_URL}" ]]; then
    write_status false false "—" "No hay ota_repo_url configurado en kiosk.json."
    emit_json false false "—" "No hay ota_repo_url configurado en kiosk.json."
    exit 1
  fi
  REPO_DIR="/opt/rpi-kiosk-src"
  rm -rf "${REPO_DIR}" 2>/dev/null || true
  if ! clone_err="$(GIT_TERMINAL_PROMPT=0 timeout 60 git clone --depth 1 "${REPO_URL}" "${REPO_DIR}" 2>&1)"; then
    clean_err="$(echo "${clone_err}" | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-200)"
    write_status false false "—" "No se pudo clonar GitHub: ${clean_err}"
    emit_json false false "—" "No se pudo clonar ${REPO_URL}" false "${clean_err}"
    exit 1
  fi
  echo "${REPO_DIR}" > "${ETC_DIR}/source-repo.txt" 2>/dev/null || true
fi

git_safe() {
  git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" "$@"
}

# Asegurar que el remoto origin apunte al repositorio configurado
if ! git_safe remote get-url origin >/dev/null 2>&1 && [[ -n "${REPO_URL}" ]]; then
  git_safe remote add origin "${REPO_URL}" 2>/dev/null || true
fi

PREV_COMMIT="$(git_safe rev-parse HEAD 2>/dev/null || echo "")"
BRANCH="$(git_safe rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
if [[ -z "${BRANCH}" || "${BRANCH}" == "HEAD" ]]; then
  BRANCH="$(git_safe symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || true)"
fi
[[ -z "${BRANCH}" ]] && BRANCH="main"

# 3. Descargar cambios remotos (soporta clones superficiales y cambio main/master)
if ! fetch_err="$(GIT_TERMINAL_PROMPT=0 timeout 40 git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" fetch --depth 1 origin "${BRANCH}" 2>&1)"; then
  # Intentar rama alternativa si cambió entre main y master
  ALT_BRANCH="master"
  [[ "${BRANCH}" == "master" ]] && ALT_BRANCH="main"
  if fetch_err2="$(GIT_TERMINAL_PROMPT=0 timeout 40 git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" fetch --depth 1 origin "${ALT_BRANCH}" 2>&1)"; then
    BRANCH="${ALT_BRANCH}"
  else
    clean_err="$(echo "${fetch_err}" | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-200)"
    write_status false false "${PREV_COMMIT:0:7}" "Error al consultar GitHub: ${clean_err}"
    emit_json false false "${PREV_COMMIT:0:7}" "No se pudo consultar GitHub (${BRANCH})." false "${clean_err}"
    exit 1
  fi
fi

TARGET_COMMIT="$(git_safe rev-parse FETCH_HEAD 2>/dev/null || git_safe rev-parse "origin/${BRANCH}" 2>/dev/null || echo "")"
if [[ -z "${TARGET_COMMIT}" ]]; then
  write_status false false "${PREV_COMMIT:0:7}" "No se pudo leer el commit remoto."
  emit_json false false "${PREV_COMMIT:0:7}" "No se pudo leer el commit remoto."
  exit 1
fi

if [[ "${FORCE}" -eq 0 && -n "${PREV_COMMIT}" && "${PREV_COMMIT}" == "${TARGET_COMMIT}" ]]; then
  write_status true false "${PREV_COMMIT:0:7}" "Actualizado (sin commits nuevos)" false
  emit_json true false "${PREV_COMMIT:0:7}" "Ya estás en la última versión (${PREV_COMMIT:0:7})." false
  exit 0
fi

# 4. Validar que el commit tenga la estructura raíz esperada antes de pisar /opt/rpi-kiosk
if ! git_safe cat-file -e "${TARGET_COMMIT}:backend/main.py" 2>/dev/null || ! git_safe cat-file -e "${TARGET_COMMIT}:scripts/kiosk-launcher.sh" 2>/dev/null; then
  write_status false false "${PREV_COMMIT:0:7}" "El repositorio remoto no tiene backend/main.py en la raíz."
  emit_json false false "${PREV_COMMIT:0:7}" "Estructura inválida en GitHub (falta backend/main.py en raíz)."
  exit 1
fi

PREV_REQ_HASH="$(sha256sum "${APP_DIR}/backend/requirements.txt" 2>/dev/null | awk '{print $1}' || echo "")"

sync_files() {
  if [[ "${REPO_DIR}" != "${APP_DIR}" ]]; then
    mkdir -p "${APP_DIR}"
    rm -rf "${APP_DIR}/backend" "${APP_DIR}/frontend" "${APP_DIR}/scripts"
    cp -rf "${REPO_DIR}/backend" "${REPO_DIR}/frontend" "${REPO_DIR}/scripts" "${APP_DIR}/"
    chmod +x "${APP_DIR}"/scripts/*.sh "${APP_DIR}"/scripts/*.py 2>/dev/null || true
    chown -R kiosk:kiosk "${APP_DIR}" 2>/dev/null || true
  fi
}

INSTALL_CHANGED="false"
if [[ -n "${PREV_COMMIT}" && "${PREV_COMMIT}" != "${TARGET_COMMIT}" ]]; then
  if git_safe diff --name-only "${PREV_COMMIT}" "${TARGET_COMMIT}" 2>/dev/null | grep -qE '^(install\.sh|config/systemd/)'; then
    INSTALL_CHANGED="true"
  fi
fi

git_safe reset --hard "${TARGET_COMMIT}" >/dev/null
git_safe clean -fd backend frontend scripts config >/dev/null 2>&1 || true
sync_files

if [[ -x "${APP_DIR}/scripts/detect-hw.sh" ]]; then
  NEW_HW="$(mktemp)"
  if "${APP_DIR}/scripts/detect-hw.sh" > "${NEW_HW}" 2>/dev/null && jq -e '.family' "${NEW_HW}" >/dev/null 2>&1; then
    mv "${NEW_HW}" "${ETC_DIR}/hw-profile.json"
    chmod 644 "${ETC_DIR}/hw-profile.json" 2>/dev/null || true
  else
    rm -f "${NEW_HW}"
  fi
fi

NEW_REQ_HASH="$(sha256sum "${APP_DIR}/backend/requirements.txt" 2>/dev/null | awk '{print $1}' || echo "")"
if [[ "${NEW_REQ_HASH}" != "${PREV_REQ_HASH}" && -x "${APP_DIR}/venv/bin/pip" ]]; then
  "${APP_DIR}/venv/bin/pip" install -r "${APP_DIR}/backend/requirements.txt" -q >/dev/null 2>&1 || true
fi

# 5. Actualizar unidades systemd conservando el usuario real de escritorio
if [[ -d "${REPO_DIR}/config/systemd" ]]; then
  DISP_USER="$(grep -E '^User=' /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null | head -n1 | cut -d= -f2 || echo "pi")"
  [[ -z "${DISP_USER}" || "${DISP_USER}" == "kiosk" ]] && DISP_USER="$(grep -E '^autologin-user=' /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d/*.conf 2>/dev/null | tail -n1 | cut -d= -f2 || echo "pi")"
  [[ -z "${DISP_USER}" ]] && DISP_USER="pi"
  DISP_UID="$(id -u "${DISP_USER}" 2>/dev/null || echo "1000")"
  cp -f "${REPO_DIR}"/config/systemd/*.service "${REPO_DIR}"/config/systemd/*.timer /etc/systemd/system/ 2>/dev/null || true
  sed -i "s/^User=kiosk$/User=${DISP_USER}/" /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null || true
  sed -i "s/^Group=kiosk$/Group=${DISP_USER}/" /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null || true
  sed -i "s|^Environment=XDG_RUNTIME_DIR=.*|Environment=XDG_RUNTIME_DIR=/run/user/${DISP_UID}|" /etc/systemd/system/rpi-kiosk-display.service 2>/dev/null || true
  rm -f /etc/systemd/system/graphical.target.wants/rpi-kiosk-display.service 2>/dev/null || true
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable rpi-kiosk-api.service rpi-kiosk-display.service rpi-kiosk-ap-watchdog.timer rpi-kiosk-ota.timer 2>/dev/null || true
fi

# Asegurar permiso sudo para disparar OTA fuera del cgroup de la API
if [[ -f /etc/sudoers.d/rpi-kiosk ]] && ! grep -q 'systemctl start --no-block rpi-kiosk-ota.service' /etc/sudoers.d/rpi-kiosk; then
  echo 'kiosk ALL=(root) NOPASSWD: /usr/bin/systemctl start --no-block rpi-kiosk-ota.service' >> /etc/sudoers.d/rpi-kiosk
  echo 'kiosk ALL=(root) NOPASSWD: /usr/bin/systemctl start rpi-kiosk-ota.service' >> /etc/sudoers.d/rpi-kiosk
fi

stop_stale_display() {
  # Detiene el servicio systemd y cualquier instancia huérfana iniciada por autostart de escritorio
  systemctl stop rpi-kiosk-display.service 2>/dev/null || true
  pkill -TERM -f '/opt/rpi-kiosk/scripts/kiosk-launcher\.sh' 2>/dev/null || true
  pkill -TERM -f 'rpi-kiosk-chromium-' 2>/dev/null || true
  sleep 1
  pkill -KILL -f '/opt/rpi-kiosk/scripts/kiosk-launcher\.sh' 2>/dev/null || true
  pkill -KILL -f 'rpi-kiosk-chromium-' 2>/dev/null || true
}

stop_stale_display
rm -rf /dev/shm/rpi-kiosk-webcache* 2>/dev/null || true
systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service

HEALTH_OK=0
for _ in $(seq 1 25); do
  sleep 1
  if curl -fsS --max-time 2 "http://127.0.0.1:${HTTP_PORT}/api/health" >/dev/null 2>&1; then
    HEALTH_OK=1
    break
  fi
done

if [[ "${HEALTH_OK}" -eq 1 ]]; then
  MSG="Actualizado correctamente desde GitHub"
  [[ "${FORCE}" -eq 1 ]] && MSG="Re-sincronizado correctamente desde GitHub"
  write_status true true "${TARGET_COMMIT:0:7}" "${MSG}" "${INSTALL_CHANGED}"
  emit_json true true "${TARGET_COMMIT:0:7}" "${MSG}" "${INSTALL_CHANGED}"
else
  if [[ -n "${PREV_COMMIT}" ]]; then
    git_safe reset --hard "${PREV_COMMIT}" >/dev/null 2>&1 || true
    sync_files
    stop_stale_display
    systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service 2>/dev/null || true
  fi
  write_status false false "${PREV_COMMIT:0:7}" "Rollback aplicado tras fallo de healthcheck" false
  emit_json false false "${PREV_COMMIT:0:7}" "Rollback aplicado: la API no respondió en 25 s." false
  exit 1
fi
