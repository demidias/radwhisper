#!/usr/bin/env python3
"""Génère Resources/AppIcon.icns (et AppIcon.png 1024 px) pour RadWhisper.

Dessin : carré arrondi façon macOS, dégradé bleu nuit → bleu sarcelle,
micro blanc entouré d'ondes, dans un anneau évoquant le statif d'un scanner.

    python3 scripts/make-icon.py     # nécessite Pillow
"""
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "Resources"
S = 4                      # sur-échantillonnage pour l'anti-crénelage
N = 1024 * S


def lerp(a, b, t):
    return tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def gradient(size, top, bottom):
    img = Image.new("RGB", (size, size))
    d = ImageDraw.Draw(img)
    for y in range(size):
        d.line([(0, y), (size, y)], fill=lerp(top, bottom, y / (size - 1)))
    return img


def main():
    # Gabarit d'icône macOS : 824 px de corps dans 1024, coins ≈ 185 px.
    margin, radius = 100 * S, 185 * S
    body = (margin, margin, N - margin, N - margin)

    mask = Image.new("L", (N, N), 0)
    ImageDraw.Draw(mask).rounded_rectangle(body, radius, fill=255)

    canvas = Image.new("RGBA", (N, N), (0, 0, 0, 0))

    # Ombre portée douce
    shadow = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        (margin, margin + 14 * S, N - margin, N - margin + 14 * S), radius,
        fill=(0, 0, 0, 110))
    shadow = shadow.filter(ImageFilter.GaussianBlur(18 * S))
    canvas.alpha_composite(shadow)

    bg = gradient(N, (16, 36, 78), (12, 128, 150)).convert("RGBA")
    # Halo central
    glow = Image.new("L", (N, N), 0)
    ImageDraw.Draw(glow).ellipse((N * 0.15, N * 0.15, N * 0.85, N * 0.85), fill=90)
    glow = glow.filter(ImageFilter.GaussianBlur(90 * S))
    bg = Image.composite(Image.new("RGBA", (N, N), (40, 170, 190, 255)), bg, glow)
    body_img = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    body_img.paste(bg, (0, 0), mask)
    canvas.alpha_composite(body_img)

    fg = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    d = ImageDraw.Draw(fg)
    cx, cy = N // 2, int(N * 0.5)
    white = (255, 255, 255, 255)
    soft = (190, 240, 245, 255)

    # Anneau « statif de scanner » autour du micro
    r = 340 * S
    d.ellipse((cx - r, cy - r, cx + r, cy + r), outline=(255, 255, 255, 45), width=34 * S)
    r = 300 * S
    d.ellipse((cx - r, cy - r, cx + r, cy + r), outline=(255, 255, 255, 70), width=4 * S)

    # Ondes sonores de part et d'autre
    for r, alpha in ((205, 255), (265, 170)):
        r *= S
        for start, end in ((-38, 38), (142, 218)):
            d.arc((cx - r, cy - r, cx + r, cy + r), start, end,
                  fill=soft[:3] + (alpha,), width=22 * S)

    # Capsule du micro
    mw, mh = 128 * S, 250 * S
    d.rounded_rectangle((cx - mw // 2, cy - mh // 2 - 30 * S,
                         cx + mw // 2, cy + mh // 2 - 30 * S), mw // 2, fill=white)
    # Grille du micro (fines lignes sur la capsule)
    for i in range(3):
        y = cy - 110 * S + i * 40 * S
        d.line((cx - 36 * S, y, cx + 36 * S, y), fill=(12, 100, 130, 255), width=12 * S)
    # Étrier
    r = 120 * S
    d.arc((cx - r, cy - r - 20 * S, cx + r, cy + r - 20 * S), 20, 160, fill=white, width=24 * S)
    # Pied
    d.line((cx, cy + 100 * S, cx, cy + 185 * S), fill=white, width=24 * S)
    d.rounded_rectangle((cx - 85 * S, cy + 175 * S, cx + 85 * S, cy + 199 * S), 12 * S, fill=white)

    # Le décor reste dans le corps de l'icône
    fg.putalpha(ImageChops.multiply(fg.getchannel("A"), mask))
    canvas.alpha_composite(fg)

    icon = canvas.resize((1024, 1024), Image.LANCZOS)
    OUT.mkdir(exist_ok=True)
    icon.save(OUT / "AppIcon.png")
    icon.save(OUT / "AppIcon.icns",
              sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)])
    print("✓", OUT / "AppIcon.icns")


if __name__ == "__main__":
    main()
