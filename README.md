# PiKiosk — Cartelería Digital Offline-First para Raspberry Pi

Repositorio: [github.com/JulianDS95/PiKiosk](https://github.com/JulianDS95/PiKiosk)

Solución completa, idempotente y lista para producción en **Raspberry Pi 2, 3 (B, B+, A+, Zero 2 W), 4 y 5** sobre **Raspberry Pi OS** (`armhf` 32-bit y `aarch64` 64-bit, **X11** y **Wayland/labwc**).

## Características principales

- **Acceso local directo:** abre `http://<ip>:8080` desde tu celular en la red local sin bloqueos de usuario/contraseña.
- **Pantalla limpia sin cursor ni pop-ups:** tema de cursor transparente (X11 y Wayland/`labwc`), políticas gestionadas de Chromium que desactivan traducción/idioma, notificaciones, contraseñas y mensajes de restauración.
- **QR híbrido accesible desde cualquier red:** túnel saliente cifrado (Cloudflare Quick/Named, Tailscale o relay WebSocket propio) sin abrir puertos entrantes + AP Wi-Fi temporal `RPi-Kiosk-Setup` si no hay Internet.
- **Wi-Fi inline con ver/ocultar contraseña y rollback automático:** al tocar una red se despliega la contraseña en esa misma tarjeta con botón *Ver / Ocultar*.
- **Control de reproducción y páginas web:** Anterior, Pausar/Reanudar, Siguiente, Audio/Silencio, Recargar, modo URL directa y **detección automática de `X-Frame-Options` / CSP** para abrir en Chromium nativo cuando el sitio bloquea `iframe`.
- **Subida directa de archivos locales (drag & drop):** MP4, WebM, JPG, PNG, WebP, MP3 y paquetes HTML `.zip` verificados con SHA-256 sin CDN externo.
- **Programación visual completa y widgets offline:** reloj/fecha, placa de aviso urgente editable y tabla de menú/tarifas.
- **Pantalla, salud embebida y flota:** rotación (`0°/90°/180°/270°`), HDMI-CEC con horario de encendido/apagado, captura HDMI en vivo, temperatura/throttling/RAM/disco, reinicio semanal programado, exportación/importación de flota y actualización OTA con rollback automático.

## Instalación rápida desde GitHub (idempotente)

```bash
git clone https://github.com/JulianDS95/PiKiosk.git
cd PiKiosk
chmod +x install.sh scripts/*.sh scripts/*.py
sudo ./install.sh --config config/kiosk.example.json
sudo reboot
```

## Prueba, diagnóstico y rollback por SSH/TTY

- Estado y temperatura/throttling: `sudo /opt/rpi-kiosk/scripts/healthcheck-rollback.sh status`
- Logs de arranque de pantalla: `journalctl -u rpi-kiosk-display.service -n 40 --no-pager`
- Rollback de configuración/agenda: `sudo /opt/rpi-kiosk/scripts/healthcheck-rollback.sh rollback`
- Actualización OTA manual: `sudo /opt/rpi-kiosk/scripts/ota-update.sh update`
- Desinstalación limpia: `sudo ./install.sh --uninstall`

## Limitaciones reales documentadas

- **DRM / Widevine:** streams protegidos (Netflix, Prime, Disney+) requieren CDM propietario y soporte HDCP. Usar video libre (MP4 H.264/HEVC, WebM, HLS sin DRM).
- **Cabeceras `X-Frame-Options` / CSP:** se detectan automáticamente con `POST /api/url/probe` para lanzar en Chromium kiosco nativo en vez de `iframe`.
- **Túneles gratuitos:** Cloudflare Quick Tunnel entrega URLs aleatorias `trycloudflare.com` sin SLA fijo. Para producción usar Cloudflare Named Tunnel, Tailscale o `backend/relay_client.py`.
- **Memoria en Pi 2 / Pi 3 A+ / Zero 2 W:** con 512 MB–1 GB RAM, usar modo `native_mpv` con H.264 <= 4 Mbps.
- **Reloj sin batería RTC:** `scheduler.py` aplica *drift guard* hasta sincronizar NTP.
- **Desgaste microSD:** `journald` acotado en RAM y cachés de navegador en `tmpfs`.
