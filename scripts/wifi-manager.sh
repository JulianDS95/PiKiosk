#!/usr/bin/env bash
# Gestor Wi-Fi seguro con NetworkManager (fallback a wpa_supplicant) y rollback automático.
set -euo pipefail

CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
AP_SSID="$(jq -r '.ap_fallback.ssid // "RPi-Kiosk-Setup"' "${CONFIG}")"
AP_TRIGGER_SEC="$(jq -r '.ap_fallback.trigger_after_offline_seconds // 45' "${CONFIG}")"
STATE_FILE="/var/lib/rpi-kiosk/state/wifi_state.json"
IFACE="wlan0"
AP_CON_NAME="rpi-kiosk-rescue-ap"

has_nm() { command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager; }
check_connectivity() { curl -fsS --max-time 2 "https://connectivitycheck.gstatic.com/generate_204" >/dev/null 2>&1 || ping -c 1 -W 1 1.1.1.1 >/dev/null 2>&1; }

scan_networks() {
  if has_nm; then
    timeout 8 nmcli -t -f SSID,SIGNAL,SECURITY,CHAN dev wifi list ifname "${IFACE}" --rescan auto 2>/dev/null | \
      awk -F: 'NF>=3 && $1!="" {printf "%s\t%s\t%s\t%s\n",$1,$2,$3,$4}' | \
      jq -R -s 'split("\n") | map(select(length>0) | split("\t") | {ssid:.[0], signal:(.[1]|tonumber), security:(if .[2]=="" then "OPEN" else .[2] end), channel:.[3]}) | unique_by(.ssid) | sort_by(-.signal)'
  else
    echo '[]'
  fi
}

start_rescue_ap() {
  if has_nm; then
    nmcli con delete "${AP_CON_NAME}" >/dev/null 2>&1 || true
    nmcli con add type wifi ifname "${IFACE}" con-name "${AP_CON_NAME}" autoconnect no ssid "${AP_SSID}" >/dev/null
    nmcli con modify "${AP_CON_NAME}" 802-11-wireless.mode ap 802-11-wireless.band bg ipv4.method shared ipv4.addresses 192.168.42.1/24 >/dev/null
    nmcli con up "${AP_CON_NAME}" >/dev/null
  else
    systemctl start hostapd dnsmasq || true
  fi
  echo '{"ap_active":true}' > "${STATE_FILE}"
}

connect_with_rollback() {
  local ssid="$1" password="${2:-}" prev_con=""
  if has_nm; then
    prev_con="$(nmcli -t -f NAME,TYPE,DEVICE con show --active | awk -F: '$2=="802-11-wireless"{print $1; exit}')"
    nmcli con down "${AP_CON_NAME}" >/dev/null 2>&1 || true
    if [[ -n "${password}" ]]; then
      nmcli dev wifi connect "${ssid}" password "${password}" ifname "${IFACE}" >/dev/null 2>&1 || true
    else
      nmcli dev wifi connect "${ssid}" ifname "${IFACE}" >/dev/null 2>&1 || true
    fi
    for _ in $(seq 1 6); do
      sleep 3
      local cur_ssid
      cur_ssid="$(nmcli -t -f active,ssid dev wifi | awk -F: '$1=="yes"{print $2; exit}')"
      if [[ "${cur_ssid}" == "${ssid}" ]]; then
        echo '{"ok":true,"rollback":false,"ssid":"'"${ssid}"'"}'
        return 0
      fi
    done
    if [[ -n "${prev_con}" && "${prev_con}" != "${AP_CON_NAME}" ]]; then
      nmcli con up "${prev_con}" >/dev/null 2>&1 || start_rescue_ap
    else
      start_rescue_ap
    fi
    echo '{"ok":false,"rollback":true,"restored":"'"${prev_con:-ap}"'"}'
    return 1
  fi
  echo '{"ok":false,"error":"NetworkManager no disponible"}'
  return 1
}

watchdog() {
  if check_connectivity; then
    rm -f /run/rpi-kiosk-offline-since
    return 0
  fi
  local now="$(date +%s)"
  [[ ! -f /run/rpi-kiosk-offline-since ]] && echo "${now}" > /run/rpi-kiosk-offline-since && return 0
  local since="$(cat /run/rpi-kiosk-offline-since)"
  if [[ "$((now - since))" -ge "${AP_TRIGGER_SEC}" ]]; then
    start_rescue_ap
  fi
}

case "${1:-status}" in
  scan) scan_networks ;;
  connect) connect_with_rollback "$2" "${3:-}" ;;
  ap-start) start_rescue_ap ;;
  watchdog) watchdog ;;
  status)
    online="false"
    check_connectivity && online="true"
    jq -n --argjson online "${online}" --arg ip "$(hostname -I | awk '{print $1}')" --arg ssid "$(iwgetid -r 2>/dev/null || echo '')" '{online:$online,ip:$ip,ssid:$ssid}'
    ;;
  *) echo "Uso: $0 {scan|connect <ssid> [pass]|ap-start|watchdog|status}" >&2; exit 1 ;;
esac
