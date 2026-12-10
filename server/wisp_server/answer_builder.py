"""Turn validated model output into the contract's Answer (schema v1), rendering math and plots."""
from __future__ import annotations

import logging
import re

from . import SCHEMA_VERSION, latex_plain, mathrender, plotrender
from .assets import AssetStore
from .model_schema import MCode, MMath, MOutput, MParagraph, MPlotBlock

log = logging.getLogger("wisp.answer")
TITLE_MAX = 60
LANG = re.compile(r"^[a-z]{2,3}(-[A-Za-z0-9]{2,8})?$")


class AnswerBuilder:
    def __init__(self, assets: AssetStore):
        self.assets = assets
        self.asset_ids: set[str] = set()
        self._math_cache: dict[str, dict | None] = {}

    # ------------------------------------------------------------ assets
    def _asset(self, aid: str, png: bytes, width: float, height: float, scale: int, baseline: float,
               template: bool) -> dict:
        self.asset_ids.add(aid)
        return {"id": aid, "url": f"/v1/assets/{aid}", "width": round(width, 3), "height": round(height, 3),
                "scale": scale, "baseline": round(baseline, 3), "template": template, "bytes": len(png)}

    def math_asset(self, latex: str) -> dict | None:
        if latex in self._math_cache:
            cached = self._math_cache[latex]
            if cached:
                self.asset_ids.add(cached["id"])
            return cached
        try:
            r = mathrender.render(latex)
        except Exception:  # noqa: BLE001 - one bad formula must never fail the answer
            log.info("formula render failed; publishing plain fallback")
            self._math_cache[latex] = None
            return None
        aid = self.assets.put(r.png)
        s = mathrender.SCALE
        asset = self._asset(aid, r.png, r.width_px / s, r.height_px / s, s, r.baseline_px / s, True)
        self._math_cache[latex] = asset
        return asset

    def math(self, latex: str, plain: str | None) -> dict:
        latex = latex.strip()
        plain = " ".join((plain or "").split()) or latex_plain.to_plain(latex) or latex
        return {"type": "math", "latex": latex, "plain": plain, "asset": self.math_asset(latex)}

    def figure(self, spec: dict, caption: str, alt: str) -> dict:
        r = plotrender.render(spec)
        aid = self.assets.put(r.png)
        return {"type": "figure", "asset": self._asset(aid, r.png, r.width_pt, r.height_pt, r.scale, 0.0, False),
                "caption": caption.strip(), "alt": alt.strip() or caption.strip()}

    # ------------------------------------------------------------ structure
    def inlines(self, items) -> list[dict]:
        out = []
        for i in items:
            if i.type == "text":
                if i.value:
                    out.append({"type": "text", "text": i.value})
            elif i.value.strip():
                out.append(self.math(i.value, i.plain))
        _space_inlines(out)
        return out

    def block(self, b) -> dict | None:
        if isinstance(b, MParagraph):
            inl = self.inlines(b.inlines)
            if not inl:
                return None
            step = b.step if b.step is not None and 0 < b.step < 1000 else None
            return {"type": "paragraph", "step": step, "inlines": inl}
        if isinstance(b, MMath):
            return self.math(b.latex, b.plain) if b.latex.strip() else None
        if isinstance(b, MCode):
            if not b.code.strip():
                return None
            lang = (b.language or "").strip().lower() or None
            return {"type": "code", "language": lang, "code": b.code.replace("\r\n", "\n")}
        if isinstance(b, MPlotBlock):
            try:
                return self.figure(b.plot.model_dump(), b.caption, b.alt)
            except Exception as exc:  # noqa: BLE001 - invalid plot data degrades to text, never junk
                # PlotError reasons contain only fixed validation text. Renderer errors may echo input.
                reason = str(exc) if isinstance(exc, plotrender.PlotError) else type(exc).__name__
                log.info("plot dropped: %s", reason)
                text = " ".join(x for x in (b.caption.strip(), b.alt.strip()) if x) or "Figure unavailable."
                return {"type": "paragraph", "step": None,
                        "inlines": [{"type": "text", "text": f"[Figure not drawn] {text}"}]}
        return None

    def build(self, out: MOutput, *, model: str, inference_mode: str, default_language: str = "en") -> dict:
        items = []
        for it in out.items:
            conclusion = self.inlines(it.conclusion)
            if not conclusion:
                from .model_schema import ModelOutputError

                raise ModelOutputError("empty conclusion")
            blocks = [b for b in (self.block(b) for b in it.blocks) if b is not None]
            label = (it.label or "").strip() or None
            items.append({"label": label, "conclusion": conclusion, "blocks": blocks})
        language = out.language.strip().lower()
        if not LANG.match(language):
            language = default_language
        notice = (out.notice or "").strip() or None
        return {
            "schema_version": SCHEMA_VERSION,
            "language": language,
            "title": make_title(out.title, items),
            "notice": notice,
            "model": model,
            "inference_mode": inference_mode,
            "items": items,
        }


def _space_inlines(inlines: list[dict]) -> None:
    """Models often write "equation." directly followed by a math inline; keep a word gap between
    text and math so clients that lay inlines side by side do not glue them together."""
    for a, b in zip(inlines, inlines[1:]):
        if a["type"] == "text" and b["type"] == "math":
            if a["text"] and not a["text"][-1].isspace() and a["text"][-1] not in "([{“‘\"'":
                a["text"] += " "
        elif a["type"] == "math" and b["type"] == "text":
            if b["text"] and b["text"][0].isalnum():
                b["text"] = " " + b["text"]
        elif a["type"] == "math" and b["type"] == "math":
            pass


def inline_plain(inlines: list[dict]) -> str:
    return "".join(i["text"] if i["type"] == "text" else i["plain"] for i in inlines).strip()


def make_title(model_title: str, items: list[dict]) -> str:
    title = " ".join((model_title or "").split())
    if not title:
        parts = []
        for it in items:
            c = inline_plain(it["conclusion"])
            parts.append(f"{it['label']}: {c}" if it["label"] else c)
        title = " · ".join(parts)
    if len(title) > TITLE_MAX:
        title = title[:TITLE_MAX - 1].rstrip() + "…"
    return title or "Answer"


def answer_to_plain(answer: dict) -> str:
    """Plain form of a previous answer, used as conversation context for follow-ups."""
    lines = []
    if answer.get("notice"):
        lines.append(f"Notice: {answer['notice']}")
    for it in answer.get("items", []):
        head = f"Question {it['label']}" if it.get("label") else "Reply"
        lines.append(f"{head}. Answer: {inline_plain(it['conclusion'])}")
        for b in it.get("blocks", []):
            t = b.get("type")
            if t == "paragraph":
                prefix = f"Step {b['step']}. " if b.get("step") else ""
                lines.append(prefix + inline_plain(b["inlines"]))
            elif t == "math":
                lines.append(b["plain"])
            elif t == "code":
                lines.append(f"```{b.get('language') or ''}\n{b['code'].rstrip()}\n```")
            elif t == "figure":
                lines.append(f"[Figure: {b['caption']}]")
    return "\n".join(lines)


def build_answer(out: MOutput, assets: AssetStore, *, model: str, inference_mode: str,
                 default_language: str = "en") -> tuple[dict, set[str]]:
    builder = AnswerBuilder(assets)
    answer = builder.build(out, model=model, inference_mode=inference_mode, default_language=default_language)
    return answer, builder.asset_ids
