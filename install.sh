#!/usr/bin/env bash
# Instalador idempotente de PiKiosk para Raspberry Pi OS (Pi 2/3/Zero 2 W/4/5 · armhf/aarch64 · X11/Wayland).
set -euo pipefail
trap 'rc=$?; echo "[ERROR] install.sh falló (código ${rc}) en la línea ${LINENO}: ${BASH_COMMAND}" >&2' ERR

APP_DIR="/opt/rpi-kiosk"
ETC_DIR="/etc/rpi-kiosk"
DATA_DIR="/var/lib/rpi-kiosk"
BACKUP_DIR="/var/backups/rpi-kiosk"
KIOSK_USER="kiosk"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_SRC="${SRC_DIR}/config/kiosk.example.json"
UNINSTALL=0
PURGE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_SRC="$2"; shift 2 ;;
    --uninstall) UNINSTALL=1; shift ;;
    --purge) UNINSTALL=1; PURGE=1; shift ;;
    *) echo "Argumento desconocido: $1" >&2; exit 1 ;;
  esac
done

[[ ${EUID} -ne 0 ]] && { echo "Ejecuta como root: sudo bash install.sh" >&2; exit 1; }

if [[ ${UNINSTALL} -eq 1 ]]; then
  systemctl disable --now rpi-kiosk-display.service rpi-kiosk-api.service rpi-kiosk-tunnel.service rpi-kiosk-ap-watchdog.timer rpi-kiosk-ota.timer rpi-kiosk-ota.service 2>/dev/null || true
  rm -f /etc/systemd/system/rpi-kiosk-*.service /etc/systemd/system/rpi-kiosk-*.timer
  rm -f /etc/sysctl.d/99-rpi-kiosk.conf /etc/systemd/journald.conf.d/rpi-kiosk.conf /etc/sudoers.d/rpi-kiosk /etc/cron.d/rpi-kiosk-reboot
  rm -f /etc/lightdm/lightdm.conf.d/99-pikiosk-autologin.conf
  rm -f /home/*/.config/autostart/rpi-kiosk.desktop
  for f in /home/*/.config/labwc/autostart /home/*/.config/lxsession/LXDE-pi/autostart; do
    [[ -f "${f}" ]] && sed -i '/rpi-kiosk\/scripts\/kiosk-launcher\.sh/d' "${f}" 2>/dev/null || true
  done
  for f in /home/*/.config/kanshi/config; do
    [[ -f "${f}" ]] && sed -i '/# BEGIN PIKIOSK-ROTATION/,/# END PIKIOSK-ROTATION/d' "${f}" 2>/dev/null || true
  done
  systemctl daemon-reload
  if [[ ${PURGE} -eq 1 ]]; then
    nmcli con delete rpi-kiosk-rescue-ap 2>/dev/null || true
    rm -rf "${APP_DIR}" /opt/rpi-kiosk-src "${ETC_DIR}" "${DATA_DIR}" "${BACKUP_DIR}"
    rm -rf /dev/shm/rpi-kiosk-* /run/rpi-kiosk-offline-since /tmp/rpi-kiosk-* /usr/share/icons/pikiosk-hidden
    rm -rf "${SRC_DIR}" 2>/dev/null || true
    userdel -r "${KIOSK_USER}" 2>/dev/null || true
    groupdel "${KIOSK_USER}" 2>/dev/null || true
    echo "[*] PiKiosk desinstalado por completo (incluyendo datos, caché, logs, repo y usuario ${KIOSK_USER})."
  else
    echo "[*] Servicios y autoarranque removidos (los datos en ${DATA_DIR} y ${ETC_DIR} se conservaron; usa --purge para borrar todo)."
  fi
  exit 0
fi

# Verificar estructura del repositorio antes de instalar
for REQ_PATH in "${SRC_DIR}/backend/main.py" "${SRC_DIR}/scripts/kiosk-launcher.sh" "${SRC_DIR}/config/systemd/rpi-kiosk-api.service" "${SRC_DIR}/config/systemd/rpi-kiosk-display.service" "${SRC_DIR}/config/systemd/rpi-kiosk-ota.timer"; do
  if [[ ! -f "${REQ_PATH}" ]]; then
    echo "[ERROR] Falta el archivo requerido: ${REQ_PATH}" >&2
    echo "        Verifica que clonaste el repo completo y que backend/, scripts/ y config/ están en la raíz de ${SRC_DIR}." >&2
    exit 1
  fi
done

