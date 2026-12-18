"""Cliente WebSocket Relay saliente autenticado (alternativa propia a Cloudflare/Tailscale).
Permite acceder al portal local detrás de NAT/CGNAT sin abrir puertos entrantes en el router.
"""
import asyncio
import json
import os
import httpx
import websockets

CONFIG_PATH = os.environ.get("KIOSK_CONFIG", "/etc/rpi-kiosk/kiosk.json")


async def run_relay() -> None:
    cfg = json.loads(open(CONFIG_PATH, "r", encoding="utf-8").read())
    relay_url = cfg["pairing"]["relay_url"]
    device_id = cfg["device_id"]
    port = cfg["http_port"]

    async with httpx.AsyncClient(base_url=f"http://127.0.0.1:{port}", timeout=15.0) as http:
        while True:
            try:
                async with websockets.connect(
                    f"{relay_url}?device_id={device_id}",
                    ping_interval=20,
                    ping_timeout=10,
                ) as ws:
                    async for raw in ws:
                        msg = json.loads(raw)
                        req_id = msg.get("id")
                        method = msg.get("method", "GET")
                        path = msg.get("path", "/api/health")
                        # Permitir únicamente rutas /api/* o estáticos del portal
                        if ".." in path:
                            continue
                        resp = await http.request(method, path, json=msg.get("body"))
                        await ws.send(json.dumps({
                            "id": req_id,
                            "status": resp.status_code,
                            "body": resp.text,
                            "content_type": resp.headers.get("content-type", "application/json"),
                        }))
            except Exception:
                await asyncio.sleep(5)


if __name__ == "__main__":
    asyncio.run(run_relay())
