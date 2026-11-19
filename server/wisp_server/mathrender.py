"""Render LaTeX math to a template PNG (alpha mask) for a 17 pt body font at 3x.

matplotlib's mathtext does fractions, scripts, roots, big operators, Greek and accents but has
no matrix-like environments. We split a formula into mathtext runs and environment blocks
(pmatrix, bmatrix, vmatrix, cases, aligned, array, ...), render every run / cell with mathtext,
and compose the grid and its stretched delimiters ourselves with numpy + Pillow. No TeX install.

Any failure raises MathRenderError; callers then publish the formula with `asset: null`.
"""
from __future__ import annotations

import io
import re
import threading
from dataclasses import dataclass

import numpy as np
from PIL import Image, ImageDraw

BODY_PT = 17.0
SCALE = 3
DPI = 72 * SCALE
EM = BODY_PT * SCALE                # pixels per em
AXIS = round(0.25 * EM)             # math axis height above the baseline, in px
STROKE = max(3, round(0.068 * EM))  # delimiter stroke width, px
PAD = SCALE                         # 1 pt transparent margin on every side
MAX_LATEX_CHARS = 2000
MAX_PIXELS = 6000 * 1200

_lock = threading.Lock()  # mathtext / rcParams are not thread safe
_parser = None


class MathRenderError(ValueError):
    pass


@dataclass
class Piece:
    alpha: np.ndarray  # float32 0..1, shape (ascent + descent, width)
    ascent: int
    descent: int

    @property
    def width(self) -> int:
        return self.alpha.shape[1]

    @staticmethod
    def empty(width: int = 0) -> "Piece":
        return Piece(np.zeros((0, width), np.float32), 0, 0)


@dataclass(frozen=True)
class RenderedMath:
    png: bytes
    width_px: int
    height_px: int
    baseline_px: int


# ---------------------------------------------------------------- preprocessing

_SIMPLE_REPLACEMENTS = [
    (r"\le", r"\leq"), (r"\ge", r"\geq"), (r"\implies", r"\Rightarrow"), (r"\impliedby", r"\Leftarrow"),
    (r"\iff", r"\Leftrightarrow"), (r"\land", r"\wedge"), (r"\lor", r"\vee"), (r"\lnot", r"\neg"),
    (r"\tfrac", r"\frac"), (r"\lvert", "|"), (r"\rvert", "|"), (r"\lVert", r"\Vert"), (r"\rVert", r"\Vert"),
    (r"\textbf", r"\mathbf"), (r"\textit", r"\mathit"), (r"\textrm", r"\mathrm"), (r"\mathrmbf", r"\mathbf"),
    (r"\stackrel", r"\overset"), (r"\dots", r"\ldots"), (r"\colon", ":"), (r"\Box", "□"), (r"\square", "□"),
    (r"\lbrack", "["), (r"\rbrack", "]"), (r"\vcentcolon", ":"), (r"\eqqcolon", "=:"),
    (r"\coloneqq", ":="), (r"\bigl", ""), (r"\bigr", ""), (r"\Bigl", ""), (r"\Bigr", ""),
    (r"\biggl", ""), (r"\biggr", ""), (r"\big", ""), (r"\Big", ""), (r"\bigg", ""), (r"\Bigg", ""),
    (r"\displaystyle", ""), (r"\textstyle", ""), (r"\scriptstyle", ""), (r"\limits", ""), (r"\nolimits", ""),
    (r"\hline", ""), (r"\nonumber", ""), (r"\notag", ""), (r"\middle", ""), (r"\mathstrut", ""),
]
_UNWRAP = ("boxed", "cancel", "bcancel", "xcancel", "underbrace", "overbrace", "mbox", "hbox", "fbox")
_CMD = re.compile(r"\\([A-Za-z]+)")


def _replace_commands(s: str) -> str:
    table = dict((a[1:], b) for a, b in _SIMPLE_REPLACEMENTS)

    def sub(m: re.Match) -> str:
        name = m.group(1)
        if name in table:
            rep = table[name]
            # keep a separator so "\le x" does not become "\leqx"
            return rep + (" " if rep.startswith("\\") and rep[-1].isalpha() else "")
        return m.group(0)

    s = _CMD.sub(sub, s)
    return s


