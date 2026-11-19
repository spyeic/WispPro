"""Best-effort LaTeX -> readable plain text (x^2, sqrt(x), (a+b)/(c+d)).

Used when the model's `plain` is missing or unusable. Never raises on odd input.
"""
from __future__ import annotations

import re

SYMBOLS = {
    "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε",
    "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "θ", "iota": "ι", "kappa": "κ", "lambda": "λ",
    "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "rho": "ρ", "sigma": "σ", "tau": "τ", "upsilon": "υ",
    "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω", "Gamma": "Γ", "Delta": "Δ",
    "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ",
    "Omega": "Ω", "pm": "±", "mp": "∓", "times": "×", "cdot": "·", "div": "÷", "le": "≤", "leq": "≤",
    "ge": "≥", "geq": "≥", "neq": "≠", "ne": "≠", "approx": "≈", "equiv": "≡", "sim": "~",
    "infty": "∞", "to": "→", "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "implies": "⇒",
    "Leftrightarrow": "⇔", "iff": "⇔", "in": "∈", "notin": "∉", "subset": "⊂", "subseteq": "⊆",
    "cup": "∪", "cap": "∩", "emptyset": "∅", "forall": "∀", "exists": "∃", "partial": "∂",
    "nabla": "∇", "degree": "°", "circ": "°", "angle": "∠", "perp": "⊥", "parallel": "∥",
    "ldots": "...", "cdots": "...", "dots": "...", "neg": "¬", "land": "∧", "lor": "∨", "wedge": "∧",
    "vee": "∨", "propto": "∝", "ll": "≪", "gg": "≫", "mid": "|", "vert": "|", "lvert": "|",
    "rvert": "|", "Vert": "‖", "|": "‖", "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋",
    "lceil": "⌈", "rceil": "⌉", "int": "∫", "iint": "∬", "oint": "∮", "sum": "Σ", "prod": "Π",
    "ell": "ℓ", "hbar": "ħ", "Re": "Re", "Im": "Im", "prime": "'", "setminus": "\\", "mapsto": "↦",
    "{": "{", "}": "}", "%": "%", "$": "$", "&": "&", "#": "#", "_": "_",
    ",": " ", ";": " ", ":": " ", "!": "", " ": " ", "quad": "  ", "qquad": "   ",
}
FUNCS = {"sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh",
         "log", "ln", "lg", "exp", "det", "dim", "ker", "deg", "gcd", "max", "min", "sup", "inf", "lim",
         "arg", "Pr", "liminf", "limsup"}
DROP = {"left", "right", "displaystyle", "textstyle", "limits", "nolimits", "big", "Big", "bigg", "Bigg",
        "bigl", "bigr", "Bigl", "Bigr", "middle", "hline", "nonumber", "notag"}
UNWRAP_ONE = {"text", "mathrm", "mathbf", "mathit", "mathsf", "mathtt", "mathcal", "mathbb", "operatorname",
              "textbf", "textit", "boxed", "mbox", "hbox", "overline", "underline", "bar", "hat", "vec",
              "tilde", "dot", "ddot", "widehat", "overrightarrow", "cancel", "underbrace", "overbrace"}
ACCENT_SUFFIX = {"hat": "̂", "bar": "̄", "vec": "⃗", "dot": "̇", "tilde": "̃"}


def _wrap(s: str) -> str:
    s = s.strip()
    if re.fullmatch(r"-?[0-9.]+|[A-Za-zα-ωΑ-Ω]'?|[A-Za-z]+\([^()]*\)|[d∂][A-Za-zα-ω]", s):
        return s
    if s.startswith("(") and s.endswith(")") and _balanced(s[1:-1]):
        return s
    return f"({s})"


def _balanced(s: str) -> bool:
    depth = 0
    for c in s:
        depth += c == "("
        depth -= c == ")"
        if depth < 0:
            return False
    return depth == 0


