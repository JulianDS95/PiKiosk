#!/usr/bin/env bash
# Instalador idempotente de rpi-kiosk-offline para Raspberry Pi OS (Bullseye/Bookworm/Trixie)
# Soporta Pi 2, Pi 3 (B/B+/A+/Zero 2 W), Pi 4 y Pi 5 (armhf/aarch64, X11 y Wayland/labwc).
set -euo pipefail

APP_DIR="/opt/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
DATA_DIR="/var/lib/rpi-kiosk"
BACKUP_DIR="/var/backups/rpi-kiosk"
KIOSK_USER="kiosk"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_SRC="${SRC_DIR}/config/kiosk.example.json"
UNINSTALL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_SRC="$2"; shift 2 ;;
    --uninstall) UNINSTALL=1; shift ;;
    *) echo "Argumento desconocido: $1" >&2; exit 1 ;;
  esac
done

if [[ ${EUID} -ne 0 ]]; then
  echo "Ejecuta como root: sudo ./install.sh" >&2
  exit 1
fi

uninstall_kiosk() {
  echo "[*] Desinstalando servicios rpi-kiosk..."
  systemctl disable --now rpi-kiosk-display.service rpi-kiosk-api.service \
    rpi-kiosk-tunnel.service rpi-kiosk-ap-watchdog.timer 2>/dev/null || true
  rm -f /etc/systemd/system/rpi-kiosk-*.service /etc/systemd/system/rpi-kiosk-*.timer
  rm -f /etc/sysctl.d/99-rpi-kiosk.conf /etc/systemd/journald.conf.d/rpi-kiosk.conf
  rm -f /etc/sudoers.d/rpi-kiosk
  systemctl daemon-reload
  echo "[*] Servicios removidos. Los datos en ${DATA_DIR} se conservan por seguridad."
  exit 0
}

[[ ${UNINSTALL} -eq 1 ]] && uninstall_kiosk

echo "[1/8] Creando respaldo previo (si existe instalación anterior)..."
mkdir -p "${BACKUP_DIR}"
if [[ -f "${ETC_DIR}/kiosk.json" ]]; then
  cp -a "${ETC_DIR}/kiosk.json" "${BACKUP_DIR}/kiosk.json.$(date +%Y%m%d%H%M%S)"
fi

echo "[2/8] Instalando dependencias base del sistema..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
CHROME_PKG="chromium"
apt-cache show chromium >/dev/null 2>&1 || CHROME_PKG="chromium-browser"

apt-get install -y --no-install-recommends \
  python3 python3-venv python3-pip \
  mpv "${CHROME_PKG}" \
  network-manager hostapd dnsmasq avahi-daemon \
  curl jq iproute2 iputils-ping ca-certificates unzip openssl \
  unclutter x11-xserver-utils xdotool wlr-randr 2>/dev/null || true

# Asegurar NetworkManager habilitado para gestión Wi-Fi moderna con rollback
systemctl enable --now NetworkManager 2>/dev/null || true
systemctl disable hostapd dnsmasq 2>/dev/null || true

echo "[3/8] Creando usuario dedicado '${KIOSK_USER}' y directorios..."
if ! id -u "${KIOSK_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G video,audio,render,input,gpio,netdev "${KIOSK_USER}"
else
  usermod -aG video,audio,render,input,gpio,netdev "${KIOSK_USER}" 2>/dev/null || true
fi

mkdir -p "${APP_DIR}" "${ETC_DIR}" "${DATA_DIR}/cache" "${DATA_DIR}/packs" \
  "${DATA_DIR}/state" "${DATA_DIR}/logs" "${DATA_DIR}/tmp"

