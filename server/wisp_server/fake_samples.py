"""Fixed *model outputs* for INFERENCE_MODE=fake.

They are fed through the real pipeline (schema validation, formula rendering, plotting, storage),
so the apps see exactly what a real answer looks like. The main sample exercises everything the
watch must display; follow-ups get a different, shorter reply so a conversation visibly grows.
"""
from __future__ import annotations

import json
import math


def _parabola_points() -> list[dict]:
    pts = []
    for k in range(25):
        x = -1 + k * 0.25
        pts.append({"x": round(x, 4), "y": round(x * x - 4 * x - 1, 4)})
    return pts


def _t(text: str) -> dict:
    return {"type": "text", "value": text, "plain": None}


def _m(latex: str, plain: str) -> dict:
    return {"type": "math", "value": latex, "plain": plain}


CODE = '''def count_pairs(nums: list[int], target: int) -> int:
    """Count index pairs i < j with nums[i] + nums[j] <= target."""
    nums = sorted(nums)
    left, right = 0, len(nums) - 1
    pairs = 0
    while left < right:
        if nums[left] + nums[right] <= target:
            pairs += right - left  # nums[left] pairs with every element from left + 1 up to right, so count them all at once
            left += 1
        else:
            right -= 1
    return pairs


print(count_pairs([4, 1, 3, 2], 5))  # 4
'''

r1, r2 = 2 - math.sqrt(5), 2 + math.sqrt(5)

MAIN_SAMPLE = {
    "language": "en",
    "title": "1: x = 2 ± √5 · 2: det A = −2 · 3: O(n log n) · 4: True",
    "notice": "Question 4 is partly cut off at the bottom edge of image 3; the answer uses the visible statement.",
    "needs_earlier_images": False,
    "items": [
        {
            "label": "1",
            "conclusion": [_m(r"x_{1,2} = 2 \pm \sqrt{5}", "x_1,2 = 2 ± sqrt(5)"),
                           _t(" (about −0.236 and 4.236)")],
            "blocks": [
                {"type": "paragraph", "step": 1, "inlines": [
                    _t("Use the quadratic formula with "),
                    _m(r"a = 1,\ b = -4,\ c = -1", "a = 1, b = -4, c = -1"),
                    _t(":")]},
                {"type": "math", "latex": r"x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}",
                 "plain": "x = (-b ± sqrt(b^2 - 4ac)) / (2a)"},
                {"type": "paragraph", "step": 2, "inlines": [
                    _t("Substitute. The discriminant is "),
                    _m(r"(-4)^2 - 4 \cdot 1 \cdot (-1) = 20", "(-4)^2 - 4·1·(-1) = 20"),
                    _t(", and "), _m(r"\sqrt{20} = 2\sqrt{5}", "sqrt(20) = 2 sqrt(5)"), _t(":")]},
                {"type": "math", "latex": r"x = \frac{4 \pm 2\sqrt{5}}{2} = 2 \pm \sqrt{5}",
                 "plain": "x = (4 ± 2 sqrt(5)) / 2 = 2 ± sqrt(5)"},
                {"type": "paragraph", "step": 3, "inlines": [
                    _t("The parabola opens upward with its vertex at "),
                    _m(r"x_0 = -\frac{b}{2a} = 2", "x_0 = -b/(2a) = 2"),
                    _t(", where "), _m(r"f(x_0) = -5", "f(x_0) = -5"), _t(".")]},
                {"type": "plot", "caption": "The curve crosses the x-axis at 2 − √5 and 2 + √5; its minimum is (2, −5).",
                 "alt": "Parabola y = x² − 4x − 1 for x from −1 to 5, crossing the x-axis near −0.24 and 4.24, lowest point at (2, −5).",
                 "plot": {
                     "x_label": "x", "y_label": "y", "x_unit": None, "y_unit": None,
                     "x_min": -1.5, "x_max": 5.5, "y_min": -6.5, "y_max": 5.5,
                     "series": [{"name": None, "style": "line", "points": _parabola_points()}],
                     "annotations": [
                         {"x": round(r1, 4), "y": 0, "text": "−0.24"},
                         {"x": round(r2, 4), "y": 0, "text": "4.24"},
                         {"x": 2, "y": -5, "text": "(2, −5)"}],
                 }},
                {"type": "paragraph", "step": 4, "inlines": [
                    _t("The area enclosed by the curve and the x-axis is")]},
                {"type": "math",
                 "latex": r"\int_{2-\sqrt{5}}^{2+\sqrt{5}} \left| x^2 - 4x - 1 \right| \, dx = \frac{(x_2 - x_1)^3}{6} = \frac{20\sqrt{5}}{3} \approx 14.91",
                 "plain": "∫ from 2-sqrt(5) to 2+sqrt(5) of |x^2 - 4x - 1| dx = (x_2 - x_1)^3/6 = 20 sqrt(5)/3 ≈ 14.91"},
            ],
        },
        {
            "label": "2",
            "conclusion": [_m(r"\det A = -2", "det A = -2"), _t(", "),
                           _m(r"A^{-1} = \begin{pmatrix} -2 & 1 \\ \frac{3}{2} & -\frac{1}{2} \end{pmatrix}",
                              "A^-1 = [[-2, 1], [3/2, -1/2]]")],
            "blocks": [
                {"type": "math", "latex": r"A = \begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}",
                 "plain": "A = [[1, 2], [3, 4]]"},
                {"type": "paragraph", "step": 1, "inlines": [
                    _m(r"\det A = 1 \cdot 4 - 2 \cdot 3 = -2", "det A = 1·4 - 2·3 = -2"),
                    _t(", so A is invertible.")]},
                {"type": "paragraph", "step": 2, "inlines": [_t("Swap the diagonal, negate the off-diagonal, divide by the determinant:")]},
                {"type": "math",
                 "latex": r"A^{-1} = \frac{1}{\det A} \begin{pmatrix} d & -b \\ -c & a \end{pmatrix} = \frac{1}{-2} \begin{pmatrix} 4 & -2 \\ -3 & 1 \end{pmatrix} = \begin{pmatrix} -2 & 1 \\ \frac{3}{2} & -\frac{1}{2} \end{pmatrix}",
                 "plain": "A^-1 = (1/det A)·[[d, -b], [-c, a]] = (1/(-2))·[[4, -2], [-3, 1]] = [[-2, 1], [3/2, -1/2]]"},
                {"type": "paragraph", "step": 3, "inlines": [
                    _t("Check: "), _m(r"A A^{-1} = I_2", "A A^-1 = I_2"), _t(".")]},
            ],
        },
        {
            "label": "3",
            "conclusion": [_m(r"O(n \log n)", "O(n log n)"), _t(": sort, then move two pointers inward.")],
            "blocks": [
                {"type": "paragraph", "step": 1, "inlines": [
                    _t("After sorting, if "), _m(r"a_l + a_r \le t", "a_l + a_r ≤ t"),
                    _t(" then every index between l and r also pairs with l.")]},
                {"type": "code", "language": "python", "code": CODE},
                {"type": "paragraph", "step": 2, "inlines": [
                    _t("Sorting costs "), _m(r"O(n \log n)", "O(n log n)"),
                    _t("; the scan is "), _m(r"O(n)", "O(n)"), _t(".")]},
            ],
        },
        {
            "label": "4",
            "conclusion": [_t("True")],
            "blocks": [],
        },
    ],
}

