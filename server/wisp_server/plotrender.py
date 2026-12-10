"""Coordinate plots from model-supplied *data* (never code), drawn with matplotlib.

Designed for a 40-49 mm watch first: 200 x 160 pt canvas, 12-13 pt labels, 3 pt lines, few
ticks, a dark surface that matches watchOS. Rendered at 4x so it stays crisp when enlarged on
the phone. Invalid core data raises PlotError. Optional overlays degrade independently.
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
MAX_REGIONS = 4
MAX_VERTICES = 12
MAX_REGION_LABEL = 12
MAX_GUIDES = 6
MAX_GUIDE_LABEL = 10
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
REGION_FILLS = ["#29465c", "#4d3c2c", "#304b3d", "#493c58"]
REGION_HATCHES = ["/", "\\", "..", "xx"]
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
    if abs(v) > MAX_ABS or not math.isfinite(v):
        raise PlotError(f"{what} out of range")
    return float(v)


def _text(v, limit: int, what: str) -> str | None:
    if v is None:
        return None
    if not isinstance(v, str):
        raise PlotError(f"{what} must be text")
    v = " ".join(v.split())
    if len(v) > limit:
        raise PlotError(f"{what} too long")
    return v or None


def _optional_text(v, limit: int, what: str) -> str | None:
    try:
        return _text(v, limit, what)
    except PlotError:
        return None


def _overlay_objects(value):
    if isinstance(value, list):
        return (entry for entry in value if isinstance(entry, dict))
    return ()


def _array(value, low: int, high: int, what: str) -> list:
    if not isinstance(value, list) or not low <= len(value) <= high:
        raise PlotError(f"{what} needs {low} to {high} entries")
    return value


def _xy(obj, what: str) -> tuple[float, float]:
    if not isinstance(obj, dict):
        raise PlotError(f"{what} must be an object")
    return _num(obj.get("x"), f"{what} x"), _num(obj.get("y"), f"{what} y")


def _within_explicit_bounds(point: tuple[float, float], plot: dict) -> bool:
    for axis, coordinate in zip(("x", "y"), point):
        lo, hi = plot[f"{axis}_min"], plot[f"{axis}_max"]
        if (lo is not None and coordinate < lo) or (hi is not None and coordinate > hi):
            return False
    return True


def _region_center(vertices: list[tuple[float, float]]) -> tuple[float, float]:
    # Work relative to the first vertex to avoid cancellation far from the origin.
    x0, y0 = vertices[0]
    offsets = [(x - x0, y - y0) for x, y in vertices]
    edges = [(a, b, a[0] * b[1] - b[0] * a[1])
             for a, b in zip(offsets, offsets[1:] + offsets[:1])]
    area2 = math.fsum(cross for _, _, cross in edges)
    if len(set(vertices)) < 3 or area2 == 0:
        raise PlotError("region must enclose an area")
    cx = math.fsum((a[0] + b[0]) * cross for a, b, cross in edges) / (3 * area2)
    cy = math.fsum((a[1] + b[1]) * cross for a, b, cross in edges) / (3 * area2)
    return x0 + cx, y0 + cy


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
    for s in series:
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
    out["annotations"] = []
    for a in _overlay_objects(spec.get("annotations")):
        try:
            x, y = _xy(a, "annotation")
        except PlotError:
            continue
        out["annotations"].append({"x": x, "y": y,
                                   "text": _optional_text(a.get("text"), MAX_ANNOTATION_TEXT, "annotation text") or ""})
        if len(out["annotations"]) == MAX_ANNOTATIONS:
            break
    xs = [x for s in out["series"] for x in s["x"]] + [a["x"] for a in out["annotations"]]
    ys = [y for s in out["series"] for y in s["y"]] + [a["y"] for a in out["annotations"]]
    for key in ("show_numeric_ticks", "label_curves"):
        flag = spec.get(key)
        if flag is not None and type(flag) is not bool:
            raise PlotError(f"{key} must be a boolean or null")
        out[key] = flag
    out["regions"] = []
    for region in _overlay_objects(spec.get("regions")):
        try:
            vertices = [_xy(v, "region vertex") for v in
                        _array(region.get("vertices"), 3, MAX_VERTICES, "region vertices")]
            center = _region_center(vertices)
        except PlotError:
            continue
        label = _optional_text(region.get("label"), MAX_REGION_LABEL, "region label")
        label_at = None
        if label and region.get("label_at") is not None:
            try:
                position = _xy(region["label_at"], "region label position")
            except PlotError:
                pass
            else:
                if _within_explicit_bounds(position, out):
                    label_at = position
                    xs.append(position[0])
                    ys.append(position[1])
        out["regions"].append({"vertices": vertices, "center": center, "label": label, "label_at": label_at})
        xs.extend(x for x, _ in vertices)
        ys.extend(y for _, y in vertices)
        if len(out["regions"]) == MAX_REGIONS:
            break
    out["guides"] = []
    for guide in _overlay_objects(spec.get("guides")):
        try:
            point = _xy(guide, "guide")
        except PlotError:
            continue
        if not _within_explicit_bounds(point, out):
            continue
        x, y = point
        out["guides"].append({"x": x, "y": y,
                              "x_label": _optional_text(guide.get("x_label"), MAX_GUIDE_LABEL, "guide x_label"),
                              "y_label": _optional_text(guide.get("y_label"), MAX_GUIDE_LABEL, "guide y_label")})
        xs.append(x)
        ys.append(y)
        if len(out["guides"]) == MAX_GUIDES:
            break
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


def _draw_guides(ax, p: dict) -> None:
    x0, _ = p["x_range"]
    y0, _ = p["y_range"]
    x_heights, y_widths = {}, {}
    for g in p["guides"]:
        x, y = g["x"], g["y"]
        x_heights[x] = max(x_heights.get(x, y0), y)
        y_widths[y] = max(y_widths.get(y, x0), x)
    style = dict(color=INK_2, linestyle=(0, (2.5, 2.5)), linewidth=1.1, zorder=2, clip_on=True)
    for x, y in x_heights.items():
        ax.plot([x, x], [y0, y], **style)
    for y, x in y_widths.items():
        ax.plot([x0, x], [y, y], **style)

    for key, axis in (("x", ax.xaxis), ("y", ax.yaxis)):
        marks = {g[key]: g[f"{key}_label"] for g in p["guides"] if g[f"{key}_label"]}
        if not marks:
            continue
        lo, hi = p[f"{key}_range"]
        # Free space for guide labels and their tick marks on either axis.
        major = [v for v in axis.get_majorticklocs() if lo <= v <= hi and
                 all(abs(v - pos) > (hi - lo) * 0.13 for pos in marks)]
        axis.set_ticks(major)
        ticks = axis.set_ticks(list(marks), list(marks.values()), minor=True, parse_math=False)
        if key == "x":
            for (pos, label), tick in zip(marks.items(), ticks):
                if 8 + 100 * (hi - pos) / (hi - lo) < len(label) * 3.5:
                    tick.label1.set_horizontalalignment("right")
        ax.tick_params(axis=key, which="minor", colors=INK, labelsize=11, length=4, width=1.2, pad=2)


def _label_curve(ax, s: dict, p: dict) -> None:
    x0, x1 = p["x_range"]
    y0, y1 = p["y_range"]
    for x, y in zip(reversed(s["x"]), reversed(s["y"])):
        if x0 <= x <= x1 and y0 <= y <= y1:
            break
    else:
        return
    near_right = (x1 - x) / (x1 - x0) < (4 + len(s["name"]) * 6) / (WIDTH_PT * 0.7)
    near_top = (y1 - y) / (y1 - y0) < 0.16
    dx, ha = (-4, "right") if near_right else (4, "left")
    dy, va = (-4, "top") if near_top else (3, "bottom")
    ax.annotate(s["name"], (x, y), xytext=(dx, dy), textcoords="offset points", ha=ha, va=va,
                color=INK, fontsize=11, fontweight="bold", zorder=4, parse_math=False,
                bbox=dict(boxstyle="round,pad=0.08", fc=SURFACE, ec="none", alpha=0.9))


def _draw(p: dict) -> RenderedFigure:
    import matplotlib

    matplotlib.use("Agg", force=True)
    from matplotlib.figure import Figure
    from matplotlib.patches import Polygon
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
        if p["show_numeric_ticks"] is False:
            ax.set_xticks([])
            ax.set_yticks([])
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
        for i, r in enumerate(p["regions"]):
            polygon = Polygon(r["vertices"], facecolor=REGION_FILLS[i], hatch=REGION_HATCHES[i],
                              edgecolor="#73808a", linewidth=0.8, zorder=1.1)
            ax.add_patch(polygon)
            if not r["label"]:
                continue
            where = r["label_at"] or r["center"]
            arrow = None if polygon.get_path().contains_point(where) else dict(arrowstyle="-", color=INK_2)
            ax.annotate(r["label"], r["center"], xytext=where, arrowprops=arrow,
                        ha="center", va="center", color=INK, fontsize=11,
                        fontweight="bold", zorder=2.2, parse_math=False,
                        bbox=dict(boxstyle="round,pad=0.12", fc=SURFACE, ec="none", alpha=0.9))
        if p["guides"]:
            _draw_guides(ax, p)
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
            if p["label_curves"] and s["name"]:
                _label_curve(ax, s, p)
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
        if named >= 2 and not p["label_curves"]:
            leg = ax.legend(loc="best", fontsize=11, frameon=True, handlelength=1.6, borderpad=0.3,
                            labelspacing=0.25, handletextpad=0.4, borderaxespad=0.3)
            leg.get_frame().set_facecolor(SURFACE)
            leg.get_frame().set_edgecolor(GRID)
            for text in leg.get_texts():
                text.set_color(INK)
        y_label_chars = max((len(g["y_label"] or "") for g in p["guides"]), default=0)
        left = max(0.26, (24 + 8 * y_label_chars) / WIDTH_PT) if y_label_chars else 0.2
        fig.subplots_adjust(left=left, right=0.96, top=0.95, bottom=0.21)
        buf = io.BytesIO()
        fig.savefig(buf, format="png", facecolor=SURFACE, metadata={"Software": None})
    raw = Image.open(io.BytesIO(buf.getvalue())).convert("RGB")
    expected = (WIDTH_PT * SCALE, HEIGHT_PT * SCALE)
    if raw.size != expected:
        raw = raw.resize(expected, Image.LANCZOS)
    out = io.BytesIO()
    raw.save(out, format="PNG", optimize=True)
    return RenderedFigure(out.getvalue(), float(WIDTH_PT), float(HEIGHT_PT), SCALE)
