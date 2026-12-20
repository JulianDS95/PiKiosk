#!/usr/bin/env python3
"""Renderiza una tarjeta 1280x720 en PNG con QR e IP (o aviso) para equipos sin Chromium/NEON (Pi 1 / Zero W ARMv6)."""
import os
import sys
from pathlib import Path
import qrcode
from PIL import Image, ImageDraw, ImageFont


def load_font(size: int, bold: bool = False):
    candidates = (
        ["/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", "/usr/share/fonts/truetype/freefont/FreeSansBold.ttf"]
        if bold
        else ["/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/truetype/freefont/FreeSans.ttf"]
    )
    for path in candidates:
        if Path(path).is_file():
            try:
                return ImageFont.truetype(path, size=size)
            except Exception:
                pass
    return ImageFont.load_default()


def save_atomic(img: Image.Image, out_path: str) -> None:
    p = Path(out_path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".tmp.png")
    img.save(tmp, format="PNG")
    os.replace(tmp, p)


def render_pairing(ip: str, url: str, hostname: str, ap_ssid: str, online: str, out_path: str) -> None:
    w, h = 1280, 720
    img = Image.new("RGB", (w, h), "#0f172a")
    draw = ImageDraw.Draw(img)

    # Tarjeta blanca centrada
    margin_x, margin_y = 110, 120
    draw.rounded_rectangle((margin_x, margin_y, w - margin_x, h - margin_y), radius=24, fill="#ffffff")

    # QR real escaneable a la izquierda
    qr = qrcode.QRCode(version=None, error_correction=qrcode.constants.ERROR_CORRECT_M, box_size=10, border=2)
    qr.add_data(url)
    qr.make(fit=True)
    qr_img = qr.make_image(fill_color="#0f172a", back_color="#ffffff").convert("RGB")
    qr_size = 330
    qr_img = qr_img.resize((qr_size, qr_size), Image.NEAREST)
    qx, qy = margin_x + 56, (h - qr_size) // 2
    draw.rounded_rectangle((qx - 12, qy - 12, qx + qr_size + 12, qy + qr_size + 12), radius=14, outline="#e2e8f0", width=3)
    img.paste(qr_img, (qx, qy))

    # Textos a la derecha
    tx = qx + qr_size + 64
    f_eye = load_font(20, bold=True)
    f_title = load_font(36, bold=True)
    f_label = load_font(20, bold=False)
    f_ip = load_font(52, bold=True)
    f_url = load_font(26, bold=True)
    f_hint = load_font(20, bold=False)

    draw.text((tx, 190), f"PIKIOSK · {hostname.upper()}", font=f_eye, fill="#0d6e52")
    draw.text((tx, 226), "Escanea el QR para", font=f_title, fill="#0f172a")
    draw.text((tx, 270), "cargar contenido", font=f_title, fill="#0f172a")
    draw.text((tx, 336), "IP de este equipo", font=f_label, fill="#64748b")
    draw.text((tx, 366), ip, font=f_ip, fill="#0f172a")
    draw.text((tx, 434), url, font=f_url, fill="#0d6e52")
    draw.text((tx, 480), "Abre esa direccion para subir imagenes o videos.", font=f_hint, fill="#475569")
    if online != "true" and ap_ssid:
        draw.text((tx, 520), f"Sin Internet: Wi-Fi temporal {ap_ssid}", font=f_hint, fill="#64748b")

    save_atomic(img, out_path)


def render_info(title: str, subtitle: str, detail: str, out_path: str) -> None:
    w, h = 1280, 720
    img = Image.new("RGB", (w, h), "#0f172a")
    draw = ImageDraw.Draw(img)
    f_eye = load_font(22, bold=True)
    f_title = load_font(40, bold=True)
    f_sub = load_font(24, bold=False)
    f_det = load_font(26, bold=True)
    draw.text((120, 220), "PIKIOSK", font=f_eye, fill="#5eead4")
    draw.text((120, 265), title[:48], font=f_title, fill="#f8fafc")
    draw.text((120, 335), subtitle[:85], font=f_sub, fill="#cbd5e1")
    draw.text((120, 395), detail[:75], font=f_det, fill="#5eead4")
    save_atomic(img, out_path)


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "--pairing" and len(sys.argv) >= 8:
        render_pairing(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7])
    elif mode == "--info" and len(sys.argv) >= 6:
        render_info(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5])
    else:
        print("Uso: render-pairing-png.py --pairing ip url host ap online out.png", file=sys.stderr)
        sys.exit(1)
