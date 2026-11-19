"""Coordinate plots from model-supplied *data* (never code), drawn with matplotlib.

Designed for a 40-49 mm watch first: 200 x 160 pt canvas, 12-13 pt labels, 3 pt lines, few
ticks, a dark surface that matches watchOS. Rendered at 4x so it stays crisp when enlarged on
the phone. Every value is validated before drawing; violations raise PlotError.
"""
from __future__ import annotations

import io
import logging
import math
import threading
from dataclasses import dataclass

WIDTH_PT, HEIGHT_PT = 200, 160
SCALE = 4
MAX_SERIES = 6
MAX_POINTS = 500
MAX_TOTAL_POINTS = 2000
MAX_ANNOTATIONS = 12
MAX_ABS = 1e12
MAX_LABEL = 40
MAX_NAME = 24
MAX_ANNOTATION_TEXT = 24
STYLES = ("line", "points", "line_points")

# Dark-surface categorical palette (fixed order), validated for adjacent-pair CVD separation.
SURFACE = "#1a1a19"
INK = "#f0efec"
INK_2 = "#c3c2b7"
GRID = "#3a3a37"
ZERO = "#8a8984"
SERIES_COLORS = ["#3987e5", "#d95926", "#199e70", "#c98500", "#d55181", "#9085e9"]
MARKERS = ["o", "s", "^", "D", "v", "P"]
DASHES = ["-", "--", "-.", ":", "-", "--"]
FONT_FAMILY = ["DejaVu Sans", "Heiti SC", "Arial Unicode MS", "PingFang SC", "Hiragino Sans GB"]

_lock = threading.Lock()
logging.getLogger("matplotlib.font_manager").setLevel(logging.ERROR)


class PlotError(ValueError):
    pass


@dataclass(frozen=True)
class RenderedFigure:
    png: bytes
    width_pt: float
    height_pt: float
    scale: int


def _num(v, what: str) -> float:
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        raise PlotError(f"{what} must be a number")
    v = float(v)
    if not math.isfinite(v) or abs(v) > MAX_ABS:
        raise PlotError(f"{what} out of range")
    return v


def _text(v, limit: int, what: str, *, nullable: bool = True) -> str | None:
    if v is None:
        if nullable:
            return None
        raise PlotError(f"{what} is required")
    if not isinstance(v, str):
        raise PlotError(f"{what} must be text")
    v = " ".join(v.split())
    if len(v) > limit:
        raise PlotError(f"{what} too long")
    return v or None


def validate(spec: dict) -> dict:
    """Return a normalised copy of a plot spec or raise PlotError."""
    if not isinstance(spec, dict):
        raise PlotError("plot must be an object")
    out = {
        "x_label": _text(spec.get("x_label"), MAX_LABEL, "x_label") or "x",
        "y_label": _text(spec.get("y_label"), MAX_LABEL, "y_label") or "y",
        "x_unit": _text(spec.get("x_unit"), MAX_NAME, "x_unit"),
        "y_unit": _text(spec.get("y_unit"), MAX_NAME, "y_unit"),
    }
    for axis in ("x", "y"):
        lo, hi = spec.get(f"{axis}_min"), spec.get(f"{axis}_max")
        lo = None if lo is None else _num(lo, f"{axis}_min")
        hi = None if hi is None else _num(hi, f"{axis}_max")
        if lo is not None and hi is not None and not lo < hi:
            raise PlotError(f"{axis}_min must be below {axis}_max")
        out[f"{axis}_min"], out[f"{axis}_max"] = lo, hi
    series = spec.get("series")
    if not isinstance(series, list) or not 1 <= len(series) <= MAX_SERIES:
        raise PlotError(f"plot needs 1 to {MAX_SERIES} series")
    total = 0
    out["series"] = []
    for i, s in enumerate(series):
        if not isinstance(s, dict):
            raise PlotError("series must be objects")
        style = s.get("style") or "line"
        if style not in STYLES:
            raise PlotError("unknown series style")
        pts = s.get("points")
        if not isinstance(pts, list) or not 1 <= len(pts) <= MAX_POINTS:
            raise PlotError(f"series needs 1 to {MAX_POINTS} points")
        if style != "points" and len(pts) < 2:
            raise PlotError("a line needs at least 2 points")
        total += len(pts)
        xs, ys = [], []
        for p in pts:
            if not isinstance(p, dict):
                raise PlotError("points must be objects")
            xs.append(_num(p.get("x"), "x"))
            ys.append(_num(p.get("y"), "y"))
        out["series"].append({"name": _text(s.get("name"), MAX_NAME, "series name"),
                              "style": style, "x": xs, "y": ys})
    if total > MAX_TOTAL_POINTS:
        raise PlotError("too many points")
    anns = spec.get("annotations") or []
    if not isinstance(anns, list) or len(anns) > MAX_ANNOTATIONS:
        raise PlotError("too many annotations")
    out["annotations"] = []
    for a in anns:
        if not isinstance(a, dict):
            raise PlotError("annotations must be objects")
        out["annotations"].append({"x": _num(a.get("x"), "annotation x"), "y": _num(a.get("y"), "annotation y"),
                                   "text": _text(a.get("text"), MAX_ANNOTATION_TEXT, "annotation text") or ""})
    xs = [x for s in out["series"] for x in s["x"]] + [a["x"] for a in out["annotations"]]
    ys = [y for s in out["series"] for y in s["y"]] + [a["y"] for a in out["annotations"]]
    out["x_range"] = _range(xs, out["x_min"], out["x_max"])
    out["y_range"] = _range(ys, out["y_min"], out["y_max"])
    return out


