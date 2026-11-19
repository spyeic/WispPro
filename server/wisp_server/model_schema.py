"""The schema the *model* fills (passed to `codex exec --output-schema`).

It differs from the client-facing Answer: the model writes LaTeX strings and plot data; the
server renders them. OpenAI strict structured output requires every property to be listed in
`required` and `additionalProperties: false` everywhere, so optional values are nullable instead.
Only keywords strict mode accepts are used (type, enum, anyOf, items, properties, required,
additionalProperties, description).
"""
from __future__ import annotations

import json
from typing import Annotated, Literal, Union

from pydantic import BaseModel, ConfigDict, Field, ValidationError

MAX_ITEMS = 60
MAX_BLOCKS = 80
MAX_INLINES = 60
MAX_TEXT = 6000
MAX_CODE = 20000
MAX_OUTPUT_BYTES = 600_000


def _obj(properties: dict, description: str | None = None) -> dict:
    schema = {"type": "object", "properties": properties, "required": list(properties),
              "additionalProperties": False}
    if description:
        schema["description"] = description
    return schema


_STR = {"type": "string"}
_NSTR = {"type": ["string", "null"]}
_NNUM = {"type": ["number", "null"]}

INLINE = _obj({
    "type": {"type": "string", "enum": ["text", "math"]},
    "value": {"type": "string", "description": "Plain text for type=text; LaTeX (no $ delimiters) for type=math."},
    "plain": {"type": ["string", "null"],
              "description": "type=math: readable plain-text form such as x^2, sqrt(x), (a+b)/(c+d). type=text: null."},
})

PLOT = _obj({
    "x_label": _STR, "y_label": _STR, "x_unit": _NSTR, "y_unit": _NSTR,
    "x_min": _NNUM, "x_max": _NNUM, "y_min": _NNUM, "y_max": _NNUM,
    "series": {"type": "array", "items": _obj({
        "name": _NSTR,
        "style": {"type": "string", "enum": ["line", "points", "line_points"]},
        "points": {"type": "array", "items": _obj({"x": {"type": "number"}, "y": {"type": "number"}})},
    })},
    "annotations": {"type": "array", "items": _obj({"x": {"type": "number"}, "y": {"type": "number"}, "text": _STR})},
}, "Coordinate plot data. The server draws it; never write code for it.")

BLOCK = {"anyOf": [
    _obj({"type": {"type": "string", "enum": ["paragraph"]},
          "step": {"type": ["integer", "null"], "description": "Step number shown before the paragraph, or null."},
          "inlines": {"type": "array", "items": INLINE}}),
    _obj({"type": {"type": "string", "enum": ["math"]}, "latex": _STR, "plain": _STR}),
    _obj({"type": {"type": "string", "enum": ["code"]}, "language": _NSTR,
          "code": {"type": "string", "description": "Verbatim code with indentation and newlines."}}),
    _obj({"type": {"type": "string", "enum": ["plot"]}, "caption": _STR, "alt": _STR, "plot": PLOT}),
]}

ITEM = _obj({
    "label": {"type": ["string", "null"], "description": "Question number as printed (\"1\", \"3(b)\"), or null."},
    "conclusion": {"type": "array", "items": INLINE, "description": "The final answer, short. Never empty."},
    "blocks": {"type": "array", "items": BLOCK, "description": "Only the necessary explanation, in reading order."},
})

MODEL_OUTPUT_SCHEMA = _obj({
    "language": {"type": "string", "description": "Language of the answer, e.g. en or zh."},
    "title": {"type": "string", "description": "At most 60 characters, plain text, e.g. '1: x = 5 · 2: B'."},
    "notice": {"type": ["string", "null"], "description": "What is wrong with the input (blurry, cropped, missing part), or null."},
    "needs_earlier_images": {"type": "boolean",
                             "description": "True only if answering requires earlier images that are no longer attached."},
    "items": {"type": "array", "items": ITEM},
})


def schema_json() -> str:
    return json.dumps(MODEL_OUTPUT_SCHEMA, indent=2, ensure_ascii=False)


# ---------------------------------------------------------------- validation (pydantic mirror)

class _M(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=False)


class MInline(_M):
    type: Literal["text", "math"]
    value: str = Field(max_length=MAX_TEXT)
    plain: str | None = Field(default=..., max_length=MAX_TEXT)


class MPoint(_M):
    x: float
    y: float


class MSeries(_M):
    name: str | None
    style: Literal["line", "points", "line_points"]
    points: list[MPoint]


class MAnnotation(_M):
    x: float
    y: float
    text: str


class MPlot(_M):
    x_label: str
    y_label: str
    x_unit: str | None
    y_unit: str | None
    x_min: float | None
    x_max: float | None
    y_min: float | None
    y_max: float | None
    series: list[MSeries]
    annotations: list[MAnnotation]


class MParagraph(_M):
    type: Literal["paragraph"]
    step: int | None
    inlines: list[MInline] = Field(max_length=MAX_INLINES)


class MMath(_M):
    type: Literal["math"]
    latex: str = Field(max_length=MAX_TEXT)
    plain: str = Field(max_length=MAX_TEXT)


class MCode(_M):
    type: Literal["code"]
    language: str | None
    code: str = Field(max_length=MAX_CODE)


class MPlotBlock(_M):
    type: Literal["plot"]
    caption: str = Field(max_length=400)
    alt: str = Field(max_length=600)
    plot: MPlot


MBlock = Annotated[Union[MParagraph, MMath, MCode, MPlotBlock], Field(discriminator="type")]


class MItem(_M):
    label: str | None = Field(max_length=40)
    conclusion: list[MInline] = Field(max_length=MAX_INLINES)
    blocks: list[MBlock] = Field(max_length=MAX_BLOCKS)


class MOutput(_M):
    language: str = Field(max_length=20)
    title: str = Field(max_length=400)
    notice: str | None = Field(max_length=2000)
    needs_earlier_images: bool
    items: list[MItem] = Field(max_length=MAX_ITEMS)


class ModelOutputError(ValueError):
    """The model's final message is not a usable answer (maps to invalid_model_output)."""


def parse_model_output(raw: str | bytes) -> MOutput:
    if isinstance(raw, bytes):
        if len(raw) > MAX_OUTPUT_BYTES:
            raise ModelOutputError("output too large")
        try:
            raw = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise ModelOutputError("output is not UTF-8") from None
    if len(raw) > MAX_OUTPUT_BYTES:
        raise ModelOutputError("output too large")
    text = raw.strip()
    # Tolerate a fenced block around the JSON, nothing else.
    if text.startswith("```"):
        text = text.split("\n", 1)[1] if "\n" in text else ""
        if text.rstrip().endswith("```"):
            text = text.rstrip()[:-3]
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        raise ModelOutputError("output is not JSON") from None
    try:
        out = MOutput.model_validate(data)
    except ValidationError as exc:
        raise ModelOutputError(f"output does not match the schema ({exc.error_count()} errors)") from None
    if not out.items:
        raise ModelOutputError("no items")
    for item in out.items:
        if not item.conclusion:
            raise ModelOutputError("an item has an empty conclusion")
        if not any(i.value.strip() for i in item.conclusion):
            raise ModelOutputError("an item has a blank conclusion")
    return out