echo "[1/5] Respaldando configuración previa y actualizando índices apt..."
mkdir -p "${BACKUP_DIR}"
[[ -f "${ETC_DIR}/kiosk.json" ]] && cp -a "${ETC_DIR}/kiosk.json" "${BACKUP_DIR}/kiosk.json.$(date +%Y%m%d%H%M%S)"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq || echo "[WARN] apt-get update devolvió advertencias; continuando con índices locales..."
ARCH_NOW="$(uname -m)"
HAS_NEON=true
if [[ "${ARCH_NOW}" == "armv6l" ]] || ([[ "${ARCH_NOW}" != "aarch64" && "${ARCH_NOW}" != "x86_64" ]] && ! grep -qwE 'neon|asimd' /proc/cpuinfo 2>/dev/null); then
  HAS_NEON=false
fi

if [[ "${HAS_NEON}" == "true" ]]; then
  CHROME_PKG="chromium"
  apt-cache show chromium >/dev/null 2>&1 || CHROME_PKG="chromium-browser"
  BROWSER_PKGS=("${CHROME_PKG}" ffmpeg)
else
  echo "[*] Detectado hardware sin NEON (${ARCH_NOW}): omitiendo Chromium y usando mpv/feh/QR PNG."
  BROWSER_PKGS=(feh netsurf-gtk)
fi

echo "[2/5] Instalando paquetes base del sistema..."
CORE_PKGS=(
  python3 python3-venv python3-pip git jq curl iproute2 iputils-ping
  ca-certificates unzip openssl fonts-dejavu-core
)
apt-get install -y --no-install-recommends "${CORE_PKGS[@]}"

OPTIONAL_PKGS=(
  python3-pam libpam0g python3-pil python3-qrcode
  mpv "${BROWSER_PKGS[@]}"
  network-manager hostapd dnsmasq avahi-daemon
  unclutter x11-xserver-utils xdotool wlr-randr kanshi
  cec-utils grim scrot
)
for PKG in "${OPTIONAL_PKGS[@]}"; do
  apt-get install -y --no-install-recommends "${PKG}" >/dev/null 2>&1 || echo "[WARN] Paquete opcional no instalado: ${PKG}"
done

command -v jq >/dev/null 2>&1 || { echo "[ERROR] jq no está disponible tras apt-get install." >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "[ERROR] python3 no está disponible tras apt-get install." >&2; exit 1; }

systemctl enable --now NetworkManager 2>/dev/null || true
systemctl disable hostapd dnsmasq 2>/dev/null || true

if ! id -u "${KIOSK_USER}" >/dev/null 2>&1; then
  if getent group "${KIOSK_USER}" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -g "${KIOSK_USER}" -G video,audio,render,input,gpio,netdev "${KIOSK_USER}"
  else
    useradd -m -s /bin/bash -G video,audio,render,input,gpio,netdev "${KIOSK_USER}"
  fi
else
  usermod -aG video,audio,render,input,gpio,netdev "${KIOSK_USER}" 2>/dev/null || true
fi

echo "[3/5] Copiando archivos a ${APP_DIR} e instalando entorno Python..."
mkdir -p "${APP_DIR}" "${ETC_DIR}" "${DATA_DIR}/cache" "${DATA_DIR}/packs" "${DATA_DIR}/state" "${DATA_DIR}/logs" "${DATA_DIR}/tmp"
rm -rf "${APP_DIR}/backend" "${APP_DIR}/frontend" "${APP_DIR}/scripts"
cp -a "${SRC_DIR}/backend" "${SRC_DIR}/frontend" "${SRC_DIR}/scripts" "${APP_DIR}/"
chmod +x "${APP_DIR}"/scripts/*.sh "${APP_DIR}"/scripts/*.py

[[ ! -f "${ETC_DIR}/kiosk.json" ]] && cp "${CONFIG_SRC}" "${ETC_DIR}/kiosk.json"
# Registrar automáticamente el usuario SSH real (${SUDO_USER}) en auth.allowed_users
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  jq --arg u "${SUDO_USER}" '.auth.allowed_users = ((.auth.allowed_users // []) + [$u, "*"] | unique)' "${ETC_DIR}/kiosk.json" > "${ETC_DIR}/kiosk.json.tmp" && mv "${ETC_DIR}/kiosk.json.tmp" "${ETC_DIR}/kiosk.json"
fi

if [[ ! -d "${APP_DIR}/venv" ]]; then
  python3 -m venv --system-site-packages "${APP_DIR}/venv"
fi
"${APP_DIR}/venv/bin/pip" install --upgrade pip --prefer-binary -q || echo "[WARN] No se pudo actualizar pip; continuando..."
if ! "${APP_DIR}/venv/bin/pip" install --prefer-binary -r "${APP_DIR}/backend/requirements.txt"; then
  echo "[WARN] Falló la instalación completa de requirements.txt; reintentando sin pillow (usa python3-pil del sistema)..."
  grep -vi '^pillow' "${APP_DIR}/backend/requirements.txt" > /tmp/pikiosk-req-min.txt
  "${APP_DIR}/venv/bin/pip" install --prefer-binary -r /tmp/pikiosk-req-min.txt
  rm -f /tmp/pikiosk-req-min.txt
fi

"${APP_DIR}/scripts/detect-hw.sh" > "${ETC_DIR}/hw-profile.json" || echo '{"ram_mb":1024,"family":"pi3","has_neon":true,"display_server":"wayland"}' > "${ETC_DIR}/hw-profile.json"

RAM_MB="$(jq -r '.ram_mb // 1024' "${ETC_DIR}/hw-profile.json" 2>/dev/null || echo 1024)"
if [[ "${RAM_MB}" =~ ^[0-9]+$ ]] && [[ "${RAM_MB}" -le 1024 ]] && [[ -f /etc/dphys-swapfile ]]; then
  sed -i 's/^CONF_SWAPSIZE=.*/CONF_SWAPSIZE=1024/' /etc/dphys-swapfile
  systemctl restart dphys-swapfile 2>/dev/null || true