def _range(values: list[float], lo: float | None, hi: float | None) -> tuple[float, float]:
    dmin, dmax = min(values), max(values)
    if lo is None or hi is None:
        span = dmax - dmin
        pad = span * 0.08 if span > 0 else max(abs(dmax) * 0.1, 1.0)
        lo = dmin - pad if lo is None else lo
        hi = dmax + pad if hi is None else hi
    if not lo < hi:
        raise PlotError("empty axis range")
    if (hi - lo) < 1e-12 * max(abs(lo), abs(hi), 1.0):
        raise PlotError("axis range too small")
    return lo, hi


def _label(name: str, unit: str | None) -> str:
    return f"{name} ({unit})" if unit else name


def render(spec: dict) -> RenderedFigure:
    norm = validate(spec)
    with _lock:
        return _draw(norm)


def _draw(p: dict) -> RenderedFigure:
    import matplotlib

    matplotlib.use("Agg", force=True)
    from matplotlib.figure import Figure
    from matplotlib.ticker import MaxNLocator
    from PIL import Image

    rc = {
        # A list in font.family enables per-glyph fallback (CJK labels in Chinese answers).
        "font.family": FONT_FAMILY, "font.size": 12,
        "axes.unicode_minus": True, "svg.fonttype": "none", "path.simplify": True,
        "mathtext.fontset": "dejavusans",
    }
    with matplotlib.rc_context(rc):
        fig = Figure(figsize=(WIDTH_PT / 72, HEIGHT_PT / 72), dpi=72 * SCALE, facecolor=SURFACE)
        ax = fig.add_subplot(111)
        ax.set_facecolor(SURFACE)
        for side in ("top", "right"):
            ax.spines[side].set_visible(False)
        for side in ("left", "bottom"):
            ax.spines[side].set_color(ZERO)
            ax.spines[side].set_linewidth(1.2)
        ax.tick_params(colors=INK_2, labelsize=12, width=1.2, length=4, pad=2)
        ax.xaxis.set_major_locator(MaxNLocator(nbins=4, steps=[1, 2, 2.5, 5, 10]))
        ax.yaxis.set_major_locator(MaxNLocator(nbins=4, steps=[1, 2, 2.5, 5, 10]))
        ax.grid(True, color=GRID, linewidth=0.8)
        ax.set_axisbelow(True)
        x0, x1 = p["x_range"]
        y0, y1 = p["y_range"]
        ax.set_xlim(x0, x1)
        ax.set_ylim(y0, y1)
        if x0 < 0 < x1:
            ax.axvline(0, color=ZERO, linewidth=1.4, zorder=1)
        if y0 < 0 < y1:
            ax.axhline(0, color=ZERO, linewidth=1.4, zorder=1)
        ax.set_xlabel(_label(p["x_label"], p["x_unit"]), color=INK, fontsize=13, labelpad=2)
        ax.set_ylabel(_label(p["y_label"], p["y_unit"]), color=INK, fontsize=13, labelpad=2)
        named = 0
        for i, s in enumerate(p["series"]):
            color = SERIES_COLORS[i]
            kw = dict(color=color, label=s["name"] or None, zorder=3, clip_on=True)
            if s["style"] == "points":
                ax.plot(s["x"], s["y"], linestyle="none", marker=MARKERS[i], markersize=9,
                        markeredgecolor=SURFACE, markeredgewidth=1.2, **kw)
            else:
                marker = MARKERS[i] if s["style"] == "line_points" else None
                ax.plot(s["x"], s["y"], linestyle=DASHES[i], linewidth=3.0, marker=marker, markersize=6.5,
                        markeredgecolor=SURFACE, markeredgewidth=1.0, solid_capstyle="round", **kw)
            named += bool(s["name"])
        for a in p["annotations"]:
            ax.plot([a["x"]], [a["y"]], marker="o", markersize=7.5, color=INK, markeredgecolor=SURFACE,
                    markeredgewidth=1.5, zorder=4, linestyle="none")
            if a["text"]:
                # label above (or below, in the top half) the point; hug the nearer edge near the sides
                frac = (a["x"] - x0) / (x1 - x0)
                ha, dx = ("left", 4) if frac < 0.25 else ("right", -4) if frac > 0.75 else ("center", 0)
                dy = -8 if a["y"] > y0 + (y1 - y0) * 0.6 else 8
                ax.annotate(a["text"], (a["x"], a["y"]), xytext=(dx, dy), textcoords="offset points",
                            ha=ha, va="top" if dy < 0 else "bottom",
                            color=INK, fontsize=12, zorder=5,
                            bbox=dict(boxstyle="round,pad=0.15", fc=SURFACE, ec="none", alpha=0.85))
        if named >= 2:
            leg = ax.legend(loc="best", fontsize=11, frameon=True, handlelength=1.6, borderpad=0.3,
                            labelspacing=0.25, handletextpad=0.4, borderaxespad=0.3)
            leg.get_frame().set_facecolor(SURFACE)
            leg.get_frame().set_edgecolor(GRID)
            for text in leg.get_texts():
                text.set_color(INK)
        fig.subplots_adjust(left=0.2, right=0.96, top=0.95, bottom=0.21)
        buf = io.BytesIO()
        fig.savefig(buf, format="png", facecolor=SURFACE, metadata={"Software": None})
    raw = Image.open(io.BytesIO(buf.getvalue())).convert("RGB")
    expected = (WIDTH_PT * SCALE, HEIGHT_PT * SCALE)
    if raw.size != expected:
        raw = raw.resize(expected, Image.LANCZOS)
    out = io.BytesIO()
    raw.save(out, format="PNG", optimize=True)
    return RenderedFigure(out.getvalue(), float(WIDTH_PT), float(HEIGHT_PT), SCALE)