def _strip_wrappers(s: str) -> str:
    """\\boxed{x} -> {x}; \\underbrace{x}_{y} -> {x} (the brace label is dropped)."""
    out, i = [], 0
    while i < len(s):
        m = _CMD.match(s, i)
        if m and m.group(1) in _UNWRAP:
            j = m.end()
            while j < len(s) and s[j] == " ":
                j += 1
            if j < len(s) and s[j] == "{":
                end = _match_brace(s, j)
                inner = s[j + 1:end]
                k = end + 1
                if m.group(1) in ("underbrace", "overbrace"):
                    k2 = k
                    while k2 < len(s) and s[k2] == " ":
                        k2 += 1
                    if k2 < len(s) and s[k2] in "_^":
                        k = _skip_arg(s, k2 + 1)
                out.append("{" + inner + "}")
                i = k
                continue
        out.append(s[i])
        i += 1
    return "".join(out)


def _match_brace(s: str, start: int) -> int:
    depth = 0
    i = start
    while i < len(s):
        c = s[i]
        if c == "\\":
            i += 2
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise MathRenderError("unbalanced braces")


def _skip_arg(s: str, i: int) -> int:
    while i < len(s) and s[i] == " ":
        i += 1
    if i >= len(s):
        return i
    if s[i] == "{":
        return _match_brace(s, i) + 1
    if s[i] == "\\":
        m = _CMD.match(s, i)
        return m.end() if m else i + 2
    return i + 1


def _display_fractions(s: str) -> str:
    """\\frac -> \\dfrac outside sub/superscripts, so numerator and denominator stay full size
    (mathtext shrinks them to 70% in text style, which is too small on a watch)."""
    out = []
    script_depth = []  # stack of booleans per open brace: True if the group is a script argument
    i = 0
    pending_script = False
    while i < len(s):
        c = s[i]
        if c == "\\":
            m = _CMD.match(s, i)
            if m:
                name = m.group(1)
                if name == "frac" and not any(script_depth) and not pending_script:
                    out.append(r"\dfrac")
                else:
                    out.append(m.group(0))
                i = m.end()
                pending_script = False
                continue
            out.append(s[i:i + 2])
            i += 2
            pending_script = False
            continue
        if c in "^_":
            out.append(c)
            i += 1
            pending_script = True
            continue
        if c == "{":
            script_depth.append(pending_script or (bool(script_depth) and script_depth[-1]))
            pending_script = False
        elif c == "}":
            if script_depth:
                script_depth.pop()
        elif not c.isspace():
            pending_script = False
        out.append(c)
        i += 1
    return "".join(out)


_TEXT_ARG_CMDS = {"text", "mathrm", "operatorname", "mathbf", "mathit", "mathsf", "mathtt", "mathcal",
                  "mathbb", "mathfrak", "mathdefault", "textrm"}
_FUNC_NAMES = ("sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan", "sinh", "cosh",
               "tanh", "log", "ln", "lg", "exp", "det", "dim", "ker", "deg", "gcd", "max", "min", "sup",
               "inf", "arg", "Pr", "operatorname")


def _upright_digits(s: str) -> str:
    """Wrap digit runs in \\mathrm{} so numbers are upright (mathtext italicises them by default).
    Skips arguments of text-like commands and the optional index of \\sqrt[n]."""
    out, i = [], 0
    while i < len(s):
        c = s[i]
        if c == "\\":
            m = _CMD.match(s, i)
            if m:
                name = m.group(1)
                out.append(m.group(0))
                i = m.end()
                if name in _TEXT_ARG_CMDS:
                    j = i
                    while j < len(s) and s[j] == " ":
                        j += 1
                    if j < len(s) and s[j] == "{":
                        end = _match_brace(s, j)
                        out.append(s[i:end + 1])
                        i = end + 1
                elif name == "sqrt" and i < len(s) and s[i] == "[":
                    end = s.find("]", i)
                    if end != -1:
                        out.append(s[i:end + 1])
                        i = end + 1
                elif name in _FUNC_NAMES[:-1]:
                    # keep the space TeX puts between an operator name and neighbouring letters
                    prev = "".join(out[:-1]).rstrip()
                    if prev and (prev[-1].isalnum() or prev[-1] in ")}"):
                        out.insert(len(out) - 1, "\\,")
                    j = i
                    while j < len(s) and s[j] == " ":
                        j += 1
                    if j > i and j < len(s) and (s[j].isalpha() or s[j] == "\\"):
                        out.append("\\,")
                continue
            out.append(s[i:i + 2])
            i += 2
            continue
        m = re.match(r"\d+(?:\.\d+)?", s[i:])
        if m:
            out.append(r"\mathrm{" + m.group(0) + "}")
            i += m.end()
            continue
        out.append(c)
        i += 1
    return "".join(out)


