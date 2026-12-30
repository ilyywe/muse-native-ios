"""Generate a 1024x1024 AppIcon: warm black-orange gradient with a clean white M mark."""
import os, struct, zlib, math
W = H = 1024
def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))
top = (250, 245, 238); bottom = (252, 226, 205); accent = (250, 128, 61)
segs = [((0.28,0.72),(0.28,0.30)),((0.28,0.30),(0.50,0.58)),((0.50,0.58),(0.72,0.30)),((0.72,0.30),(0.72,0.72))]
def dist_seg(px, py, a, b):
    ax, ay = a; bx, by = b; dx, dy = bx-ax, by-ay
    t = max(0.0, min(1.0, ((px-ax)*dx + (py-ay)*dy) / (dx*dx + dy*dy)))
    return math.hypot(px-(ax+t*dx), py-(ay+t*dy))
rows = []
for y in range(H):
    row = bytearray(); base = lerp(top, bottom, y/H)
    for x in range(W):
        px, py = x/W, y/H
        glow = max(0.0, 1.0 - math.hypot(px-0.5, py-0.42)*1.6)
        r = min(255, int(base[0] + accent[0]*glow*0.18))
        g = min(255, int(base[1] + accent[1]*glow*0.18))
        b = min(255, int(base[2] + accent[2]*glow*0.18))
        d = min(dist_seg(px, py, a, bb) for a, bb in segs); half = 0.038
        if d < half:
            a = 1.0 if d < half-0.004 else max(0.0, (half-d)/0.004)
            r = int(r + (240-r)*a); g = int(g + (110-g)*a); b = int(b + (40-b)*a)
        row += bytes((r, g, b))
    rows.append(b"\x00" + bytes(row))
raw = b"".join(rows)
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag+data) & 0xffffffff)
png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))
out = os.path.join(os.path.dirname(__file__), "..", "MuseClient", "Assets.xcassets", "AppIcon.appiconset")
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "AppIcon1024.png"), "wb").write(png)
open(os.path.join(out, "Contents.json"), "w").write('{"images":[{"filename":"AppIcon1024.png","idiom":"iphone","scale":"1x","size":"1024x1024"}],"info":{"author":"xcode","version":1}}')
print("icon written")