# A problem set with main questions and lettered subparts, written as a worked solution: the
# working in math lines, then the answer line. Labels follow the prompt's two-level form "1(a)".
MULTIPART_SAMPLE = {
    "language": "en",
    "title": "Cubic extrema and drawing two balls",
    "notice": None,
    "needs_earlier_images": False,
    "items": [
        {
            "label": "1(a)",
            "conclusion": [_m(r"f'(x) = 3x^2 - 3", "f'(x) = 3x^2 - 3"), _t("; the critical points are "),
                           _m(r"x = -1", "x = -1"), _t(" and "), _m(r"x = 1", "x = 1"), _t(".")],
            "blocks": [
                {"type": "math", "latex": r"f'(x) = 3x^2 - 3", "plain": "f'(x) = 3x^2 - 3"},
                {"type": "math", "latex": r"3x^2 - 3 = 0", "plain": "3x^2 - 3 = 0"},
                {"type": "math", "latex": r"x = \pm 1", "plain": "x = ±1"},
            ],
        },
        {
            "label": "1(b)",
            "conclusion": [_t("The absolute maximum is 2, at "), _m(r"x = -1", "x = -1"), _t(" and "),
                           _m(r"x = 2", "x = 2"), _t("; the absolute minimum is −2, at "),
                           _m(r"x = -2", "x = -2"), _t(" and "), _m(r"x = 1", "x = 1"), _t(".")],
            "blocks": [
                {"type": "paragraph", "step": None, "inlines": [
                    _t("Compare f at the critical points and the endpoints of "),
                    _m(r"[-2, 2]", "[-2, 2]"), _t(":")]},
                {"type": "math", "latex": r"f(-2) = -8 + 6 = -2", "plain": "f(-2) = -8 + 6 = -2"},
                {"type": "math", "latex": r"f(-1) = -1 + 3 = 2", "plain": "f(-1) = -1 + 3 = 2"},
                {"type": "math", "latex": r"f(1) = 1 - 3 = -2", "plain": "f(1) = 1 - 3 = -2"},
                {"type": "math", "latex": r"f(2) = 8 - 6 = 2", "plain": "f(2) = 8 - 6 = 2"},
            ],
        },
        {
            "label": "2(a)",
            "conclusion": [_t("The probability that both balls are red is "),
                           _m(r"\frac{3}{10}", "3/10"), _t(" = 0.3.")],
            "blocks": [
                {"type": "math", "latex": r"P(R_1 \cap R_2) = \frac{3}{5} \cdot \frac{2}{4} = \frac{3}{10}",
                 "plain": "P(R1 and R2) = 3/5 · 2/4 = 3/10"},
            ],
        },
        {
            "label": "2(b)",
            "conclusion": [_t("The probability of at least one blue ball is "),
                           _m(r"\frac{7}{10}", "7/10"), _t(" = 0.7.")],
            "blocks": [
                {"type": "paragraph", "step": None, "inlines": [_t("Use the complement of “both red”:")]},
                {"type": "math", "latex": r"P(\text{at least one blue}) = 1 - \frac{3}{10} = \frac{7}{10}",
                 "plain": "P(at least one blue) = 1 - 3/10 = 7/10"},
            ],
        },
    ],
}

