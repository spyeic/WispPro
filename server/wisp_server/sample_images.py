"""Self-made test images: a question split across three pages (stem, chart, options).

Used by the fixture generator, the tests (scenario A) and the real-model check. The correct
answer needs all three images: demand P = 28 - 0.4Q and supply P = 2 + 0.25Q (read from the
chart) cross at Q = 40, P = 12, which is option A.
"""
from __future__ import annotations

import io

from PIL import Image, ImageDraw, ImageFont


def _font(size: int):
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def _page(lines: list[tuple[str, int]], size=(900, 600)) -> bytes:
    img = Image.new("RGB", size, "white")
    d = ImageDraw.Draw(img)
    y = 40
    for text, fs in lines:
        d.text((40, y), text, fill="black", font=_font(fs))
        y += int(fs * 1.5)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def stem_png() -> bytes:
    return _page([
        ("Question 7", 40),
        ("The next image shows a demand line and a", 30),
        ("supply line for one market.", 30),
        ("Find the equilibrium quantity Q and price P,", 30),
        ("then choose the matching option from the", 30),
        ("last image.", 30),
    ])


def chart_png() -> bytes:
    import matplotlib

    matplotlib.use("Agg", force=True)
    from matplotlib.figure import Figure

    fig = Figure(figsize=(9, 6), dpi=100, facecolor="white")
    ax = fig.add_subplot(111)
    qs = [0, 70]
    ax.plot(qs, [28 - 0.4 * q for q in qs], color="#1f5fbf", linewidth=3, label="Demand: P = 28 - 0.4Q")
    ax.plot(qs, [2 + 0.25 * q for q in qs], color="#c0392b", linewidth=3, label="Supply: P = 2 + 0.25Q")
    ax.set_xlim(0, 70)
    ax.set_ylim(0, 30)
    ax.set_xlabel("Quantity Q", fontsize=16)
    ax.set_ylabel("Price P ($)", fontsize=16)
    ax.tick_params(labelsize=14)
    ax.grid(True, alpha=0.4)
    ax.legend(fontsize=15, loc="upper right")
    buf = io.BytesIO()
    fig.savefig(buf, format="png", metadata={"Software": None})
    return buf.getvalue()


def options_png() -> bytes:
    return _page([
        ("Options for Question 7", 36),
        ("A.  Q = 40,  P = 12", 34),
        ("B.  Q = 30,  P = 16", 34),
        ("C.  Q = 45,  P = 10", 34),
        ("D.  Q = 40,  P = 14", 34),
    ])


def three_pages() -> list[bytes]:
    return [stem_png(), chart_png(), options_png()]
