#!/usr/bin/env bash
# Gestor Wi-Fi seguro para Raspberry Pi OS Bookworm/Trixie (NetworkManager) con rollback y protección de red local.
set -euo pipefail

CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
AP_SSID="$(jq -r '.ap_fallback.ssid // "RPi-Kiosk-Setup"' "${CONFIG}" 2>/dev/null || echo "RPi-Kiosk-Setup")"
AP_TRIGGER_SEC="$(jq -r '.ap_fallback.trigger_after_offline_seconds // 45' "${CONFIG}" 2>/dev/null || echo "45")"
STATE_FILE="/var/lib/rpi-kiosk/state/wifi_state.json"
AP_CON_NAME="rpi-kiosk-rescue-ap"

has_nm() { command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager; }
check_connectivity() { curl -fsS --max-time 2 "https://connectivitycheck.gstatic.com/generate_204" >/dev/null 2>&1 || ping -c 1 -W 1 1.1.1.1 >/dev/null 2>&1; }

detect_wifi_iface() {
  local iface=""
  if has_nm; then
    iface="$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}' || true)"
  fi
  echo "${iface:-wlan0}"
}

IFACE="$(detect_wifi_iface)"

get_iface_ip() {
  ip -4 -o addr show dev "${IFACE}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true
}

get_active_wifi_con() {
  nmcli -t -f DEVICE,STATE,CONNECTION dev 2>/dev/null     | awk -F: -v d="${IFACE}" '$1==d && $2=="connected"{sub(/^[^:]*:[^:]*:/,""); print; exit}'     | sed 's/\\:/:/g; s/\\\\/\\/g' || true
}

has_any_active_lan() {
  local cur_con
  cur_con="$(get_active_wifi_con)"
  if [[ -n "${cur_con}" && "${cur_con}" != "${AP_CON_NAME}" && -n "$(get_iface_ip)" ]]; then
    return 0
  fi
  if ip -4 -o addr show scope global 2>/dev/null | grep -vq " ${IFACE} "; then
    return 0
  fi
  return 1
}

scan_networks() {
  rfkill unblock wifi >/dev/null 2>&1 || true
  if has_nm; then
    nmcli radio wifi on >/dev/null 2>&1 || true
    local tmp_scan
    tmp_scan="$(mktemp /tmp/pikiosk-wifi-scan.XXXXXX)"
    trap 'rm -f "${tmp_scan:-}"' RETURN
    timeout 12 nmcli -t -f SSID,SIGNAL,SECURITY,CHAN dev wifi list ifname "${IFACE}" --rescan yes > "${tmp_scan}" 2>/dev/null || true
    if [[ ! -s "${tmp_scan}" ]]; then
      timeout 6 nmcli -t -f SSID,SIGNAL,SECURITY,CHAN dev wifi list ifname "${IFACE}" --rescan no > "${tmp_scan}" 2>/dev/null || true
    fi
    python3 - "${tmp_scan}" <<'PYEOF'
import json, pathlib, re, sys
nets = {}
raw_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
for line in raw_text.splitlines():
    if not line:
        continue
    parts = [p.replace("\\:", ":").replace("\\\\", "\\") for p in re.split(r'(?<!\\):', line)]
    if len(parts) < 3:
        continue
    ssid = parts[0].strip()
    if not ssid:
        continue
    try:
        sig = int(parts[1])
    except ValueError:
        sig = 0
    sec = parts[2].strip() or "OPEN"
    chan = parts[3].strip() if len(parts) > 3 else ""
    if ssid not in nets or sig > nets[ssid]["signal"]:
        nets[ssid] = {"ssid": ssid, "signal": sig, "security": sec, "channel": chan}
print(json.dumps(sorted(nets.values(), key=lambda x: -x["signal"])))
PYEOF
    rm -f "${tmp_scan}"
    trap - RETURN
  else
    echo '[]'
  fi
}

start_rescue_ap() {
  rfkill unblock wifi >/dev/null 2>&1 || true
  if has_nm; then
    nmcli con delete "${AP_CON_NAME}" >/dev/null 2>&1 || true
    nmcli con add type wifi ifname "${IFACE}" con-name "${AP_CON_NAME}" autoconnect no ssid "${AP_SSID}" >/dev/null
    nmcli con modify "${AP_CON_NAME}" 802-11-wireless.mode ap 802-11-wireless.band bg ipv4.method shared ipv4.addresses 192.168.42.1/24 >/dev/null
    nmcli con up "${AP_CON_NAME}" >/dev/null
  else
    systemctl start hostapd dnsmasq || true
  fi
  echo '{"ap_active":true}' > "${STATE_FILE}" 2>/dev/null || true
}

