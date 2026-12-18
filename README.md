# rpi-kiosk-offline — Cartelería Digital Offline-First para Raspberry Pi

Solución completa, idempotente y lista para producción en **Raspberry Pi 2, 3 (B, B+, A+, Zero 2 W), 4 y 5** sobre **Raspberry Pi OS** (`armhf` 32-bit y `aarch64` 64-bit, **X11** y **Wayland/labwc**).

## Arquitectura y flujo QR / túnel / caché / agenda

```text
                    [ Teléfono móvil en cualquier red (4G/5G/Wi-Fi externo) ]
                                            |
                                            | Escanea QR (HTTPS + token efímero)
                                            v
                    +-----------------------------------------------+
                    |  Túnel saliente TLS (sin puertos entrantes)   |
                    |  Cloudflare Tunnel / Tailscale / WS Relay     |
                    +-----------------------+-----------------------+
                                            |
                                            | Proxy inverso localhost:8080
                                            v
+---------------------------------------------------------------------------------+
| Raspberry Pi (Usuario sin privilegios: kiosk · systemd + Watchdog)              |
|                                                                                 |
|  [backend/main.py] <---> [wifi-manager.sh (nmcli + rollback / AP fallback)]    |
|    |         |                                                                  |
|    |         +----------> [backend/cache_engine.py] (SHA-256 + LRU + ZIP HTML)  |
|    |         +----------> [backend/scheduler.py] (UTC/TZ + prioridades + NTP)   |
|    v                                                                            |
|  /var/lib/rpi-kiosk/ (writes atómicos: temp + flush + fsync + os.replace)       |
|    |                                                                            |
|  [scripts/kiosk-launcher.sh] <-- [scripts/detect-hw.sh] (Pi 2/3/Z2W/4/5)       |
|    |--> Si primer arranque / reset: frontend/kiosk-screen.html (QR híbrido)     |
|    |--> Video local/cacheado: mpv (DRM/KMS / Wayland / X11 con hwdec adaptado)  |
|    |--> HTML estático / URL web: Chromium --kiosk --ozone-platform-hint=auto    |
|    |--> Fallback sin red: última escena cacheada o pantalla de respaldo local   |
+---------------------------------------------------------------------------------+
                                            ^
                                            | Si NO hay Internet tras 45s
                    +-----------------------+-----------------------+
                    |  AP Wi-Fi temporal: RPi-Kiosk-Setup             |
                    |  http://192.168.42.1:8080 (Portal cautivo)       |
                    +-----------------------------------------------+
```

## Estructura del proyecto

```text
rpi-kiosk-offline/
├── README.md
├── install.sh
├── config/
│   ├── kiosk.example.json
│   ├── hardening/
│   │   ├── 99-rpi-kiosk-sysctl.conf
│   │   ├── journald-kiosk.conf
│   │   ├── hostapd-setup.conf
│   │   └── dnsmasq-setup.conf
│   └── systemd/
│       ├── rpi-kiosk-api.service
│       ├── rpi-kiosk-display.service
│       ├── rpi-kiosk-tunnel.service
│       ├── rpi-kiosk-ap-watchdog.service
│       └── rpi-kiosk-ap-watchdog.timer
├── scripts/
│   ├── detect-hw.sh
│   ├── kiosk-launcher.sh
│   ├── wifi-manager.sh
│   ├── tunnel-manager.sh
│   ├── gpio-reset-daemon.py
│   └── healthcheck-rollback.sh
├── backend/
│   ├── requirements.txt
│   ├── models.py
│   ├── storage.py
│   ├── cache_engine.py
│   ├── scheduler.py
│   ├── relay_client.py
│   └── main.py
└── frontend/
    ├── index.html
    ├── styles.css
    ├── app.js
    └── kiosk-screen.html
```

## Instalación rápida (idempotente)

```bash
chmod +x install.sh scripts/*.sh scripts/gpio-reset-daemon.py
sudo ./install.sh --config config/kiosk.example.json
```

Puedes ejecutar `install.sh` varias veces sin romper la configuración previa; crea respaldo en `/var/backups/rpi-kiosk/` antes de sobrescribir archivos críticos.

## Guía de prueba y rollback (SSH / TTY)

1. **Verificar estado general y temperatura/throttling:**
   ```bash
   sudo /opt/rpi-kiosk/scripts/healthcheck-rollback.sh status
   ```
2. **Probar pérdida de red (modo offline-first):**
   ```bash
   sudo nmcli networking off
   # La pantalla debe seguir reproduciendo ítems cacheados y pasar al AP temporal si se solicita emparejamiento.
   sudo nmcli networking on
   ```
3. **Forzar pantalla QR de emparejamiento desde SSH:**
   ```bash
   curl -X POST "http://127.0.0.1:8080/api/pairing/reset" \
     -H "Content-Type: application/json" -d '{"pin":"482910"}'
   ```
4. **Salir temporalmente a TTY para mantenimiento local:**
   Pulsa `Ctrl+Alt+F2`, inicia sesión y ejecuta:
   ```bash
   sudo systemctl stop rpi-kiosk-display.service
   ```
5. **Rollback a la configuración/agenda anterior:**
   ```bash
   sudo /opt/rpi-kiosk/scripts/healthcheck-rollback.sh rollback
   ```
6. **Desinstalación limpia:**
   ```bash
   sudo ./install.sh --uninstall
   ```

## Limitaciones reales documentadas

- **DRM / Widevine:** Contenidos con protección anticopia (Netflix, Prime, Disney+, etc.) requieren CDM propietario y soporte HDCP; en `armhf` o sin binarios autorizados no funcionan o saturan CPU. Usar video libre (MP4 H.264/HEVC, WebM, HLS sin DRM).
- **Cabeceras `X-Frame-Options` / CSP:** Sitios externos que prohíben ser embebidos deben abrirse como ventana nativa de Chromium kiosco (no en `<iframe>`) y no son aptos para caché offline completa.
- **Túneles gratuitos:** Cloudflare Quick Tunnel entrega URLs aleatorias `trycloudflare.com` sin SLA fijo. Para flotas permanentes usar Cloudflare Named Tunnel, Tailscale o `backend/relay_client.py` con servidor propio.
- **Memoria en Pi 2 / Pi 3 A+ / Zero 2 W:** Con 512 MB–1 GB de RAM, evitar SPAs web pesadas. El detector selecciona `mpv` sobre DRM/KMS con perfil conservador (720p/1080p H.264 <= 4 Mbps).
- **Reloj sin batería RTC:** Pi 2/3/4/Zero 2 W arrancan con `fake-hwclock` si no hay red. El motor `scheduler.py` activa un *drift guard* para no caducar agendas por fecha inválida y reproducir la Agenda Base hasta sincronizar NTP.
- **Desgaste microSD:** `journald` se limita a 64 MB y las cachés volátiles van a `tmpfs`. Se recomienda tarjeta microSD Industrial / High Endurance.