def preprocess(latex: str) -> str:
    s = latex.strip()
    if s.startswith("$$") and s.endswith("$$") and len(s) >= 4:
        s = s[2:-2]
    elif s.startswith("$") and s.endswith("$") and len(s) >= 2:
        s = s[1:-1]
    elif s.startswith(r"\[") and s.endswith(r"\]"):
        s = s[2:-2]
    elif s.startswith(r"\(") and s.endswith(r"\)"):
        s = s[2:-2]
    s = s.replace("\n", " ").replace("\t", " ")
    s = s.replace(r"\&", r" \mathrm{and} ")  # literal ampersand; mathtext has no glyph command for it
    s = _replace_commands(s)
    s = _strip_wrappers(s)
    s = re.sub(r"\\operatorname\*?", r"\\operatorname", s)
    s = re.sub(r"\\(begin|end)\{(align|equation|gather|eqnarray)\*\}", r"\\\1{\2}", s)
    s = re.sub(r"\\(begin|end)\{equation\}", "", s)
    s = re.sub(r"\\tag\{[^}]*\}", "", s)
    s = re.sub(r"\\text\{\s*\}", "", s)
    return s.strip()


# ---------------------------------------------------------------- segmentation

_ENV_BEGIN = re.compile(r"\\begin\{([A-Za-z*]+)\}")
_GRID_ENVS = {
    # name: (left delimiter, right delimiter, default alignment)
    "matrix": ("", "", "c"), "smallmatrix": ("", "", "c"), "array": ("", "", "c"),
    "pmatrix": ("(", ")", "c"), "bmatrix": ("[", "]", "c"), "Bmatrix": ("{", "}", "c"),
    "vmatrix": ("|", "|", "c"), "Vmatrix": ("‖", "‖", "c"), "cases": ("{", "", "l"),
    "dcases": ("{", "", "l"), "rcases": ("", "}", "l"),
    "aligned": ("", "", "rl"), "align": ("", "", "rl"), "split": ("", "", "rl"),
    "alignedat": ("", "", "rl"), "gathered": ("", "", "c"), "gather": ("", "", "c"),
    "eqnarray": ("", "", "rcl"),
}
_LEFT_RIGHT_DELIMS = {"(": "(", ")": ")", "[": "[", "]": "]", r"\{": "{", r"\}": "}", "|": "|",
                      r"\|": "‖", r"\Vert": "‖", r"\vert": "|", r"\lbrace": "{", r"\rbrace": "}", ".": ""}


@dataclass
class Grid:
    env: str
    rows: list[list[str]]
    align: str
    left: str
    right: str


def _find_env_end(s: str, name: str, start: int) -> tuple[int, int]:
    """Return (body_end, after_end) for the environment opened before `start` (handles nesting)."""
    depth = 1
    pat = re.compile(r"\\(begin|end)\{" + re.escape(name) + r"\}")
    for m in pat.finditer(s, start):
        depth += 1 if m.group(1) == "begin" else -1
        if depth == 0:
            return m.start(), m.end()
    raise MathRenderError(f"unterminated environment {name}")


def _split_top(s: str, sep: str) -> list[str]:
    parts, depth, i, cur = [], 0, 0, []
    env_depth = 0
    while i < len(s):
        if s.startswith(r"\begin{", i):
            env_depth += 1
        elif s.startswith(r"\end{", i):
            env_depth -= 1
        c = s[i]
        if c == "\\" and sep == r"\\" and s.startswith(r"\\", i) and depth == 0 and env_depth == 0:
            parts.append("".join(cur))
            cur = []
            i += 2
            # optional spacing argument like \\[4pt]
            if i < len(s) and s[i] == "[":
                close = s.find("]", i)
                i = close + 1 if close != -1 else i
            continue
        if c == "\\":
            cur.append(s[i:i + 2])
            i += 2
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
        elif c == sep and depth == 0 and env_depth == 0:
            parts.append("".join(cur))
            cur = []
            i += 1
            continue
        cur.append(c)
        i += 1
    parts.append("".join(cur))
    return parts


