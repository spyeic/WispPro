"""Formula and plot rendering."""
from __future__ import annotations

import copy
import io
import json
import math

import numpy as np
import pytest
from PIL import Image

from wisp_server import latex_plain, mathrender, plotrender
from wisp_server.answer_builder import AnswerBuilder
from wisp_server.assets import AssetStore
from wisp_server.fake_samples import MAIN_SAMPLE
from wisp_server.fixtures import FIXTURES_DIR
from wisp_server.model_schema import MPlotBlock

FORMULAS = [
    r"\frac{a+b}{c+d}",
    r"x^{2^{n}}_{i_{j}} + e^{-x^2}",
    r"\sqrt{b^2 - 4ac} + \sqrt[3]{x}",
    r"\sum_{k=1}^{n} k^2 = \frac{n(n+1)(2n+1)}{6}",
    r"\int_0^{\infty} e^{-t}\,dt = 1",
    r"\alpha + \beta \cdot \gamma - \Delta \lambda \pi \sigma \theta \omega \Omega",
    r"A = \begin{pmatrix} 1 & -2 \\ 3 & 4 \end{pmatrix}",
    r"\begin{bmatrix} a & b & c \\ d & e & f \\ g & h & i \end{bmatrix}",
    r"\det \begin{vmatrix} 2 & 1 \\ 1 & 3 \end{vmatrix} = 5",
    r"\left( \begin{matrix} 1 & 0 \\ 0 & 1 \end{matrix} \right)",
    r"f(x) = \begin{cases} x^2, & x \ge 0 \\ -x, & x < 0 \end{cases}",
    r"\begin{aligned} 2x + 3 &= 13 \\ x &= 5 \end{aligned}",
    r"\begin{array}{cc} 1 & 2 \\ 3 & 4 \end{array}",
    r"\lim_{x \to 0} \frac{\sin x}{x} = 1, \quad \lvert x \rvert \le 3 \implies x \in [-3, 3]",
    r"P(A \mid B) = \frac{P(B \mid A)\,P(A)}{P(B)}",
    r"\text{profit} = \mathbf{v} \cdot \vec{w} + \hat{\beta}_1 + \bar{x} \approx 12.5",
    r"\boxed{x = 5}",
]


def decode(r: mathrender.RenderedMath):
    im = Image.open(io.BytesIO(r.png))
    return im, np.asarray(im)


@pytest.mark.parametrize("latex", FORMULAS)
def test_formulas_render_as_template_masks(latex):
    r = mathrender.render(latex)
    im, arr = decode(r)
    assert im.mode == "RGBA" and im.size == (r.width_px, r.height_px)
    assert r.width_px % 3 == 0 and r.height_px % 3 == 0
    assert (arr[..., :3] == 0).all(), "single colour (template) mask"
    alpha = arr[..., 3]
    assert alpha.max() == 255 and alpha[0].max() == 0 and alpha[-1].max() == 0  # padded, not clipped
    assert alpha[:, 0].max() == 0 and alpha[:, -1].max() == 0
    assert 0 < r.baseline_px < r.height_px


def test_sizes_for_17pt_body():
    x = mathrender.render("x")
    # an italic x at 17 pt is about 0.55 em (9-10 pt) tall plus 1 pt padding top and bottom, at 3x
    assert 10 <= x.height_px / 3 <= 16
    assert 20 <= mathrender.render("Ag").height_px / 3 <= 26  # full ascender + descender height
    frac = mathrender.render(r"\frac{1}{2}")
    assert frac.height_px > x.height_px * 1.6        # numerator and denominator are stacked full size
    # baseline: the fraction bar sits above the baseline, so its descent is larger than an x's
    assert frac.baseline_px > x.baseline_px


def test_matrix_centred_on_math_axis():
    m = mathrender.render(r"\begin{pmatrix} 1 \\ 2 \\ 3 \end{pmatrix}")
    h, base = m.height_px, m.baseline_px
    assert abs((h / 2) - (base + mathrender.AXIS)) < 6


def test_minus_is_distinct_from_hyphen_like_text():
    r = mathrender.render("-1")
    _, arr = decode(r)
    assert arr[..., 3].max() == 255