cp -a "${SRC_DIR}/backend" "${SRC_DIR}/frontend" "${SRC_DIR}/scripts" "${APP_DIR}/"
chmod +x "${APP_DIR}"/scripts/*.sh "${APP_DIR}/scripts/gpio-reset-daemon.py"

if [[ ! -f "${ETC_DIR}/kiosk.json" ]]; then
  cp "${CONFIG_SRC}" "${ETC_DIR}/kiosk.json"
  # Hashear PIN por defecto en primer despliegue
  DEFAULT_PIN=$(jq -r '.pairing.reset_pin_default_note // "482910"' "${ETC_DIR}/kiosk.json")
  PIN_HASH=$(printf '%s' "${DEFAULT_PIN}" | sha256sum | awk '{print $1}')
  jq --arg h "sha256:${PIN_HASH}" '.pairing.reset_pin_hash = $h' "${ETC_DIR}/kiosk.json" > "${ETC_DIR}/kiosk.json.tmp"
  mv "${ETC_DIR}/kiosk.json.tmp" "${ETC_DIR}/kiosk.json"
fi

echo "[4/8] Configurando entorno virtual Python..."
if [[ ! -d "${APP_DIR}/venv" ]]; then
  python3 -m venv "${APP_DIR}/venv"
fi
"${APP_DIR}/venv/bin/pip" install --upgrade pip -q
"${APP_DIR}/venv/bin/pip" install -r "${APP_DIR}/backend/requirements.txt" -q

echo "[5/8] Detectando hardware, arquitectura y servidor gráfico..."
"${APP_DIR}/scripts/detect-hw.sh" > "${ETC_DIR}/hw-profile.json"
cat "${ETC_DIR}/hw-profile.json"

# Ajustar swap seguro en Pi 2 / Pi 3 / Zero 2 W (<= 1024 MB RAM)
RAM_MB=$(jq -r '.ram_mb' "${ETC_DIR}/hw-profile.json")
if [[ "${RAM_MB}" -le 1024 ]] && [[ -f /etc/dphys-swapfile ]]; then
  sed -i 's/^CONF_SWAPSIZE=.*/CONF_SWAPSIZE=1024/' /etc/dphys-swapfile
  systemctl restart dphys-swapfile 2>/dev/null || true
fi

echo "[6/8] Aplicando endurecimiento mínimo y protección microSD..."
mkdir -p /etc/systemd/journald.conf.d /etc/hostapd
cp "${SRC_DIR}/config/hardening/99-rpi-kiosk-sysctl.conf" /etc/sysctl.d/99-rpi-kiosk.conf
cp "${SRC_DIR}/config/hardening/journald-kiosk.conf" /etc/systemd/journald.conf.d/rpi-kiosk.conf
cp "${SRC_DIR}/config/hardening/hostapd-setup.conf" /etc/hostapd/rpi-kiosk-ap.conf
cp "${SRC_DIR}/config/hardening/dnsmasq-setup.conf" /etc/dnsmasq.d/rpi-kiosk-ap.conf
sysctl --system >/dev/null 2>&1 || true
systemctl restart systemd-journald 2>/dev/null || true

# Permisos sudo mínimos y auditables para wifi-manager y tunnel-manager
cat >/etc/sudoers.d/rpi-kiosk <<'EOF'
kiosk ALL=(root) NOPASSWD: /opt/rpi-kiosk/scripts/wifi-manager.sh *
kiosk ALL=(root) NOPASSWD: /opt/rpi-kiosk/scripts/tunnel-manager.sh *
kiosk ALL=(root) NOPASSWD: /usr/bin/systemctl restart rpi-kiosk-display.service
EOF
chmod 0440 /etc/sudoers.d/rpi-kiosk

echo "[7/8] Instalando cloudflared opcional para túneles salientes sin abrir puertos..."
if ! command -v cloudflared >/dev/null 2>&1; then
  ARCH=$(dpkg --print-architecture)
  case "${ARCH}" in
    arm64) CF_BIN="cloudflared-linux-arm64" ;;
    armhf) CF_BIN="cloudflared-linux-arm" ;;
    *) CF_BIN="" ;;
  esac
  if [[ -n "${CF_BIN}" ]]; then
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/${CF_BIN}" \
      -o /usr/local/bin/cloudflared && chmod +x /usr/local/bin/cloudflared || \
      echo "[!] No se pudo descargar cloudflared (sin red). Se usará fallback AP/LAN."
  fi
fi

# Hostname mDNS rpi-kiosk.local
DESIRED_HOST=$(jq -r '.hostname // "rpi-kiosk"' "${ETC_DIR}/kiosk.json")
hostnamectl set-hostname "${DESIRED_HOST}" 2>/dev/null || true
systemctl enable --now avahi-daemon 2>/dev/null || true

# Autologin en TTY1 y supresión de mensajes de consola
mkdir -p /etc/systemd/system/getty@tty1.service.d
cat >/etc/systemd/system/getty@tty1.service.d/autologin.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin ${KIOSK_USER} --noclear %I $TERM
EOF

echo "[8/8] Instalando unidades systemd y arrancando servicios..."
chown -R "${KIOSK_USER}:${KIOSK_USER}" "${APP_DIR}" "${DATA_DIR}"
chmod 640 "${ETC_DIR}/kiosk.json"
chown root:"${KIOSK_USER}" "${ETC_DIR}/kiosk.json"

cp "${SRC_DIR}"/config/systemd/*.service "${SRC_DIR}"/config/systemd/*.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now rpi-kiosk-api.service rpi-kiosk-tunnel.service \
  rpi-kiosk-display.service rpi-kiosk-ap-watchdog.timer

echo "[OK] Instalación completa. Portal local: http://${DESIRED_HOST}.local:8080"