def _parse_grid(env: str, body: str) -> Grid:
    left, right, align = _GRID_ENVS[env]
    body = body.strip()
    if env in ("array", "alignedat"):
        body = body.lstrip()
        if body.startswith("{"):
            end = _match_brace(body, 0)
            spec = body[1:end]
            body = body[end + 1:]
            if env == "array":
                align = "".join(ch for ch in spec if ch in "lcr") or "c"
    rows = [_split_top(row, "&") for row in _split_top(body, r"\\")]
    while rows and len(rows) > 1 and all(not cell.strip() for cell in rows[-1]):
        rows.pop()
    if not rows:
        raise MathRenderError("empty environment")
    if len(rows) > 40 or max(len(r) for r in rows) > 20:
        raise MathRenderError("environment too large")
    return Grid(env, rows, align, left, right)


def segment(s: str) -> list:
    """Split top-level content into mathtext strings and Grid objects."""
    out: list = []
    i, start, depth = 0, 0, 0
    while i < len(s):
        c = s[i]
        if c == "\\":
            m = _ENV_BEGIN.match(s, i)
            if m:
                name = m.group(1)
                if name not in _GRID_ENVS:
                    raise MathRenderError(f"unsupported environment {name}")
                if depth != 0:
                    raise MathRenderError("environment nested inside a group")
                body_end, after = _find_env_end(s, name, m.end())
                grid = _parse_grid(name, s[m.end():body_end])
                text = s[start:i]
                # absorb a surrounding \left( ... \right) pair into the grid's delimiters
                lm = re.search(r"\\left\s*(\\\{|\\\||\\[A-Za-z]+|[()\[\]|.])\s*$", text)
                if lm:
                    rm = re.match(r"\s*\\right\s*(\\\}|\\\||\\[A-Za-z]+|[()\[\]|.])", s[after:])
                    if rm and lm.group(1) in _LEFT_RIGHT_DELIMS and rm.group(1) in _LEFT_RIGHT_DELIMS:
                        text = text[:lm.start()]
                        grid.left = grid.left or _LEFT_RIGHT_DELIMS[lm.group(1)]
                        grid.right = grid.right or _LEFT_RIGHT_DELIMS[rm.group(1)]
                        after += rm.end()
                if text.strip():
                    out.append(text)
                out.append(grid)
                i = start = after
                continue
            if s.startswith(r"\end{", i):
                raise MathRenderError("unexpected \\end")
            i += 2
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth < 0:
                raise MathRenderError("unbalanced braces")
        i += 1
    if depth != 0:
        raise MathRenderError("unbalanced braces")
    if s[start:].strip():
        out.append(s[start:])
    return out


# ---------------------------------------------------------------- rendering primitives

SCRIPT_SHRINK = 0.78  # mathtext uses 0.7; larger scripts stay readable at watch size


def _get_parser():
    global _parser
    if _parser is None:
        import matplotlib._mathtext as _mt
        from matplotlib.mathtext import MathTextParser

        # Module-level constant read at layout time. Wisp is the only mathtext user in this process
        # (plots use plain text labels), so changing it here is contained.
        _mt.SHRINK_FACTOR = SCRIPT_SHRINK
        _parser = MathTextParser("agg")
    return _parser


def _mathtext(expr: str) -> Piece:
    expr = expr.strip()
    if not expr:
        return Piece.empty()
    # A stray "&" or "\\" in a run (outside an environment) is not meaningful in mathtext.
    expr = re.sub(r"(?<!\\)&", " ", expr).replace(r"\\", " ")
    import matplotlib
    from matplotlib.font_manager import FontProperties

    with matplotlib.rc_context({"mathtext.fontset": "dejavusans", "mathtext.default": "it"}):
        try:
            result = _get_parser().parse(f"${expr}$", dpi=DPI, prop=FontProperties(size=BODY_PT))
        except Exception as exc:  # mathtext raises ValueError / ParseFatalException
            raise MathRenderError("mathtext could not parse the formula") from exc
    img = np.asarray(result.image, dtype=np.float32) / 255.0
    descent = int(round(result.depth))
    descent = min(max(descent, 0), img.shape[0])
    return Piece(img, img.shape[0] - descent, descent)


def hcat(pieces: list[Piece], gap: int = 0) -> Piece:
    pieces = [p for p in pieces if p.width > 0]
    if not pieces:
        return Piece.empty()
    asc = max(p.ascent for p in pieces)
    desc = max(p.descent for p in pieces)
    width = sum(p.width for p in pieces) + gap * (len(pieces) - 1)
    out = np.zeros((asc + desc, width), np.float32)
    x = 0
    for p in pieces:
        top = asc - p.ascent
        out[top:top + p.alpha.shape[0], x:x + p.width] = np.maximum(
            out[top:top + p.alpha.shape[0], x:x + p.width], p.alpha)
        x += p.width + gap
    return Piece(out, asc, desc)