def test_bad_formula_raises():
    for bad in ["", r"\begin{tikzpicture}\end{tikzpicture}", r"\frac{1}{", "x" * 5000, r"\notacommand{x}"]:
        with pytest.raises(mathrender.MathRenderError):
            mathrender.render(bad)


def test_builder_sets_asset_null_on_failure(tmp_path):
    b = AnswerBuilder(AssetStore(tmp_path))
    good = b.math(r"\frac{1}{2}", None)
    bad = b.math(r"\begin{tikzpicture}\end{tikzpicture}", "")
    assert good["asset"]["template"] is True and good["asset"]["scale"] == 3 and good["plain"] == "1/2"
    assert bad["asset"] is None and bad["plain"]
    assert (tmp_path / f"{good['asset']['id']}.png").exists()


@pytest.mark.parametrize("latex,plain", [
    (r"\frac{a+b}{c+d}", "(a+b)/(c+d)"),
    (r"x^2", "x^2"),
    (r"\sqrt{x}", "sqrt(x)"),
    (r"x = \frac{-b \pm \sqrt{b^2-4ac}}{2a}", "x = (-b ± sqrt(b^2-4ac))/(2a)"),
    (r"\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}", "[[1, 2], [3, 4]]"),
    (r"\frac{dy}{dx}", "dy/dx"),
])
def test_plain_fallback(latex, plain):
    assert latex_plain.to_plain(latex) == plain


SPEC = {
    "x_label": "Quantity", "y_label": "Price", "x_unit": None, "y_unit": "$",
    "x_min": 0, "x_max": 80, "y_min": 0, "y_max": 30,
    "series": [{"name": "Demand", "style": "line", "points": [{"x": q, "y": 28 - 0.4 * q} for q in range(0, 71, 10)]},
               {"name": "Supply", "style": "line_points", "points": [{"x": q, "y": 2 + 0.25 * q} for q in range(0, 81, 10)]}],
    "annotations": [{"x": 40, "y": 12, "text": "(40, 12)"}],
}


def test_plot_renders_opaque_png():
    r = plotrender.render(SPEC)
    im = Image.open(io.BytesIO(r.png))
    assert im.size == (r.width_pt * r.scale, r.height_pt * r.scale)
    assert im.mode == "RGB"
    assert r.width_pt == 200 and r.scale == 4


def test_plot_is_deterministic():
    assert plotrender.render(SPEC).png == plotrender.render(SPEC).png


ECON_SPEC = {
    **SPEC,
    "regions": [{"vertices": [{"x": 0, "y": 2}, {"x": 40, "y": 12}, {"x": 0, "y": 12}],
                 "label": " PS ", "label_at": {"x": 12, "y": 9}}],
    "guides": [{"x": 40, "y": 12, "x_label": " Q* ", "y_label": "P*"}],
    "show_numeric_ticks": False,
    "label_curves": True,
}


def test_economics_plot_builds_figure(tmp_path):
    block = MPlotBlock.model_validate({"type": "plot", "caption": "Market", "alt": "Shaded area", "plot": ECON_SPEC})
    spec = block.plot.model_dump()
    validated = plotrender.validate(spec)
    assert validated["regions"][0]["label"] == "PS"
    assert validated["regions"][0]["label_at"] == (12, 9)
    assert validated["guides"][0] == {"x": 40.0, "y": 12.0, "x_label": "Q*", "y_label": "P*"}
    assert validated["show_numeric_ticks"] is False and validated["label_curves"] is True
    builder = AnswerBuilder(AssetStore(tmp_path))
    figure = builder.block(block)
    assert figure["type"] == "figure"
    png = (tmp_path / f"{figure['asset']['id']}.png").read_bytes()
    assert png == plotrender.render(spec).png
    assert Image.open(io.BytesIO(png)).size == (800, 640)


@pytest.mark.parametrize("field", ["regions", "guides", "show_numeric_ticks", "label_curves"])
def test_economics_plot_features_can_be_enabled_independently(field):
    assert plotrender.render({**SPEC, field: ECON_SPEC[field]}).png != plotrender.render(SPEC).png