fi

mkdir -p /etc/systemd/journald.conf.d /etc/hostapd
cp "${SRC_DIR}/config/hardening/99-rpi-kiosk-sysctl.conf" /etc/sysctl.d/99-rpi-kiosk.conf
cp "${SRC_DIR}/config/hardening/journald-kiosk.conf" /etc/systemd/journald.conf.d/rpi-kiosk.conf
cp "${SRC_DIR}/config/hardening/hostapd-setup.conf" /etc/hostapd/rpi-kiosk-ap.conf
cp "${SRC_DIR}/config/hardening/dnsmasq-setup.conf" /etc/dnsmasq.d/rpi-kiosk-ap.conf
sysctl --system >/dev/null 2>&1 || true
systemctl restart systemd-journald 2>/dev/null || true

# Detectar el usuario real de escritorio/autologin (en Bookworm/Trixie suele ser SUDO_USER, no 'kiosk')
RUN_USER="${KIOSK_USER}"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id -u "${SUDO_USER}" >/dev/null 2>&1; then
  RUN_USER="${SUDO_USER}"
elif [[ -f /etc/lightdm/lightdm.conf ]]; then
  LDM_USER="$(grep -E '^autologin-user=' /etc/lightdm/lightdm.conf | tail -n1 | cut -d= -f2 || true)"
  [[ -n "${LDM_USER}" ]] && id -u "${LDM_USER}" >/dev/null 2>&1 && RUN_USER="${LDM_USER}"
fi
RUN_UID="$(id -u "${RUN_USER}")"
RUN_HOME="$(eval echo "~${RUN_USER}")"
usermod -aG video,audio,render,input,gpio,netdev,kiosk "${RUN_USER}" 2>/dev/null || true
loginctl enable-linger "${RUN_USER}" 2>/dev/null || true

# Permisos sudo estrictos para autenticación PAM, Wi-Fi, pantalla/CEC, captura, OTA y reinicio
cat >/etc/sudoers.d/rpi-kiosk <<EOF
kiosk ALL=(root) NOPASSWD: /usr/bin/python3 /opt/rpi-kiosk/scripts/verify-pi-password.py *
kiosk ALL=(root) NOPASSWD: /opt/rpi-kiosk/scripts/wifi-manager.sh *
kiosk ALL=(root) NOPASSWD: /opt/rpi-kiosk/scripts/display-control.sh *
kiosk ALL=(root) NOPASSWD: /opt/rpi-kiosk/scripts/ota-update.sh *
kiosk ALL=(root) NOPASSWD: /opt/rpi-kiosk/scripts/tunnel-manager.sh *
kiosk ALL=(root) NOPASSWD: /sbin/reboot
kiosk ALL=(root) NOPASSWD: /usr/bin/systemctl restart rpi-kiosk-display.service
kiosk ALL=(root) NOPASSWD: /usr/bin/systemctl start --no-block rpi-kiosk-ota.service
kiosk ALL=(root) NOPASSWD: /usr/bin/systemctl start rpi-kiosk-ota.service
EOF
chmod 0440 /etc/sudoers.d/rpi-kiosk