def _supersampled(width: int, height: int, draw_fn, factor: int = 4) -> np.ndarray:
    big = Image.new("L", (max(1, width * factor), max(1, height * factor)), 0)
    draw_fn(ImageDraw.Draw(big), factor)
    small = big.resize((max(1, width), max(1, height)), Image.LANCZOS)
    return np.asarray(small, dtype=np.float32) / 255.0


def _delimiter(kind: str, height: int, side: str) -> np.ndarray:
    """Draw a stretched delimiter of the given pixel height as an alpha array."""
    if not kind:
        return np.zeros((height, 0), np.float32)
    w_stroke = STROKE
    mirror = kind in ")]}"  # closing glyphs are mirrored opening ones, whichever side they sit on
    if mirror:
        kind = {")": "(", "]": "[", "}": "{"}[kind]
    if kind == "(":
        width = max(int(0.42 * EM), 2 * w_stroke + 6)
    elif kind in "[]":
        width = max(int(0.36 * EM), 2 * w_stroke + 4)
    elif kind in "{}":
        width = max(int(0.5 * EM), 2 * w_stroke + 8)
    elif kind in ("|", "‖"):
        width = (w_stroke * 3 if kind == "‖" else w_stroke) + int(0.2 * EM)
    else:
        raise MathRenderError("unknown delimiter")

    def draw(d: ImageDraw.ImageDraw, f: int):
        sw = w_stroke * f
        W, H = width * f, height * f
        inset = sw // 2 + f
        if kind == "(":
            # A quadratic bezier bow from top-right through the left edge to bottom-right.
            pts = []
            for t in [k / 120 for k in range(121)]:
                x0, y0 = W - inset, inset
                x1, y1 = 2 * inset - (W - inset), H / 2  # bow reaches x = inset at t = 0.5
                x2, y2 = W - inset, H - inset
                bx = (1 - t) ** 2 * x0 + 2 * (1 - t) * t * x1 + t * t * x2
                by = (1 - t) ** 2 * y0 + 2 * (1 - t) * t * y1 + t * t * y2
                pts.append((bx, by))
            d.line(pts, fill=255, width=sw, joint="curve")
        elif kind == "[":
            x = inset + sw // 2
            d.line([(W - f, inset), (x, inset), (x, H - inset), (W - f, H - inset)], fill=255, width=sw, joint="curve")
        elif kind == "{":
            mid = H / 2
            xm, xr, xt = W * 0.5, W - inset, inset
            r = min(W * 0.4, H / 6)

            def q(p0, p1, p2, n=40):
                return [((1 - t) ** 2 * p0[0] + 2 * (1 - t) * t * p1[0] + t * t * p2[0],
                         (1 - t) ** 2 * p0[1] + 2 * (1 - t) * t * p1[1] + t * t * p2[1])
                        for t in [k / n for k in range(n + 1)]]

            pts = (q((xr, inset), (xm, inset), (xm, inset + r))
                   + [(xm, mid - r)]
                   + q((xm, mid - r), (xm, mid), (xt, mid))
                   + q((xt, mid), (xm, mid), (xm, mid + r))
                   + [(xm, H - inset - r)]
                   + q((xm, H - inset - r), (xm, H - inset), (xr, H - inset)))
            d.line(pts, fill=255, width=sw, joint="curve")
        elif kind == "|":
            x = W / 2
            d.line([(x, inset), (x, H - inset)], fill=255, width=sw)
        elif kind == "‖":
            for x in (W / 2 - sw, W / 2 + sw):
                d.line([(x, inset), (x, H - inset)], fill=255, width=sw)

    arr = _supersampled(width, height, draw)
    return arr[:, ::-1].copy() if mirror else arr