def test_economics_geometry_contributes_to_auto_ranges():
    spec = {**ECON_SPEC, "x_max": None, "y_max": None,
            "regions": [{"label": "CS", "vertices": [{"x": 0, "y": 0}, {"x": 100, "y": 0}, {"x": 0, "y": 32}]}],
            "guides": [{"x": 51, "y": 42, "x_label": None, "y_label": None}]}
    validated = plotrender.validate(spec)
    assert validated["x_range"][1] > 100
    assert validated["y_range"][1] > 42


def test_legacy_plot_matches_shared_png_with_neutral_fields():
    block = next(b for i in MAIN_SAMPLE["items"] for b in i["blocks"] if b["type"] == "plot")
    task = json.loads((FIXTURES_DIR / "sample_task_completed.json").read_text())["task"]
    asset = next(b["asset"] for i in task["answer"]["items"] for b in i["blocks"] if b["type"] == "figure")
    png = (FIXTURES_DIR / "assets" / f"{asset['id']}.png").read_bytes()
    assert plotrender.render(block["plot"]).png == png
    assert plotrender.render(MPlotBlock.model_validate(block).plot.model_dump()).png == png
    assert plotrender.render({**block["plot"], "regions": [], "guides": [],
                              "show_numeric_ticks": True, "label_curves": False}).png == png


@pytest.mark.parametrize("field,invalid", [
    ("annotations", None),
    ("annotations", {"x": math.nan, "y": 2, "text": "point"}),
    ("regions", None),
    ("regions", {"vertices": [{"x": n, "y": 0} for n in range(3)], "label": "zero area"}),
    ("regions", {"vertices": [{"x": n, "y": n} for n in range(2)], "label": "too few"}),
    ("regions", {"vertices": [{"x": n, "y": n**2} for n in range(13)], "label": "too many"}),
    ("regions", {"vertices": [{"x": True, "y": 0}, {"x": 2, "y": 1}, {"x": 3, "y": 0}], "label": "bad vertex"}),
    ("guides", None),
    ("guides", {"x": 40, "y": math.inf}),
    ("guides", {"x": 40, "y": 10**500}),
    ("guides", {"x": "40", "y": 12}),
    ("guides", {"x": -40, "y": 12}),
])
def test_invalid_overlays_leave_valid_ones_intact(field, invalid):
    spec = {**ECON_SPEC, field: [invalid, *ECON_SPEC[field]]}
    assert plotrender.validate(spec) == plotrender.validate(ECON_SPEC)


@pytest.mark.parametrize("field,limit", [
    ("annotations", plotrender.MAX_ANNOTATIONS),
    ("regions", plotrender.MAX_REGIONS),
    ("guides", plotrender.MAX_GUIDES),
])
def test_plot_drops_surplus_overlays(field, limit):
    spec = {**ECON_SPEC, field: ECON_SPEC[field] * (limit + 1)}
    assert len(plotrender.validate(spec)[field]) == limit


@pytest.mark.parametrize("field", ["annotations", "regions", "guides"])
def test_plot_ignores_malformed_overlay_containers(field):
    assert plotrender.validate({**ECON_SPEC, field: {}})[field] == []


@pytest.mark.parametrize("position", [{"x": 12, "y": 31}, {"x": "12", "y": 9}])
def test_invalid_region_label_position_uses_centroid(position):
    region = {**ECON_SPEC["regions"][0], "label_at": position}
    validated = plotrender.validate({**ECON_SPEC, "regions": [region]})
    assert validated["regions"][0]["label"] == "PS"
    assert validated["regions"][0]["label_at"] is None


