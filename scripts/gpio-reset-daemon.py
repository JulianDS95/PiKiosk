#!/usr/bin/env python3
"""Daemon opcional de botón físico GPIO para disparar re-emparejamiento QR (sin almacenar clave)."""
import os
import sys
import time
import urllib.request

GPIO_PIN = int(os.environ.get("KIOSK_GPIO_PIN", "17"))
HOLD_SEC = float(os.environ.get("KIOSK_GPIO_HOLD", "5"))


def main() -> int:
    try:
        import RPi.GPIO as GPIO  # type: ignore
    except Exception:
        print("[gpio-reset] RPi.GPIO no disponible. Saliendo limpiamente.")
        return 0

    GPIO.setmode(GPIO.BCM)
    GPIO.setup(GPIO_PIN, GPIO.IN, pull_up_down=GPIO.PUD_UP)
    pressed_at = None
    try:
        while True:
            if GPIO.input(GPIO_PIN) == GPIO.LOW:
                pressed_at = pressed_at or time.monotonic()
                if time.monotonic() - pressed_at >= HOLD_SEC:
                    print("[gpio-reset] Pulsación larga detectada: reiniciando modo emparejamiento.")
                    os.system("sudo rm -f /var/lib/rpi-kiosk/state/schedule.json && sudo systemctl restart rpi-kiosk-api.service rpi-kiosk-display.service")
                    time.sleep(5)
                    pressed_at = None
            else:
                pressed_at = None
            time.sleep(0.2)
    finally:
        GPIO.cleanup()


if __name__ == "__main__":
    sys.exit(main())