connect_with_rollback() {
  local ssid="$1"
  local password="${2:-}"
  local prev_con=""
  local con_name="${ssid}"
  local err=""

  if ! has_nm; then
    jq -cn '{ok:false,error:"NetworkManager no está activo en este equipo."}'
    return 0
  fi

  rfkill unblock wifi >/dev/null 2>&1 || true
  nmcli radio wifi on >/dev/null 2>&1 || true
  prev_con="$(get_active_wifi_con)"

  # Salir del AP de rescate si estaba activo para liberar la placa Wi-Fi (brcmfmac en Pi 3B+)
  if [[ "${prev_con}" == "${AP_CON_NAME}" ]]; then
    nmcli con down "${AP_CON_NAME}" >/dev/null 2>&1 || true
    sleep 2
    prev_con=""
  fi

  # Borrar perfiles viejos/rotos con el mismo SSID o nombre de conexión (sin tocar el AP de rescate)
  while IFS= read -r meta_line; do
    [[ -z "${meta_line}" ]] && continue
    local existing_uuid existing_name existing_ssid
    existing_uuid="${meta_line%%:*}"
    existing_name="${meta_line#*:}"
    existing_name="$(printf '%s' "${existing_name}" | sed 's/\\:/:/g; s/\\\\/\\/g')"
    [[ "${existing_name}" == "${AP_CON_NAME}" ]] && continue
    existing_ssid="$(nmcli -g 802-11-wireless.ssid con show uuid "${existing_uuid}" 2>/dev/null || true)"
    if [[ "${existing_name}" == "${ssid}" || "${existing_ssid}" == "${ssid}" ]]; then
      nmcli con delete uuid "${existing_uuid}" >/dev/null 2>&1 || true
    fi
  done < <(nmcli -t -f UUID,TYPE,NAME con show 2>/dev/null | awk -F: '$2=="802-11-wireless"{u=$1; sub(/^[^:]*:[^:]*:/,""); print u ":" $0}')

  if ! nmcli con add type wifi ifname "${IFACE}" con-name "${con_name}" ssid "${ssid}" \
       connection.autoconnect yes connection.autoconnect-priority 20 ipv4.method auto >/dev/null 2>&1; then
    con_name="pikiosk-wifi-$(date +%s)"
    nmcli con add type wifi ifname "${IFACE}" con-name "${con_name}" ssid "${ssid}" \
      connection.autoconnect yes connection.autoconnect-priority 20 ipv4.method auto >/dev/null
  fi

  if [[ -n "${password}" ]]; then
    nmcli con modify "${con_name}" 802-11-wireless-security.key-mgmt wpa-psk 802-11-wireless-security.psk "${password}" >/dev/null
  fi

  # Rescan rápido para asegurar que NetworkManager vea el AP en Trixie
  nmcli dev wifi rescan ifname "${IFACE}" >/dev/null 2>&1 || true
  sleep 1

  if ! err="$(nmcli --wait 25 con up "${con_name}" ifname "${IFACE}" 2>&1)"; then
    if echo "${err}" | grep -qiE 'not found|no suitable device|could not find'; then
      nmcli con modify "${con_name}" 802-11-wireless.hidden yes >/dev/null 2>&1 || true
      err="$(nmcli --wait 25 con up "${con_name}" ifname "${IFACE}" 2>&1 || true)"
    fi
    if [[ -n "${password}" ]] && echo "${err}" | grep -qiE 'sae|wpa3|security|secrets|key-mgmt'; then
      nmcli con modify "${con_name}" 802-11-wireless-security.key-mgmt sae 802-11-wireless-security.psk "${password}" >/dev/null 2>&1 || true
      err="$(nmcli --wait 25 con up "${con_name}" ifname "${IFACE}" 2>&1 || true)"
    fi
  fi

  local connected_ok=0
  local ip_now=""
  for _ in $(seq 1 8); do
    local cur_con
    cur_con="$(get_active_wifi_con)"
    ip_now="$(get_iface_ip)"
    if [[ "${cur_con}" == "${con_name}" && -n "${ip_now}" ]]; then
      connected_ok=1
      break
    fi
    sleep 1
  done

  if [[ "${connected_ok}" -eq 1 ]]; then
    rm -f /run/rpi-kiosk-offline-since
    jq -cn --arg ssid "${ssid}" --arg ip "${ip_now}" --arg con "${con_name}" \
      '{ap_active:false,ssid:$ssid,ip:$ip,connection:$con}' > "${STATE_FILE}" 2>/dev/null || true
    jq -cn --arg ssid "${ssid}" --arg ip "${ip_now}" '{ok:true,rollback:false,ssid:$ssid,ip:$ip}'
    return 0
  fi

  # Falló la conexión: borrar perfil defectuoso y restaurar estado previo
  nmcli con delete "${con_name}" >/dev/null 2>&1 || true
  local restored="ninguna"
  if [[ -n "${prev_con}" && "${prev_con}" != "${AP_CON_NAME}" ]]; then
    nmcli con up "${prev_con}" >/dev/null 2>&1 && restored="${prev_con}" || true
  fi
  if [[ "${restored}" == "ninguna" ]] && ! has_any_active_lan; then
    start_rescue_ap
    restored="ap"
  fi
  local clean_err
  clean_err="$(echo "${err}" | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-180)"
  jq -cn --arg restored "${restored}" --arg error "${clean_err:-No se pudo obtener IP en ${ssid}}" \
    '{ok:false,rollback:true,restored:$restored,error:$error}'
  return 0
}