def test_plot_block_preserves_geometry_when_optional_labels_or_entries_are_invalid(tmp_path):
    spec = copy.deepcopy(ECON_SPEC)
    spec["annotations"][0]["text"] = "x" * 25
    spec["regions"][0]["label"] = "Deadweight loss"
    spec["regions"].insert(0, {"vertices": [{"x": "bad", "y": 0}], "label": "bad vertex"})
    spec["guides"][0]["x_label"] = "Employment level"
    spec["guides"].insert(0, {"x": None, "y": 12, "x_label": None, "y_label": None})
    block = MPlotBlock.model_validate({"type": "plot", "caption": "Market", "alt": "Shaded area", "plot": spec})
    validated = plotrender.validate(block.plot.model_dump())
    assert validated["annotations"] == [{"x": 40, "y": 12, "text": ""}]
    assert len(validated["regions"]) == 1
    assert validated["regions"] == [{"vertices": [(0, 2), (40, 12), (0, 12)],
                                     "center": pytest.approx((40 / 3, 26 / 3)), "label": None, "label_at": None}]
    assert validated["guides"] == [{"x": 40, "y": 12, "x_label": None, "y_label": "P*"}]
    assert AnswerBuilder(AssetStore(tmp_path)).block(block)["type"] == "figure"


@pytest.mark.parametrize("mutate", [
    lambda s: s.update(show_numeric_ticks=0),
    lambda s: s.update(label_curves="true"),
])
def test_economics_plot_validation(mutate):
    spec = copy.deepcopy(ECON_SPEC)
    mutate(spec)
    with pytest.raises(plotrender.PlotError):
        plotrender.render(spec)


@pytest.mark.parametrize("mutate", [
    lambda s: s.update(x_min=5, x_max=1),
    lambda s: s["series"][0]["points"].append({"x": math.nan, "y": 1}),
    lambda s: s["series"][0]["points"].append({"x": 1e20, "y": 1}),
    lambda s: s["series"][0].update(points=[{"x": i, "y": i} for i in range(600)]),
    lambda s: s.update(series=[]),
    lambda s: s.update(series=s["series"] * 4),
    lambda s: s["series"][0].update(style="bars"),
    lambda s: s["series"][0].update(points=[{"x": 1, "y": 1}]),
    lambda s: s.update(x_label="x" * 200),
    lambda s: s["series"][0]["points"].append({"x": "1", "y": 2}),
])
def test_plot_validation(mutate):
    spec = copy.deepcopy(SPEC)
    mutate(spec)
    with pytest.raises(plotrender.PlotError):
        plotrender.render(spec)


def test_figure_block(tmp_path):
    b = AnswerBuilder(AssetStore(tmp_path))
    fig = b.figure(SPEC, " Caption. ", "")
    assert fig["type"] == "figure" and fig["caption"] == "Caption." and fig["alt"] == "Caption."
    assert fig["asset"]["template"] is False and fig["asset"]["baseline"] == 0.0
    assert fig["asset"]["bytes"] == (tmp_path / f"{fig['asset']['id']}.png").stat().st_size


def test_chinese_plot_labels_have_glyphs():
    import warnings

    from matplotlib import font_manager

    if not ({"Heiti SC", "Arial Unicode MS", "PingFang SC", "Hiragino Sans GB"}
            & {f.name for f in font_manager.fontManager.ttflist}):
        pytest.skip("no CJK font installed")
    spec = {**SPEC, "x_label": "数量 Q", "y_label": "价格 P", "y_unit": "美元/单位",
            "series": [{**SPEC["series"][0], "name": "需求"}, {**SPEC["series"][1], "name": "供给"}],
            "annotations": [{"x": 40, "y": 12, "text": "均衡点"}]}
    with warnings.catch_warnings():
        warnings.simplefilter("error")  # matplotlib warns "Glyph ... missing from font(s)"
        plotrender.render(spec)


def test_inline_spacing_between_text_and_math(tmp_path):
    from wisp_server.model_schema import MInline

    b = AnswerBuilder(AssetStore(tmp_path))
    out = b.inlines([MInline(type="text", value="Substitute:", plain=None),
                     MInline(type="math", value="P=12", plain="P = 12"),
                     MInline(type="text", value="units", plain=None),
                     MInline(type="text", value="(", plain=None),
                     MInline(type="math", value="x", plain="x"),
                     MInline(type="text", value=", done", plain=None)])
    assert [i.get("text") for i in out] == ["Substitute: ", None, " units", "(", None, ", done"]