FOLLOWUP_SAMPLE_EN = {
    "language": "en",
    "title": "Step 2 explained",
    "notice": None,
    "needs_earlier_images": False,
    "items": [{
        "label": None,
        "conclusion": [_t("Step 2 puts a = 1, b = −4, c = −1 into the formula and simplifies the root.")],
        "blocks": [
            {"type": "paragraph", "step": 1, "inlines": [
                _t("The discriminant is "), _m(r"b^2 - 4ac = 16 + 4 = 20", "b^2 - 4ac = 16 + 4 = 20"), _t(".")]},
            {"type": "paragraph", "step": 2, "inlines": [
                _t("Since "), _m(r"20 = 4 \cdot 5", "20 = 4·5"), _t(", "),
                _m(r"\sqrt{20} = 2\sqrt{5}", "sqrt(20) = 2 sqrt(5)"), _t(". Divide both terms by 2:")]},
            {"type": "math", "latex": r"\frac{4 \pm 2\sqrt{5}}{2} = 2 \pm \sqrt{5}", "plain": "(4 ± 2 sqrt(5))/2 = 2 ± sqrt(5)"},
        ],
    }],
}

FOLLOWUP_SAMPLE_ZH = {
    "language": "zh",
    "title": "第 2 步说明",
    "notice": None,
    "needs_earlier_images": False,
    "items": [{
        "label": None,
        "conclusion": [_t("第 2 步把 a = 1, b = −4, c = −1 代入求根公式并化简根号。")],
        "blocks": [
            {"type": "paragraph", "step": 1, "inlines": [
                _t("判别式 "), _m(r"b^2 - 4ac = 16 + 4 = 20", "b^2 - 4ac = 16 + 4 = 20"), _t("。")]},
            {"type": "paragraph", "step": 2, "inlines": [
                _t("因为 "), _m(r"\sqrt{20} = 2\sqrt{5}", "sqrt(20) = 2 sqrt(5)"), _t("，分子分母同除以 2：")]},
            {"type": "math", "latex": r"\frac{4 \pm 2\sqrt{5}}{2} = 2 \pm \sqrt{5}", "plain": "(4 ± 2 sqrt(5))/2 = 2 ± sqrt(5)"},
        ],
    }],
}


def has_cjk(text: str | None) -> bool:
    return bool(text) and any("一" <= ch <= "鿿" for ch in text)


SAMPLES = {"main": MAIN_SAMPLE, "multipart": MULTIPART_SAMPLE}


def sample_for(is_followup: bool, text: str | None, sample: str | None = None) -> str:
    """`sample` names a first-turn sample in SAMPLES (default "main")."""
    if not is_followup:
        return json.dumps(SAMPLES.get(sample or "main", MAIN_SAMPLE), ensure_ascii=False)
    return json.dumps(FOLLOWUP_SAMPLE_ZH if has_cjk(text) else FOLLOWUP_SAMPLE_EN, ensure_ascii=False)
