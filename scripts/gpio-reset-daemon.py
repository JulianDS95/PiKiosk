#!/usr/bin/env python3
"""Daemon opcional de botón físico GPIO para disparar re-emparejamiento QR / reset."""
import json
import os
import sys
import time
import urllib.request

CONFIG_PATH = os.environ.get("KIOSK_CONFIG", "/etc/rpi-kiosk/kiosk.json")


def load_cfg():
    with open(CONFIG_PATH, "r", encoding="utf-8") as fh:
        return json.load(fh)


def trigger_reset(port: int, pin_code: str):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/api/pairing/reset",
        data=json.dumps({"pin": pin_code, "source": "gpio"}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        print(f"[gpio-reset] HTTP {resp.status}")


def main():
    try:
        import RPi.GPIO as GPIO  # type: ignore
    except Exception:
        print("[gpio-reset] Librería GPIO no disponible en esta placa. Saliendo limpiamente.")
        return 0

    cfg = load_cfg()
    gpio_pin = int(cfg.get("pairing", {}).get("gpio_reset_pin", 17))
    hold_sec = float(cfg.get("pairing", {}).get("gpio_hold_seconds", 5))
    http_port = int(cfg.get("http_port", 8080))
    pin_code = str(cfg.get("pairing", {}).get("reset_pin_default_note", "482910"))

    GPIO.setmode(GPIO.BCM)
    GPIO.setup(gpio_pin, GPIO.IN, pull_up_down=GPIO.PUD_UP)
    pressed_at = None

    try:
        while True:
            if GPIO.input(gpio_pin) == GPIO.LOW:
                if pressed_at is None:
                    pressed_at = time.monotonic()
                elif (time.monotonic() - pressed_at) >= hold_sec:
                    trigger_reset(http_port, pin_code)
                    time.sleep(5)
                    pressed_at = None
            else:
                pressed_at = None
            time.sleep(0.2)
    finally:
        GPIO.cleanup()


if __name__ == "__main__":
    sys.exit(main())
