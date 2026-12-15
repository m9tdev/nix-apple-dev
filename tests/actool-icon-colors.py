#!/usr/bin/env python3
# actool compiles an Icon Composer icon whose background is an automatic
# gradient in extended-srgb, the space Icon Composer's color picker writes:
# the home-screen PNG shows that blue where the background shows, not the
# white of a fill actool could not read. A color it can't read compiles with
# a warning on stderr.
#
# usage: actool-icon-colors.py ACTOOL
import os
import struct
import subprocess
import sys
import tempfile
import zlib

actool = sys.argv[1]

GOOD_FILL = "extended-srgb:0.00000,0.47843,1.00000,1.00000"
ICON_JSON = """{
  "fill" : { "automatic-gradient" : "extended-srgb:0.00000,0.47843,1.00000,1.00000" },
  "groups" : [ { "layers" : [ { "image-name" : "circle.png", "name" : "circle" } ] } ],
  "supported-platforms" : { "squares" : "shared" }
}
"""


def png(side, pixel):
    """An 8-bit RGBA PNG, side x side, of pixel(x, y) -> 4 bytes."""
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    raw = b"".join(b"\0" + b"".join(pixel(x, y) for x in range(side)) for y in range(side))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


# a white circle of radius 300 in the middle (a PNG layer: an SVG one needs
# rsvg-convert through /usr/bin/env, which the Nix build sandbox lacks)
WHITE, CLEAR = b"\xff\xff\xff\xff", b"\0\0\0\0"
CIRCLE = png(1024, lambda x, y: WHITE if (x - 511.5) ** 2 + (y - 511.5) ** 2 <= 300 ** 2 else CLEAR)


def png_rgba(path):
    """The pixels of an 8-bit RGBA PNG, as rows of bytes."""
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG"
    i, idat, width, height = 8, b"", 0, 0
    while i < len(data):
        n, = struct.unpack(">I", data[i:i + 4])
        kind, body = data[i + 4:i + 8], data[i + 8:i + 8 + n]
        if kind == b"IHDR":
            width, height = struct.unpack(">II", body[:8])
            assert body[8:10] == b"\x08\x06", "not 8-bit RGBA"
        elif kind == b"IDAT":
            idat += body
        i += 12 + n
    raw, stride, rows, prev, p = zlib.decompress(idat), width * 4, [], bytearray(width * 4), 0
    for _ in range(height):
        f, line = raw[p], bytearray(raw[p + 1:p + 1 + stride])
        p += 1 + stride
        for x in range(stride):
            a = line[x - 4] if x >= 4 else 0
            b = prev[x]
            c = prev[x - 4] if x >= 4 else 0
            if f == 1:
                line[x] = (line[x] + a) & 255
            elif f == 2:
                line[x] = (line[x] + b) & 255
            elif f == 3:
                line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(line)
        prev = line
    return width, rows


def compile_icon(tmp, fill):
    """Compiles an AppIcon.icon with this background fill: the result, and the out folder."""
    icon = os.path.join(tmp, "AppIcon.icon")
    os.makedirs(os.path.join(icon, "Assets"))
    open(os.path.join(icon, "icon.json"), "w").write(ICON_JSON.replace(GOOD_FILL, fill))
    open(os.path.join(icon, "Assets", "circle.png"), "wb").write(CIRCLE)
    out = os.path.join(tmp, "out")
    os.makedirs(out)
    result = subprocess.run([actool, "--platform", "iphoneos", "--minimum-deployment-target", "17.0",
                             "--target-device", "iphone", "--app-icon", "AppIcon",
                             "--output-partial-info-plist", os.path.join(tmp, "partial.plist"),
                             "--compile", out, icon], capture_output=True, text=True)
    return result, icon, out


with tempfile.TemporaryDirectory() as tmp:
    result, icon, out = compile_icon(tmp, GOOD_FILL)
    if result.returncode != 0:
        sys.exit("actool failed:\n" + result.stdout + result.stderr)
    if "warning" in result.stderr:
        sys.exit("a warning for a color it reads:\n" + result.stderr)
    width, rows = png_rgba(os.path.join(out, "AppIcon60x60@2x.png"))
    assert width == 120, width
    # left edge, middle row: the background (the circle covers the center)
    r, g, b, a = rows[60][10 * 4:10 * 4 + 4]
    print("background pixel: %d,%d,%d,%d" % (r, g, b, a))
    if not (a == 255 and b > 200 and r < 100 and b - g > 40):
        sys.exit("the background is not the icon's extended-srgb blue: actool dropped its fill")

# A background color in a space AssetKit doesn't read: actool compiles the icon
# without that fill, exits 0 and says so on stderr. (What Xcode's actool does
# with such a color is not checked here.) Its stdout is only the usual list of
# outputs: the warning stays out of what build systems read.
with tempfile.TemporaryDirectory() as tmp:
    bad = "cmyk:0.10000,0.20000,0.30000,0.40000"
    result, icon, out = compile_icon(tmp, bad)
    print("cmyk background: exit %d, stderr: %s" % (result.returncode, result.stderr.strip()))
    if result.returncode != 0:
        sys.exit("actool failed on an unreadable color; it should warn and go on")
    expected = '%s: warning: icon.json: can\'t read the color "%s"; its fill is left out' % (icon, bad)
    if expected not in result.stderr.splitlines():
        sys.exit("no warning for the unreadable color; expected on stderr:\n" + expected)
    outputs = [os.path.join(out, "Assets.car"), os.path.join(out, "AppIcon60x60@2x.png"),
               os.path.join(tmp, "partial.plist")]
    expected_stdout = "/* com.apple.actool.compilation-results */\n" + "".join(p + "\n" for p in outputs) + "\n"
    if result.stdout != expected_stdout:
        sys.exit("actool's stdout is not just its outputs:\n" + result.stdout)
print("ok")
