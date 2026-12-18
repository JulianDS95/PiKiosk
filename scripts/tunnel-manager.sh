#!/usr/bin/env bash
# Levanta un túnel saliente cifrado (sin abrir puertos entrantes en el router).
# Soporta: cloudflare_quick, cloudflare_named, tailscale, ws_relay, local_only.
set -euo pipefail

CONFIG="${KIOSK_CONFIG:-/etc/rpi-kiosk/kiosk.json}"
STATE_FILE="/var/lib/rpi-kiosk/state/tunnel.json"
MODE="$(jq -r '.pairing.tunnel_mode // "cloudflare_quick"' "${CONFIG}")"
PORT="$(jq -r '.http_port // 8080' "${CONFIG}")"
CF_HOST="$(jq -r '.pairing.cloudflare_hostname // ""' "${CONFIG}")"

write_state() {
  local url="$1" status="$2" mode="$3"
  local tmp="${STATE_FILE}.tmp"
  jq -n --arg url "${url}" --arg status "${status}" --arg mode "${mode}" \
    --arg updated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{public_url:$url, status:$status, mode:$mode, updated_at:$updated}' > "${tmp}"
  mv "${tmp}" "${STATE_FILE}"
}

run_tunnel() {
  case "${MODE}" in
    cloudflare_quick)
      if ! command -v cloudflared >/dev/null 2>&1; then
        write_state "" "missing_binary" "${MODE}"
        sleep 30; exit 0
      fi
      write_state "" "connecting" "${MODE}"
      cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${PORT}" 2>&1 | while read -r line; do
        if [[ "${line}" =~ (https://[a-z0-9-]+\.trycloudflare\.com) ]]; then
          write_state "${BASH_REMATCH[1]}" "online" "${MODE}"
        fi
      done
      ;;
    cloudflare_named)
      write_state "https://${CF_HOST}" "online" "${MODE}"
      exec cloudflared tunnel --no-autoupdate run
      ;;
    tailscale)
      if command -v tailscale >/dev/null 2>&1; then
        TS_URL="$(tailscale funnel --bg "${PORT}" 2>/dev/null || true)"
        TS_IP="$(tailscale ip -4 2>/dev/null || echo '')"
        write_state "${TS_IP:+http://${TS_IP}:${PORT}}" "online" "${MODE}"
        sleep infinity
      else
        write_state "" "missing_binary" "${MODE}"
        sleep 30
      fi
      ;;
    ws_relay)
      write_state "" "relay_managed_by_backend" "${MODE}"
      exec /opt/rpi-kiosk/venv/bin/python /opt/rpi-kiosk/backend/relay_client.py
      ;;
    local_only|*)
      write_state "" "local_only" "${MODE}"
      sleep infinity
      ;;
  esac
}

case "${1:-run}" in
  run) run_tunnel ;;
  status) [[ -f "${STATE_FILE}" ]] && cat "${STATE_FILE}" || echo '{"status":"stopped","public_url":""}' ;;
  *) echo "Uso: $0 {run|status}" >&2; exit 1 ;;
esac
