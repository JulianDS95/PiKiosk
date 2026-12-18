#!/usr/bin/env bash
# Levanta un túnel saliente cifrado (sin abrir puertos entrantes en el router).
set -euo pipefail

CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
STATE_FILE="/var/lib/rpi-kiosk/state/tunnel.json"
MODE="$(jq -r '.pairing.tunnel_mode // "cloudflare_quick"' "${CONFIG}")"
PORT="$(jq -r '.http_port // 8080' "${CONFIG}")"
CF_HOST="$(jq -r '.pairing.cloudflare_hostname // ""' "${CONFIG}")"

write_state() {
  jq -n --arg url "$1" --arg status "$2" --arg mode "$3" --arg updated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{public_url:$url,status:$status,mode:$mode,updated_at:$updated}' > "${STATE_FILE}.tmp"
  mv "${STATE_FILE}.tmp" "${STATE_FILE}"
}

case "${MODE}" in
  cloudflare_quick)
    command -v cloudflared >/dev/null || { write_state "" "missing_binary" "${MODE}"; sleep 30; exit 0; }
    write_state "" "connecting" "${MODE}"
    cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${PORT}" 2>&1 | while read -r line; do
      [[ "${line}" =~ (https://[a-z0-9-]+\.trycloudflare\.com) ]] && write_state "${BASH_REMATCH[1]}" "online" "${MODE}"
    done
    ;;
  cloudflare_named)
    write_state "https://${CF_HOST}" "online" "${MODE}"
    exec cloudflared tunnel --no-autoupdate run
    ;;
  tailscale)
    TS_IP="$(tailscale ip -4 2>/dev/null || echo '')"
    write_state "${TS_IP:+http://${TS_IP}:${PORT}}" "online" "${MODE}"
    sleep infinity
    ;;
  ws_relay)
    exec /opt/rpi-kiosk/venv/bin/python /opt/rpi-kiosk/backend/relay_client.py
    ;;
  *)
    write_state "" "local_only" "${MODE}"
    sleep infinity
    ;;
esac
