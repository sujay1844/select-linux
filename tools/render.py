"""Turn a recording into a GIF: tools/render.py in.json out.gif. Needs pyte and Pillow."""
import json, sys
import pyte
from PIL import Image, ImageDraw, ImageFont

W, H, SIZE = 100, 28, 15
font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", SIZE)
cw, ch = round(font.getlength("M")), SIZE + 5
screen = pyte.Screen(W, H); stream = pyte.Stream(screen)
frames, times = [], []
for t, text in json.load(open(sys.argv[1])):
    stream.feed(text)
    image = Image.new("P", (W * cw + 24, H * ch + 24), 0)
    image.putpalette([24, 26, 33, 214, 219, 230, 122, 200, 160, 90, 96, 110] + [0] * 756)
    draw = ImageDraw.Draw(image);
    for y, row in enumerate(screen.display):
        draw.text((12, 12 + y * ch), row.rstrip(), font=font, fill=2 if row.startswith("postgres=") else 1)
    draw.rectangle((12 + screen.cursor.x * cw, 12 + screen.cursor.y * ch, 12 + (screen.cursor.x + 1) * cw, 12 + (screen.cursor.y + 1) * ch - 3), fill=3)
    if times and t - times[-1] < 0.03: frames[-1] = image
    else: frames.append(image); times.append(t)
gaps = [int((b - a) * 1000) for a, b in zip(times, times[1:])] + [3000]
frames[0].save(sys.argv[2], save_all=True, append_images=frames[1:], duration=gaps, loop=0, optimize=True)
print(len(frames), "frames", sum(gaps) / 1000, "s")