class _Parser:
    def __init__(self, s: str):
        self.s, self.i = s, 0

    def peek(self) -> str:
        return self.s[self.i] if self.i < len(self.s) else ""

    def arg(self) -> str:
        while self.peek() == " ":
            self.i += 1
        c = self.peek()
        if not c:
            return ""
        if c == "{":
            depth, start = 0, self.i
            while self.i < len(self.s):
                ch = self.s[self.i]
                if ch == "\\":
                    self.i += 2
                    continue
                depth += ch == "{"
                depth -= ch == "}"
                self.i += 1
                if depth == 0:
                    break
            return convert(self.s[start + 1:self.i - 1])
        if c == "\\":
            m = re.match(r"\\([A-Za-z]+|.)", self.s[self.i:])
            self.i += m.end()
            name = m.group(1)
            return SYMBOLS.get(name, name)
        self.i += 1
        return c

    def optional(self) -> str | None:
        if self.peek() == "[":
            end = self.s.find("]", self.i)
            if end != -1:
                val = convert(self.s[self.i + 1:end])
                self.i = end + 1
                return val
        return None

    def run(self) -> str:
        out: list[str] = []
        while self.i < len(self.s):
            c = self.s[self.i]
            if c == "\\":
                m = re.match(r"\\([A-Za-z]+|.)", self.s[self.i:])
                self.i += m.end()
                name = m.group(1)
                if name in ("frac", "dfrac", "tfrac"):
                    num, den = self.arg(), self.arg()
                    out.append(f"{_wrap(num)}/{_wrap(den)}")
                elif name == "binom":
                    n, k = self.arg(), self.arg()
                    out.append(f"C({n}, {k})")
                elif name == "sqrt":
                    idx = self.optional()
                    body = self.arg()
                    out.append(f"root({idx}, {body})" if idx else f"sqrt({body})")
                elif name == "begin":
                    env = self.arg()
                    end_tag = "\\end{" + env + "}"
                    end = self.s.find(end_tag, self.i)
                    body = self.s[self.i:end if end != -1 else len(self.s)]
                    self.i = end + len(end_tag) if end != -1 else len(self.s)
                    out.append(_env(env, body))
                elif name == "end":
                    self.arg()
                elif name in DROP:
                    if name in ("left", "right") and self.peek() == ".":
                        self.i += 1
                elif name in UNWRAP_ONE:
                    inner = self.arg()
                    if name in ACCENT_SUFFIX and len(inner) == 1:
                        inner += ACCENT_SUFFIX[name]
                    elif name in ("underbrace", "overbrace") and self.peek() in "_^":
                        self.i += 1
                        self.arg()
                    out.append(inner)
                elif name in FUNCS:
                    out.append(name + (" " if self.peek().isalnum() else ""))
                elif name == "\\":
                    out.append("; ")
                elif name in SYMBOLS:
                    out.append(SYMBOLS[name])
                else:
                    out.append(name)
            elif c in "^_":
                self.i += 1
                a = self.arg()
                simple = len(a) == 1 or re.fullmatch(r"-?[0-9.]+|[A-Za-z]", a)
                out.append(c + (a if simple else f"({a})"))
            elif c in "{}":
                self.i += 1
            elif c == "~":
                out.append(" ")
                self.i += 1
            elif c == "-":
                out.append("-")
                self.i += 1
            else:
                out.append(c)
                self.i += 1
        return "".join(out)


def _split_rows(body: str) -> list[list[str]]:
    body = re.sub(r"^\{[^}]*\}", "", body.strip())  # array column spec
    rows = [r for r in re.split(r"\\\\", body) if r.strip()]
    return [[convert(cell) for cell in row.split("&")] for row in rows]


def _env(env: str, body: str) -> str:
    rows = _split_rows(body)
    if env in ("cases", "dcases"):
        return "{ " + "; ".join(" ".join(c.strip() for c in r if c.strip()) for r in rows) + " }"
    if env.startswith("align") or env in ("split", "gather", "gathered", "eqnarray"):
        return "; ".join(" ".join(c for c in r) for r in rows)
    inner = "[" + ", ".join("[" + ", ".join(r) + "]" for r in rows) + "]"
    if env == "vmatrix":
        return f"det{inner}"
    return inner


def convert(latex: str) -> str:
    try:
        s = latex.strip().strip("$")
        text = _Parser(s).run()
    except Exception:  # noqa: BLE001 - fallback must never fail
        text = re.sub(r"\\[A-Za-z]+", " ", latex)
        text = text.replace("{", "").replace("}", "")
    text = re.sub(r"\s+", " ", text).strip()
    text = re.sub(r"\s*([=<>≤≥≠≈±→⇒⇔])\s*", r" \1 ", text)
    text = re.sub(r"\s*,\s*", ", ", text)
    return re.sub(r"\s+", " ", text).strip()


def to_plain(latex: str) -> str:
    return convert(latex)