def _render_grid(grid: Grid) -> Piece:
    cells = [[_render_run(cell) for cell in row] for row in grid.rows]
    ncols = max(len(r) for r in cells)
    for r in cells:
        r.extend(Piece.empty() for _ in range(ncols - len(r)))
    strut_a, strut_d = int(0.75 * EM), int(0.3 * EM)
    row_a = [max([strut_a] + [c.ascent for c in r]) for r in cells]
    row_d = [max([strut_d] + [c.descent for c in r]) for r in cells]
    col_w = [max(r[j].width for r in cells) for j in range(ncols)]
    row_gap = int(0.35 * EM)
    if grid.align == "rl" or grid.align == "rcl":
        pattern = grid.align
        aligns = [pattern[j % len(pattern)] for j in range(ncols)]
        col_gap = [0 if pattern[j % len(pattern)] == "r" else int(0.9 * EM) for j in range(ncols)]
    else:
        aligns = [grid.align[j] if j < len(grid.align) else grid.align[-1] for j in range(ncols)]
        col_gap = [int(0.9 * EM) if grid.env not in ("cases", "dcases", "rcases") else int(1.0 * EM)] * ncols
    width = sum(col_w) + sum(col_gap[:-1])
    height = sum(row_a) + sum(row_d) + row_gap * (len(cells) - 1)
    body = np.zeros((height, max(width, 1)), np.float32)
    y = 0
    for ri, r in enumerate(cells):
        x = 0
        for j, c in enumerate(r):
            if aligns[j] == "r":
                cx = x + col_w[j] - c.width
            elif aligns[j] == "l":
                cx = x
            else:
                cx = x + (col_w[j] - c.width) // 2
            top = y + row_a[ri] - c.ascent
            if c.width:
                body[top:top + c.alpha.shape[0], cx:cx + c.width] = np.maximum(
                    body[top:top + c.alpha.shape[0], cx:cx + c.width], c.alpha)
            x += col_w[j] + (col_gap[j] if j < ncols - 1 else 0)
        y += row_a[ri] + row_d[ri] + row_gap
    pad_v = int(0.12 * EM)
    total_h = height + 2 * pad_v
    inner_gap = int(0.12 * EM)
    left = _delimiter(grid.left, total_h, "left")
    right = _delimiter(grid.right, total_h, "right")
    body_p = np.zeros((total_h, body.shape[1]), np.float32)
    body_p[pad_v:pad_v + height] = body
    parts = [left]
    if left.shape[1]:
        parts.append(np.zeros((total_h, inner_gap), np.float32))
    parts.append(body_p)
    if right.shape[1]:
        parts.append(np.zeros((total_h, inner_gap), np.float32))
    parts.append(right)
    arr = np.concatenate(parts, axis=1)
    # centre the grid on the math axis
    ascent = total_h // 2 + AXIS
    descent = total_h - ascent
    if descent < 0:
        ascent, descent = total_h, 0
    return Piece(arr, ascent, descent)


def _render_run(expr: str) -> Piece:
    pieces = []
    for seg in segment(expr):
        if isinstance(seg, Grid):
            pieces.append(_render_grid(seg))
        else:
            pieces.append(_mathtext(seg))
    return hcat(pieces, gap=int(0.22 * EM))


def _to_png(piece: Piece) -> RenderedMath:
    if piece.width == 0 or piece.alpha.shape[0] == 0 or float(piece.alpha.max()) <= 0.0:
        raise MathRenderError("formula rendered empty")
    a = piece.alpha
    # trim fully transparent columns at the sides (mathtext adds a little slack)
    cols = np.where(a.max(axis=0) > 0.0)[0]
    a = a[:, cols[0]:cols[-1] + 1]
    descent = piece.descent
    h, w = a.shape
    out_w = w + 2 * PAD
    out_h = h + 2 * PAD
    extra_w = (-out_w) % SCALE
    extra_h = (-out_h) % SCALE
    out_w += extra_w
    out_h += extra_h
    if out_w * out_h > MAX_PIXELS:
        raise MathRenderError("formula too large")
    alpha = np.zeros((out_h, out_w), np.float32)
    top = PAD + extra_h  # extra rows go on top so the baseline offset stays exact
    left = PAD + extra_w // 2
    alpha[top:top + h, left:left + w] = a
    rgba = np.zeros((out_h, out_w, 4), np.uint8)
    rgba[..., 3] = np.clip(np.round(alpha * 255.0), 0, 255).astype(np.uint8)
    buf = io.BytesIO()
    Image.fromarray(rgba, "RGBA").save(buf, format="PNG", optimize=True)
    return RenderedMath(buf.getvalue(), out_w, out_h, descent + PAD)


def render(latex: str) -> RenderedMath:
    if not isinstance(latex, str) or not latex.strip():
        raise MathRenderError("empty formula")
    if len(latex) > MAX_LATEX_CHARS:
        raise MathRenderError("formula too long")
    with _lock:
        s = preprocess(latex)
        s = _upright_digits(_display_fractions(s))
        return _to_png(_render_run(s))