if ! command -v cloudflared >/dev/null 2>&1; then
  ARCH=$(dpkg --print-architecture)
  case "${ARCH}" in
    arm64) CF_BIN="cloudflared-linux-arm64" ;;
    armhf) CF_BIN="cloudflared-linux-arm" ;;
    *) CF_BIN="" ;;
  esac
  [[ -n "${CF_BIN}" ]] && curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/${CF_BIN}" -o /usr/local/bin/cloudflared && chmod +x /usr/local/bin/cloudflared || true
fi

DESIRED_HOST=$(jq -r '.hostname // "rpi-kiosk"' "${ETC_DIR}/kiosk.json")
hostnamectl set-hostname "${DESIRED_HOST}" 2>/dev/null || true
systemctl enable --now avahi-daemon 2>/dev/null || true

# Auto-arranque y auto-login al encender: LightDM en Pi OS Desktop o getty@tty1/DRM en Pi OS Lite
BOOT_MODE="lite-drm"
if command -v raspi-config >/dev/null 2>&1; then
  raspi-config nonint do_blanking 1 2>/dev/null || true
fi
if systemctl list-unit-files lightdm.service >/dev/null 2>&1; then
  BOOT_MODE="desktop-autologin"
  systemctl set-default graphical.target 2>/dev/null || true
  systemctl enable lightdm.service 2>/dev/null || true
  if command -v raspi-config >/dev/null 2>&1; then
    raspi-config nonint do_boot_behaviour B4 2>/dev/null || true
  fi
  mkdir -p /etc/lightdm/lightdm.conf.d
  cat >/etc/lightdm/lightdm.conf.d/99-pikiosk-autologin.conf <<EOF
[Seat:*]
autologin-user=${RUN_USER}
autologin-user-timeout=0
EOF
  if [[ -f /etc/lightdm/lightdm.conf ]]; then
    sed -i "s/^#*autologin-user=.*/autologin-user=${RUN_USER}/" /etc/lightdm/lightdm.conf 2>/dev/null || true
  fi
else
  mkdir -p /etc/systemd/system/getty@tty1.service.d
  cat >/etc/systemd/system/getty@tty1.service.d/autologin.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin ${RUN_USER} --noclear %I \$TERM
EOF
fi

# Crear tema de cursor 100% transparente multi-tamaño (16/24/32/48) para Wayland/labwc, X11, GTK y Chromium
mkdir -p /usr/share/icons/pikiosk-hidden/cursors
cat >/usr/share/icons/pikiosk-hidden/index.theme <<'EOF'
[Icon Theme]
Name=pikiosk-hidden
Comment=Transparent cursor for kiosk mode
EOF
python3 - <<'PYEOF'
import os, struct, pathlib
base = pathlib.Path("/usr/share/icons/pikiosk-hidden/cursors")
base.mkdir(parents=True, exist_ok=True)
sizes = [16, 24, 32, 48]
# Archivo Xcursor válido multi-tamaño 1x1 completamente transparente (ARGB=0x00000000)
file_header = struct.pack("<4sIII", b"Xcur", 16, 0x10000, len(sizes))
toc = b""
body = b""
base_offset = 16 + len(sizes) * 12
for sz in sizes:
    toc += struct.pack("<III", 0xfffd0002, sz, base_offset + len(body))
    body += struct.pack("<IIIIIIIII", 36, 0xfffd0002, sz, 1, 1, 1, 0, 0, 0) + struct.pack("<I", 0)
empty = base / "left_ptr"
empty.write_bytes(file_header + toc + body)
for name in [
    "default", "arrow", "right_ptr", "top_left_arrow", "pointer", "hand", "hand1", "hand2",
    "text", "xterm", "ibeam", "vertical-text", "wait", "watch", "progress", "crosshair",
    "move", "fleur", "grab", "grabbing", "not-allowed", "no-drop", "help", "context-menu",
    "all-scroll", "circle", "plus", "cell", "copy", "alias", "dnd-copy", "dnd-move", "none",
    "zoom-in", "zoom-out", "sb_h_double_arrow", "sb_v_double_arrow",
    "ns-resize", "ew-resize", "nesw-resize", "nwse-resize", "col-resize", "row-resize",
    "08e8e1c95fe2fc01f976f1e063a24ccd", "3ecb610c1bf2410f44200f48c40d3599",
    "9d800788f1b08800ae810202386a0822", "e29285e634086352946a0e7090d73106",
]:
    link = base / name
    if link.exists() or link.is_symlink():
        link.unlink()
    os.symlink("left_ptr", link)
