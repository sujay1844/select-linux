"""Turn a film into a video: tools/movie.py film.json out.mp4 font.ttf. Needs pyte, Pillow and ffmpeg."""
import json, subprocess, sys
import pyte
from PIL import Image, ImageColor, ImageDraw, ImageFont

FPS, SIZE = 30, (1920, 1080)
BACK, PANE, BAR, TEXT, DIM, GREEN = "#0c0e13", "#171a21", "#222630", "#d6dbe6", "#7d8596", "#7ac8a0"
COLOURS = dict(default=TEXT, black="#3b4252", red="#e06c75", green=GREEN, brown="#e5c07b", blue="#61afef", magenta="#c678dd", cyan="#56b6c2", white=TEXT)


def face(size, weight=400):
    font = ImageFont.truetype(sys.argv[3], size)
    font.set_variation_by_axes([weight])
    return font


film = json.load(open(sys.argv[1]))
(W, H), events = film["size"], film["events"]
plain, bold, caption, title = face(27), face(27, 700), face(42, 600), face(84, 700)
cw, ch = 16, 32
left, top = (SIZE[0] - W * cw) // 2, 212
screen = pyte.Screen(W, H); stream = pyte.Stream(screen)


def mix(a, b, amount): return tuple(round(x + (y - x) * amount) for x, y in zip(ImageColor.getrgb(a), ImageColor.getrgb(b)))


def put(image): ffmpeg.stdin.write(image.tobytes())


def fade(a, b, seconds):
    for i in range(1, round(seconds * FPS) + 1): put(Image.blend(a, b, i / round(seconds * FPS)))


def announce(words, before, after):
    """Show a caption in the centre, then move it to the top and fade the terminal in."""
    size = min(64, 1700 / (0.6 * len(words))); font = face(size, 600)
    width, small = font.getlength(words), 42 / size
    text = Image.new("L", SIZE); ImageDraw.Draw(text).text((SIZE[0] / 2, SIZE[1] / 2), words, font=font, fill=255, anchor="mm")
    blank, white = Image.new("RGB", SIZE, BACK), Image.new("RGB", SIZE, "white")
    centre = Image.composite(white, blank, text)
    fade(before, blank, 0.25); fade(blank, centre, 0.35)
    for _ in range(round(max(0.8, len(words) / 40) * FPS)): put(centre)
    for i in range(1, 19):
        k = i / 18; k = k * k * (3 - 2 * k)
        scale, x, y = 1 + (small - 1) * k, SIZE[0] / 2 + (left + width * small / 2 - SIZE[0] / 2) * k, SIZE[1] / 2 + (82 - SIZE[1] / 2) * k
        moved = text.transform(SIZE, Image.AFFINE, (1 / scale, 0, SIZE[0] / 2 - x / scale, 0, 1 / scale, SIZE[1] / 2 - y / scale), Image.BICUBIC)
        landed = Image.composite(white, blank, moved); put(landed)
    fade(landed, after, 0.3)


def card(lines):
    image = Image.new("RGB", SIZE, BACK); draw = ImageDraw.Draw(image)
    for y, text, font, fill in lines: draw.text((SIZE[0] // 2, y), text, font=font, fill=fill, anchor="mm")
    return image


def shot(words, old="", new=1):
    """The terminal, under a caption that has faded from the old words to the new by some amount."""
    image = Image.new("RGB", SIZE, BACK); draw = ImageDraw.Draw(image)
    text, seen = (old, 1 - 2 * new) if new < 0.5 else (words, 2 * new - 1)
    draw.text((left, 82), text, font=caption, fill=mix(BACK, "#ffffff", seen), anchor="lm")
    draw.rounded_rectangle((left - 24, top - 58, left + W * cw + 24, top + H * ch + 18), 14, PANE)
    draw.rounded_rectangle((left - 24, top - 58, left + W * cw + 24, top - 18), 14, BAR, corners=(True, True, False, False))
    for i, c in enumerate(("#ff5f57", "#febc2e", "#28c840")): draw.ellipse((left - 6 + i * 24, top - 45, left + 8 + i * 24, top - 31), fill=c)
    for y in range(H):
        for x in range(W):
            c = screen.buffer[y][x]; fg, bg = COLOURS.get(c.fg, TEXT), PANE if c.bg == "default" else COLOURS.get(c.bg, PANE)
            here = (x, y) == (screen.cursor.x, screen.cursor.y) and not screen.cursor.hidden
            if c.reverse != here: fg, bg = bg, fg
            if bg != PANE: draw.rectangle((left + x * cw, top + y * ch, left + (x + 1) * cw - 1, top + (y + 1) * ch - 1), fill=bg)
            if c.data != " ": draw.text((left + x * cw, top + y * ch - 2), c.data, font=bold if c.bold else plain, fill=fg)
    return image


opening = card([(470, "SELECT * FROM linux;", title, GREEN), (590, "Linux, booted inside PostgreSQL. In SQL.", caption, TEXT), (680, "Real time. Nothing is sped up.", face(30), DIM)])
closing = card([(420, "SELECT * FROM linux;", title, GREEN), (540, "github.com/sujay1844/select-linux", caption, TEXT), (650, "One SQL file. PostgreSQL 14 or newer. No extensions.", face(30), DIM)])
ffmpeg = subprocess.Popen(["ffmpeg", "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", "%dx%d" % SIZE, "-r", str(FPS), "-i", "-",
                           "-c:v", "libx264", "-crf", "18", "-preset", "medium", "-tune", "animation", "-pix_fmt", "yuv420p", "-movflags", "+faststart", sys.argv[2]], stdin=subprocess.PIPE)
for _ in range(3 * FPS): put(opening)
words, old, noted, picture, stale, clock, i = "", "", -9, opening, False, 0, 0
while clock < film["end"]:
    while i < len(events) and events[i][0] <= clock:
        _, kind, text = events[i]; i += 1
        if kind == "out": stream.feed(text)
        elif kind == "note": words, old, noted = text, words, clock
        else:
            while events[i][1] != "ready": stream.feed(events[i][2]); i += 1
            words, old, clock = text, "", events[i][0]; i += 1
            after = shot(words); announce(words, picture, after); picture = after
        stale = kind != "scene"
    new = min(1, (clock - noted) / 0.6)
    if stale or new < 1: picture = shot(words, old, new)
    stale = new < 1
    put(picture); clock += 1 / FPS
fade(picture, closing, 0.5)
for _ in range(5 * FPS): put(closing)
ffmpeg.stdin.close()
sys.exit(ffmpeg.wait())