watchdog() {
  # Nunca desconectar una red Wi-Fi configurada o Ethernet activa solo por no tener Internet
  if has_any_active_lan; then
    rm -f /run/rpi-kiosk-offline-since
    return 0
  fi
  if check_connectivity; then
    rm -f /run/rpi-kiosk-offline-since
    return 0
  fi
  local now
  now="$(date +%s)"
  [[ ! -f /run/rpi-kiosk-offline-since ]] && echo "${now}" > /run/rpi-kiosk-offline-since && return 0
  local since
  since="$(cat /run/rpi-kiosk-offline-since)"
  if [[ "$((now - since))" -ge "${AP_TRIGGER_SEC}" ]]; then
    start_rescue_ap
  fi
}

get_wifi_country() {
  local cc=""
  if command -v iw >/dev/null 2>&1; then
    cc="$(iw reg get 2>/dev/null | awk '/country /{sub(/:.*/,"",$2); print $2; exit}' || true)"
  fi
  if [[ -z "${cc}" || "${cc}" == "00" ]] && command -v raspi-config >/dev/null 2>&1; then
    cc="$(raspi-config nonint get_wifi_country 2>/dev/null || true)"
  fi
  echo "${cc:-00}"
}

set_wifi_country() {
  local cc
  cc="$(printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]' | tr -cd 'A-Z' | cut -c1-2)"
  if [[ ! "${cc}" =~ ^[A-Z]{2}$ ]]; then
    jq -cn '{ok:false,error:"Código de país inválido (usa 2 letras ISO, ej: AR, ES, MX, US)."}'
    return 0
  fi
  local ok=false
  if command -v raspi-config >/dev/null 2>&1; then
    raspi-config nonint do_wifi_country "${cc}" >/dev/null 2>&1 && ok=true || true
  fi
  if command -v iw >/dev/null 2>&1; then
    iw reg set "${cc}" >/dev/null 2>&1 && ok=true || true
  fi
  if has_nm; then
    nmcli dev wifi rescan ifname "${IFACE}" >/dev/null 2>&1 || true
  fi
  local current
  current="$(get_wifi_country)"
  jq -cn --argjson ok "${ok}" --arg country "${current}" --arg requested "${cc}"     '{ok:$ok,country:$country,requested:$requested}'
}

wifi_diag() {
  local online="false" cur_ssid="" cur_ip="" cc="" nm_dev="" rfkill_out="" ap_active="false"
  check_connectivity && online="true"
  if has_nm; then
    cur_ssid="$(get_active_wifi_con)"
    nm_dev="$(nmcli -t -f DEVICE,TYPE,STATE,CONNECTION dev 2>/dev/null | tr '\n' ';' || true)"
  fi
  cur_ip="$(get_iface_ip)"
  [[ -z "${cur_ip}" ]] && cur_ip="$(hostname -I | awk '{print $1}' || true)"
  cc="$(get_wifi_country)"
  command -v rfkill >/dev/null 2>&1 && rfkill_out="$(rfkill list wifi 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-180 || true)"
  [[ "${cur_ssid}" == "${AP_CON_NAME}" ]] && ap_active="true"
  jq -cn \
    --arg iface "${IFACE}" \
    --arg ssid "${cur_ssid}" \
    --arg ip "${cur_ip}" \
    --arg country "${cc}" \
    --argjson online "${online}" \
    --argjson ap_active "${ap_active}" \
    --arg nm_devices "${nm_dev}" \
    --arg rfkill "${rfkill_out}" \
    '{iface:$iface,ssid:$ssid,ip:$ip,country:$country,online:$online,ap_active:$ap_active,nm_devices:$nm_devices,rfkill:$rfkill}'
}

case "${1:-status}" in
  scan) scan_networks ;;
  connect) connect_with_rollback "$2" "${3:-}" ;;
  ap-start) start_rescue_ap ;;
  watchdog) watchdog ;;
  country-get)
    jq -cn --arg country "$(get_wifi_country)" '{ok:true,country:$country}'
    ;;
  country-set) set_wifi_country "${2:-}" ;;
  diag) wifi_diag ;;
  status)
    online="false"
    check_connectivity && online="true"
    cur_ssid=""
    if has_nm; then
      cur_ssid="$(get_active_wifi_con)"
    fi
    cur_ip="$(get_iface_ip)"
    [[ -z "${cur_ip}" ]] && cur_ip="$(hostname -I | awk '{print $1}' || true)"
    jq -cn --argjson online "${online}" --arg ip "${cur_ip}" --arg ssid "${cur_ssid}" --arg country "$(get_wifi_country)" '{online:$online,ip:$ip,ssid:$ssid,country:$country}'
    ;;
  *) echo "Uso: $0 {scan|connect <ssid> [pass]|ap-start|watchdog|country-get|country-set <CC>|diag|status}" >&2; exit 1 ;;
esac
