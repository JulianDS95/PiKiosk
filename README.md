# PiKiosk — Cartelería Digital Offline-First para Raspberry Pi

Repositorio: [github.com/JulianDS95/PiKiosk](https://github.com/JulianDS95/PiKiosk)

Solución completa, idempotente y lista para producción en **Raspberry Pi 2, 3 (B, B+, A+, Zero 2 W), 4 y 5** sobre **Raspberry Pi OS** (`armhf` 32-bit y `aarch64` 64-bit, **X11** y **Wayland/labwc**).

## Características principales

- **Auto-arranque real al encender:** levanta API, pantalla kiosco y actualizador automático sin ciclos de systemd.
- **Pantalla QR + IP al inicio:** mientras no haya contenido cargado, muestra la IP local y un código QR offline para entrar desde el celular y configurar todo.
- **Acceso local directo:** abre `http://<ip>:8080` en tu red local sin trabas de usuario/contraseña.
- **Pantalla limpia sin cursor ni pop-ups:** tema de cursor transparente multi-tamaño (`16/24/32/48`) para X11, Wayland/`labwc`, GTK3 y Chromium (más cursor PNG 1×1 transparente por CSS) y políticas que bloquean traducción, notificaciones y mensajes del navegador.
- **Loop sin pantallazos negros:** usa **`mpv` nativo automático** cuando la lista activa tiene solo videos locales (menor RAM, cursor oculto y 0 frames negros) y **puente de congelado en `<canvas>`** en Chromium cuando hay mezcla con imágenes o widgets.
- **Optimización automática de videos (`ffmpeg`):** al subir un video se convierte en segundo plano a H.264 `yuv420p` + `faststart` ajustado al hardware (720p en ≤1 GB RAM, 1080p en modelos mayores).
- **Links web continuos (sin duración):** al cargar una URL o reproducir un link guardado queda fijo de forma continua hasta cambiarlo, detectando `X-Frame-Options`/CSP para usar Chromium nativo si hace falta y recargándose solo cuando vuelve Internet.
- **Actualización automática remota (Auto-OTA):** revisa GitHub cada **10 minutos**, sincroniza archivos y dependencias, limpia la caché, reinicia servicios, avisa en el portal si cambió `install.sh` y hace **rollback automático** si falla el healthcheck.
- **Wi-Fi inline y herramientas de sistema:** escaneo/conexión Wi-Fi con *Ver / Ocultar*, país regulatorio, red manual/oculta y rollback, widgets offline (reloj, aviso, menú), rotación (`0°/90°/180°/270°`) verificada con `kanshi`/`wlr-randr` y modo respaldo CSS/`mpv`, HDMI-CEC, captura HDMI, diagnóstico en vivo y clonado de flota.

---

## 1. Primera instalación (desde la terminal de la Raspberry Pi)

Conéctate por SSH (o abre la terminal directamente en la Raspberry Pi) y ejecuta:

```bash
rm -rf ~/PiKiosk
git clone https://github.com/JulianDS95/PiKiosk.git ~/PiKiosk
cd ~/PiKiosk
sudo bash install.sh
sudo reboot
```

> **Importante:** `install.sh` está en la **raíz** de `~/PiKiosk`, no dentro de `scripts/`. El reinicio final (`sudo reboot`) permite que Wayland/`labwc` cargue el cursor invisible y confirma que todo arranca solo al encender.

### Verificar que todo quedó activo (después de reiniciar)

```bash
systemctl status rpi-kiosk-api.service rpi-kiosk-display.service rpi-kiosk-ota.timer --no-pager
```

Deben quedar `active (running)` (`api` y `display`) y `active (waiting)` (`ota.timer`).

### Cargar tu primer contenido

1. En la pantalla HDMI aparecerán el **código QR** y la **IP** del equipo.
2. Escanea el QR o abre `http://<ip-de-la-pi>:8080` (o `http://rpi-kiosk.local:8080`) desde tu celular o navegador.
3. En **Agenda**, sube imágenes o videos (se optimizan solos con Pillow / `ffmpeg` y comienzan en loop automáticamente).
4. En **Control**, pega una URL para reproducir una página web en modo continuo (sin límite de duración).

---

## 2. Cómo actualizar (remota o manual)

Una vez que la nueva versión esté subida a [github.com/JulianDS95/PiKiosk](https://github.com/JulianDS95/PiKiosk):

### Opción A — Automática remota (sin hacer nada)

`rpi-kiosk-ota.timer` revisa GitHub cada **10 minutos** mediante `rpi-kiosk-ota.service`, baja el nuevo commit, sincroniza archivos y dependencias, limpia la caché, reinicia los servicios y hace **rollback automático** si la API no responde en 25 s.

### Opción B — Remota al instante desde el portal web

Abre `http://<ip-de-la-pi>:8080` → pestaña **Sistema** → botón **Actualizar ahora**.  
(Lanza `rpi-kiosk-ota.service` fuera del proceso de la API para que el reinicio nunca corte la actualización.)

### Opción C — Manual desde la terminal de la Raspberry Pi

```bash
sudo /opt/rpi-kiosk/scripts/ota-update.sh update
```

Si quieres **forzar** la re-sincronización y reinicio aunque el commit coincida:

```bash
sudo /opt/rpi-kiosk/scripts/ota-update.sh force
```

Para consultar el último estado de actualización:

```bash
sudo /opt/rpi-kiosk/scripts/ota-update.sh status
```

### Si cambió `install.sh` o servicios de sistema

Si en la pestaña **Sistema** aparece el **aviso amarillo** (por nuevos paquetes de `apt`, reglas de `sudoers` o unidades `systemd`), ejecuta en la terminal de la Raspberry Pi:

```bash
rm -rf ~/PiKiosk
git clone https://github.com/JulianDS95/PiKiosk.git ~/PiKiosk
cd ~/PiKiosk
sudo bash install.sh
sudo reboot
```

---

## 3. Desinstalación (parcial, total o sin `~/PiKiosk`)

### Opción A — Desinstalar servicios y autoarranque (conserva archivos, videos y config)

```bash
sudo bash ~/PiKiosk/install.sh --uninstall
```

### Opción B — Desinstalación total (borra TODO rastro de PiKiosk)

Elimina servicios, timers, cron, `sudoers`, autoarranque, regla de rotación en `kanshi`, archivos en `/opt/rpi-kiosk`, `/opt/rpi-kiosk-src`, `/etc/rpi-kiosk`, `/var/lib/rpi-kiosk`, `/var/backups/rpi-kiosk`, `~/PiKiosk`, perfil Wi-Fi `rpi-kiosk-rescue-ap` y usuario `kiosk`:

```bash
sudo bash ~/PiKiosk/install.sh --purge
sudo reboot
```

### Opción C — Borrar todo si ya no tienes la carpeta `~/PiKiosk`

Copia y pega este comando en la terminal de la Raspberry Pi:

```bash
sudo systemctl disable --now rpi-kiosk-display.service rpi-kiosk-api.service rpi-kiosk-tunnel.service rpi-kiosk-ap-watchdog.timer rpi-kiosk-ota.timer rpi-kiosk-ota.service 2>/dev/null || true; sudo rm -f /etc/systemd/system/rpi-kiosk-*.service /etc/systemd/system/rpi-kiosk-*.timer /etc/sysctl.d/99-rpi-kiosk.conf /etc/systemd/journald.conf.d/rpi-kiosk.conf /etc/sudoers.d/rpi-kiosk /etc/cron.d/rpi-kiosk-reboot /etc/lightdm/lightdm.conf.d/99-pikiosk-autologin.conf /home/*/.config/autostart/rpi-kiosk.desktop /run/rpi-kiosk-offline-since; sudo rm -rf /opt/rpi-kiosk /opt/rpi-kiosk-src /etc/rpi-kiosk /var/lib/rpi-kiosk /var/backups/rpi-kiosk ~/PiKiosk /dev/shm/rpi-kiosk-* /tmp/rpi-kiosk-* /usr/share/icons/pikiosk-hidden; sudo nmcli con delete rpi-kiosk-rescue-ap 2>/dev/null || true; sudo sed -i '/# BEGIN PIKIOSK-ROTATION/,/# END PIKIOSK-ROTATION/d' /home/*/.config/kanshi/config 2>/dev/null || true; sudo sed -i '/rpi-kiosk\/scripts\/kiosk-launcher\.sh/d' /home/*/.config/labwc/autostart /home/*/.config/lxsession/LXDE-pi/autostart 2>/dev/null || true; sudo userdel -r kiosk 2>/dev/null || true; sudo groupdel kiosk 2>/dev/null || true; sudo systemctl daemon-reload; sudo reboot
```

### Reinstalación limpia desde cero

```bash
sudo bash ~/PiKiosk/install.sh --purge
git clone https://github.com/JulianDS95/PiKiosk.git ~/PiKiosk
cd ~/PiKiosk && sudo bash install.sh && sudo reboot
```

---

## 4. Subir una nueva versión al repositorio de GitHub (opcional)

Solo cuando generes un `.zip` nuevo y quieras publicarlo en [github.com/JulianDS95/PiKiosk](https://github.com/JulianDS95/PiKiosk) para que la Raspberry Pi lo descargue:

- Descomprímelo y súbelo en GitHub → **Add file → Upload files** → **Commit changes** (los archivos `install.sh`, `backend/`, `frontend/`, `scripts/` y `config/` deben quedar en la **raíz** del repositorio, sin una carpeta extra envolviéndolos).
- Una vez subido, la Raspberry Pi lo instala sola en ~10 minutos (o al instante con `sudo /opt/rpi-kiosk/scripts/ota-update.sh update`).

---

## 5. Diagnóstico y mantenimiento por SSH

- Estado de los servicios principales:
  `systemctl status rpi-kiosk-api.service rpi-kiosk-display.service rpi-kiosk-ota.timer --no-pager`
- Registro de actualizaciones automáticas y manuales OTA:
  `journalctl -u rpi-kiosk-ota.service -n 30 --no-pager`
- Último estado OTA guardado:
  `sudo /opt/rpi-kiosk/scripts/ota-update.sh status`
- Registro de arranque de pantalla (Chromium / `mpv`):
  `journalctl -u rpi-kiosk-display.service -n 40 --no-pager`
- Estado del sistema (temperatura / throttling):
  `sudo /opt/rpi-kiosk/scripts/healthcheck-rollback.sh status`
- Rollback manual de configuración/agenda:
  `sudo /opt/rpi-kiosk/scripts/healthcheck-rollback.sh rollback`
- Si `install.sh` no aparece en `~/PiKiosk/install.sh`, verifica la estructura del repo:
  `find ~/PiKiosk -maxdepth 3 -name "install.sh"`

---

## Limitaciones reales documentadas

- **DRM / Widevine:** streams protegidos (Netflix, Prime, Disney+) requieren CDM propietario y soporte HDCP. Usar video libre (MP4 H.264/HEVC, WebM, HLS sin DRM).
- **Cabeceras `X-Frame-Options` / CSP:** se detectan automáticamente con `POST /api/url/probe` para abrir en Chromium kiosco nativo en vez de `iframe`.
- **Túneles gratuitos:** Cloudflare Quick Tunnel entrega URLs aleatorias `trycloudflare.com` sin SLA fijo. Para producción usar Cloudflare Named Tunnel, Tailscale o `backend/relay_client.py`.
- **Raspberry Pi 1 (Model B+ Rev 1.2) / Pi Zero W (ARMv6 sin NEON):** Debian y Chromium eliminaron el soporte sin NEON, por lo que Chromium muestra el cartel *"The hardware on this system lacks support for NEON SIMD extensions"*. PiKiosk lo detecta automáticamente y usa **modo liviano sin Chromium** (`mpv` + `feh` + QR en PNG + `netsurf-gtk` opcional) para imágenes, videos y emparejamiento QR sin ese error. Las páginas web modernas con JS pesado requieren Pi 2 / Zero 2 W / 3 / 4 / 5.
- **Memoria en Pi 2 / Pi 3 A+ / Zero 2 W / Pi 4 1 GB:** con 512 MB–1 GB RAM, el sistema optimiza los videos a 720p H.264 y activa `mpv` automáticamente cuando la lista contiene solo videos locales.
- **Reloj sin batería RTC:** `scheduler.py` aplica *drift guard* hasta sincronizar NTP (con resultado cacheado en memoria).
- **Desgaste microSD:** `journald` acotado en RAM, cachés de navegador en `tmpfs` y métricas del sistema cacheadas en segundo plano.