PYEOF
chmod -R a+rX /usr/share/icons/pikiosk-hidden

# Fijar pikiosk-hidden como tema de cursor por defecto en todo el sistema (X11, XWayland, GTK y labwc)
mkdir -p /usr/share/icons/default "${RUN_HOME}/.icons/default" "${RUN_HOME}/.config/gtk-3.0" /etc/xdg/labwc
cat >/usr/share/icons/default/index.theme <<'EOF'
[Icon Theme]
Name=Default
Comment=Default Cursor Theme
Inherits=pikiosk-hidden
EOF
cp /usr/share/icons/default/index.theme "${RUN_HOME}/.icons/default/index.theme"
chmod a+r /usr/share/icons/default/index.theme

GTK3_INI="${RUN_HOME}/.config/gtk-3.0/settings.ini"
if [[ -f "${GTK3_INI}" ]]; then
  grep -q '^gtk-cursor-theme-name=' "${GTK3_INI}" && sed -i 's/^gtk-cursor-theme-name=.*/gtk-cursor-theme-name=pikiosk-hidden/' "${GTK3_INI}" || echo 'gtk-cursor-theme-name=pikiosk-hidden' >> "${GTK3_INI}"
  grep -q '^gtk-cursor-theme-size=' "${GTK3_INI}" && sed -i 's/^gtk-cursor-theme-size=.*/gtk-cursor-theme-size=1/' "${GTK3_INI}" || echo 'gtk-cursor-theme-size=1' >> "${GTK3_INI}"
else
  cat >"${GTK3_INI}" <<'EOF'
[Settings]
gtk-cursor-theme-name=pikiosk-hidden
gtk-cursor-theme-size=1
EOF
fi

touch /etc/environment
grep -q '^XCURSOR_THEME=' /etc/environment && sed -i 's/^XCURSOR_THEME=.*/XCURSOR_THEME=pikiosk-hidden/' /etc/environment || echo 'XCURSOR_THEME=pikiosk-hidden' >> /etc/environment
grep -q '^XCURSOR_SIZE=' /etc/environment && sed -i 's/^XCURSOR_SIZE=.*/XCURSOR_SIZE=1/' /etc/environment || echo 'XCURSOR_SIZE=1' >> /etc/environment

# Políticas gestionadas de Chromium: desactivan traducción/idioma, notificaciones, contraseñas y pop-ups
mkdir -p /etc/chromium/policies/managed /etc/chromium-browser/policies/managed
cat >/etc/chromium/policies/managed/pikiosk.json <<'EOF'
{
  "TranslateEnabled": false,
  "DefaultNotificationsSetting": 2,
  "DefaultGeolocationSetting": 2,
  "DefaultPopupsSetting": 2,
  "PasswordManagerEnabled": false,
  "AutofillAddressEnabled": false,
  "AutofillCreditCardEnabled": false,
  "BrowserSignin": 0,
  "SyncDisabled": true,
  "PromotionsEnabled": false,
  "MetricsReportingEnabled": false,
  "WelcomePageOnOSUpgradeEnabled": false,
  "ComponentUpdatesEnabled": false,
  "RestoreOnStartup": 0,
  "CommandLineFlagSecurityWarningsEnabled": false,
  "SpellcheckEnabled": false,
  "SuppressUnsupportedOSWarning": true
}
EOF
cp /etc/chromium/policies/managed/pikiosk.json /etc/chromium-browser/policies/managed/pikiosk.json

# Configurar Wayland/labwc para ocultar cursor y evitar pop-ups de notificación desde el arranque
mkdir -p "${RUN_HOME}/.config/autostart" "${RUN_HOME}/.config/labwc"
cat >"${RUN_HOME}/.config/autostart/rpi-kiosk.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=PiKiosk Display
Comment=Inicia PiKiosk en pantalla completa al encender
Exec=/opt/rpi-kiosk/scripts/kiosk-launcher.sh
X-GNOME-Autostart-enabled=true
Terminal=false
EOF

for ENV_F in /etc/xdg/labwc/environment "${RUN_HOME}/.config/labwc/environment"; do
  touch "${ENV_F}"
  grep -q '^XCURSOR_THEME=' "${ENV_F}" && sed -i 's/^XCURSOR_THEME=.*/XCURSOR_THEME=pikiosk-hidden/' "${ENV_F}" || echo 'XCURSOR_THEME=pikiosk-hidden' >> "${ENV_F}"
  grep -q '^XCURSOR_SIZE=' "${ENV_F}" && sed -i 's/^XCURSOR_SIZE=.*/XCURSOR_SIZE=1/' "${ENV_F}" || echo 'XCURSOR_SIZE=1' >> "${ENV_F}"
