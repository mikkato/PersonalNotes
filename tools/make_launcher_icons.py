# One-shot: regenerate Android launcher icons from the new pixel-art source.
# - background (near-white) -> transparent via corner flood fill
# - adaptive foreground: motif scaled to the 66% safe zone of 1024 canvas
# - legacy mipmap-*: full-bleed motif with padding
# - monochrome: opaque silhouette (adaptive monochrome layer = alpha only)
import sys
from PIL import Image, ImageDraw, ImageFilter

SRC = sys.argv[1]
RES = "android/app/src/main/res"

im = Image.open(SRC).convert("RGBA")

# --- flood fill near-white background -> transparent (BFS from corners) ---
px = im.load()
w, h = im.size
seen = [[False] * w for _ in range(h)]
stack = []
def push(x, y):
    if 0 <= x < w and 0 <= y < h and not seen[y][x]:
        r, g, b, a = px[x, y]
        if r >= 235 and g >= 235 and b >= 232:  # near-white
            seen[y][x] = True
            stack.append((x, y))
for x in range(w):
    push(x, 0); push(x, h - 1)
for y in range(h):
    push(0, y); push(w - 1, y)
while stack:
    x, y = stack.pop()
    r, g, b, a = px[x, y]
    px[x, y] = (r, g, b, 0)
    push(x + 1, y); push(x - 1, y); push(x, y + 1); push(x, y - 1)

# --- motif bbox ---
alpha = im.getchannel("A")
bbox = alpha.getbbox()
motif = im.crop(bbox)
mw, mh = motif.size

def fit(motif, box):
    s = min(box / mw, box / mh)
    nw, nh = int(mw * s), int(mh * s)
    # pixel-art: nearest neighbour keeps crisp steps
    return motif.resize((nw, nh), Image.NEAREST)

def canvas(size):
    return Image.new("RGBA", (size, size), (0, 0, 0, 0))

# --- adaptive foreground 1024, safe zone = 66% (=> 672) ---
fg = canvas(1024)
m = fit(motif, 672)
fg.paste(m, ((1024 - m.width) // 2, (1024 - m.height) // 2), m)
fg.save(f"{RES}/drawable-nodpi/ic_launcher_foreground.png")

# --- monochrome: silhouette = any non-transparent pixel -> opaque ---
mono = canvas(1024)
mm = fit(motif, 672)
solid = Image.new("RGBA", mm.size, (0, 0, 0, 0))
mmA = mm.getchannel("A").point(lambda a: 255 if a > 24 else 0)
solid.putalpha(mmA.filter(ImageFilter.MinFilter(1)))
mono.paste(solid, ((1024 - solid.width) // 2, (1024 - solid.height) // 2), solid)
mono.save(f"{RES}/drawable-nodpi/ic_launcher_monochrome.png")

# --- legacy mipmaps: full-bleed with 8% padding, keep color + transparency ---
for d, size in [("mdpi", 48), ("hdpi", 72), ("xhdpi", 96),
                ("xxhdpi", 144), ("xxxhdpi", 192)]:
    c = canvas(size)
    mm = fit(motif, size * 0.92)
    c.paste(mm, ((size - mm.width) // 2, (size - mm.height) // 2), mm)
    c.save(f"{RES}/mipmap-{d}/ic_launcher.png")

print("done", motif.size)
