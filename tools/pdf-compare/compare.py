#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Draw PDF pages with cairo and with canvas.zig, and say how they differ.

    zig build pdfcompare
    compare.py OUTDIR FILE.pdf[:PAGE] ...

For each page: both times, and the share of pixels that differ clearly (after a
slight blur, so that anti-aliasing alone does not count). OUTDIR gets a
side-by-side picture (cairo, canvas, difference) of each page. Needs Pillow.
"""
import pathlib
import re
import subprocess
import sys

from PIL import Image, ImageChops, ImageFilter

root = pathlib.Path(__file__).resolve().parents[2]
out = pathlib.Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)


def draw(backend, pdf, page, ppm):
    run = subprocess.run([root / "zig-out/bin" / f"pdfpage-{backend}", pdf, page, "1.5", ppm],
                         capture_output=True, text=True, timeout=120)
    m = re.search(r"^(\d+) ms$", run.stderr, re.M)
    if run.returncode or not m:
        return None, (run.stderr.strip().splitlines() or ["exit %d" % run.returncode])[0][:80]
    return int(m.group(1)), None


print(f"{'differ':>7} {'cairo':>7} {'z2d':>7}  page")
for n, arg in enumerate(sys.argv[2:]):
    pdf, _, page = arg.rpartition(":") if re.search(r":\d+$", arg) else (arg, "", "1")
    a, b = out / f"{n}-cairo.ppm", out / f"{n}-z2d.ppm"
    ta, ea = draw("cairo", pdf, page, a)
    tb, eb = draw("z2d", pdf, page, b)
    name = f"{pathlib.Path(pdf).name}:{page}"
    if ea or eb:
        print(f"FAILED  {name}  cairo: {ea}  z2d: {eb}")
        continue
    x, y = Image.open(a).convert("RGB"), Image.open(b).convert("RGB")
    blur = ImageFilter.GaussianBlur(1)
    d = ImageChops.difference(x.filter(blur), y.filter(blur)).convert("L")
    share = sum(d.histogram()[48:]) / (x.width * x.height)
    side = Image.new("RGB", (x.width * 3 + 8, x.height), (255, 0, 255))
    side.paste(x, (0, 0))
    side.paste(y, (x.width + 4, 0))
    side.paste(ImageChops.invert(d).convert("RGB"), (x.width * 2 + 8, 0))
    side.save(out / f"{n}.png")
    a.unlink()
    b.unlink()
    print(f"{share:7.2%} {ta:5d}ms {tb:5d}ms  {n}: {name}")