done

LABWC_AUTO="${RUN_HOME}/.config/labwc/autostart"
touch "${LABWC_AUTO}"
if ! grep -q '/opt/rpi-kiosk/scripts/kiosk-launcher.sh' "${LABWC_AUTO}"; then
  echo '/opt/rpi-kiosk/scripts/kiosk-launcher.sh &' >> "${LABWC_AUTO}"
fi

# Soporte adicional para escritorio X11 clásico (LXDE-pi / openbox en Bullseye/Bookworm)
LXDE_AUTO_DIR="${RUN_HOME}/.config/lxsession/LXDE-pi"
if [[ -d "${LXDE_AUTO_DIR}" || -d /etc/xdg/lxsession/LXDE-pi ]]; then
  mkdir -p "${LXDE_AUTO_DIR}"
  LXDE_AUTO="${LXDE_AUTO_DIR}/autostart"
  if [[ ! -f "${LXDE_AUTO}" && -f /etc/xdg/lxsession/LXDE-pi/autostart ]]; then
    cp /etc/xdg/lxsession/LXDE-pi/autostart "${LXDE_AUTO}"
  fi
  touch "${LXDE_AUTO}"
  if ! grep -q '/opt/rpi-kiosk/scripts/kiosk-launcher.sh' "${LXDE_AUTO}"; then
    echo '@/opt/rpi-kiosk/scripts/kiosk-launcher.sh' >> "${LXDE_AUTO}"
  fi
  chown -R "${RUN_USER}:${RUN_USER}" "${RUN_HOME}/.config/lxsession"
fi

chown -R "${RUN_USER}:${RUN_USER}" "${RUN_HOME}/.icons" "${RUN_HOME}/.config/gtk-3.0" "${RUN_HOME}/.config/autostart" "${RUN_HOME}/.config/labwc"

chown -R "${KIOSK_USER}:${KIOSK_USER}" "${APP_DIR}" "${DATA_DIR}"
chmod 640 "${ETC_DIR}/kiosk.json"
chown root:"${KIOSK_USER}" "${ETC_DIR}/kiosk.json"
[[ -d "${SRC_DIR}/.git" ]] && echo "${SRC_DIR}" > "${ETC_DIR}/source-repo.txt"

echo "[4/5] Instalando unidades systemd y habilitando autoarranque..."
cp "${SRC_DIR}"/config/systemd/*.service "${SRC_DIR}"/config/systemd/*.timer /etc/systemd/system/
# Ajustar rpi-kiosk-display.service al usuario real de la sesión gráfica
sed -i "s/^User=kiosk$/User=${RUN_USER}/" /etc/systemd/system/rpi-kiosk-display.service
sed -i "s/^Group=kiosk$/Group=${RUN_USER}/" /etc/systemd/system/rpi-kiosk-display.service
sed -i "s|^Environment=XDG_RUNTIME_DIR=.*|Environment=XDG_RUNTIME_DIR=/run/user/${RUN_UID}|" /etc/systemd/system/rpi-kiosk-display.service

rm -f /etc/systemd/system/graphical.target.wants/rpi-kiosk-display.service 2>/dev/null || true
rm -rf /dev/shm/rpi-kiosk-webcache* 2>/dev/null || true
systemctl daemon-reload
systemctl enable rpi-kiosk-api.service rpi-kiosk-tunnel.service rpi-kiosk-display.service rpi-kiosk-ap-watchdog.timer rpi-kiosk-ota.timer

echo "[5/5] Iniciando servicios..."
systemctl restart rpi-kiosk-api.service || echo "[WARN] rpi-kiosk-api.service tardó en arrancar; revisa: journalctl -u rpi-kiosk-api.service -n 30 --no-pager"
systemctl restart rpi-kiosk-tunnel.service rpi-kiosk-display.service rpi-kiosk-ap-watchdog.timer rpi-kiosk-ota.timer || echo "[WARN] Algún servicio secundario no arrancó de inmediato; revisa systemctl status."

echo "[OK] PiKiosk instalado con auto-arranque (${BOOT_MODE}, usuario: ${RUN_USER}, auto-update GitHub cada 10 min). Portal: http://${DESIRED_HOST}.local:8080"
