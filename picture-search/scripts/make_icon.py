"""Generate the 1024x1024 app icon (run once; requires Pillow)."""

from pathlib import Path

from PIL import Image, ImageDraw

SIZE = 1024
OUT = Path(__file__).resolve().parent.parent / "App" / "Assets.xcassets" / "AppIcon.appiconset" / "AppIcon-1024.png"


def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def main():
    top = (59, 130, 246)      # blue
    bottom = (14, 165, 233)   # sky
    img = Image.new("RGB", (SIZE, SIZE))
    draw = ImageDraw.Draw(img)
    for y in range(SIZE):
        draw.line([(0, y), (SIZE, y)], fill=lerp(top, bottom, y / SIZE))

    # Photo card
    card = (212, 252, 212, 724)
    draw.rounded_rectangle(card, radius=48, fill=(255, 255, 255))
    inner = (252, 292, 772, 612)
    draw.rounded_rectangle(inner, radius=28, fill=(219, 234, 254))
    # Mountains
    draw.polygon([(252, 612), (412, 420), (522, 540), (612, 452), (772, 612)], fill=(37, 99, 235))
    draw.polygon([(252, 612), (352, 492), (452, 612)], fill=(96, 165, 250))
    # Sun
    draw.ellipse((664, 326, 728, 390), fill=(250, 204, 21))
    # Upload arrow
    arrow_color = (30, 64, 175)
    draw.rounded_rectangle((492, 176, 532, 360), radius=18, fill=arrow_color)
    draw.polygon([(512, 92), (632, 232), (392, 232)], fill=arrow_color)
    # Small footer bar
    draw.rounded_rectangle((292, 660, 692, 680), radius=10, fill=(191, 219, 254))

    img.save(OUT, "PNG")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
