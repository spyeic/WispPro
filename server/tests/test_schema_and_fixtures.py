"""Model-facing strict schema, and the shared fixtures' contract shape and freshness."""
from __future__ import annotations

import json
import re
from pathlib import Path

import pytest
from PIL import Image

from wisp_server.fake_samples import FOLLOWUP_SAMPLE_EN, FOLLOWUP_SAMPLE_ZH, MAIN_SAMPLE, MULTIPART_SAMPLE
from wisp_server.fixtures import FIXTURES_DIR, generate
from wisp_server.model_schema import MODEL_OUTPUT_SCHEMA, ModelOutputError, parse_model_output

UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
TS = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
ALLOWED_KEYWORDS = {"type", "properties", "required", "additionalProperties", "items", "enum", "anyOf", "description"}


def walk_schema(node, path="$"):
    assert set(node) <= ALLOWED_KEYWORDS, (path, set(node) - ALLOWED_KEYWORDS)
    if "anyOf" in node:
        for i, sub in enumerate(node["anyOf"]):
            walk_schema(sub, f"{path}.anyOf[{i}]")
        return
    t = node["type"]
    types = t if isinstance(t, list) else [t]
    if "object" in types:
        assert node["additionalProperties"] is False, path
        assert sorted(node["required"]) == sorted(node["properties"]), path
        for k, v in node["properties"].items():
            walk_schema(v, f"{path}.{k}")
    if "array" in types:
        walk_schema(node["items"], f"{path}[]")


def test_model_schema_is_strict_mode_compatible():
    walk_schema(MODEL_OUTPUT_SCHEMA)
    assert MODEL_OUTPUT_SCHEMA["type"] == "object"


@pytest.mark.parametrize("sample", [MAIN_SAMPLE, MULTIPART_SAMPLE, FOLLOWUP_SAMPLE_EN, FOLLOWUP_SAMPLE_ZH])
def test_fake_samples_validate(sample):
    parse_model_output(json.dumps(sample, ensure_ascii=False))


@pytest.mark.parametrize("raw", ["", "nope", "[]", "{}", json.dumps({**MAIN_SAMPLE, "items": []}),
                                 json.dumps({**MAIN_SAMPLE, "title": 5}),
                                 json.dumps({k: v for k, v in MAIN_SAMPLE.items() if k != "notice"}),
                                 b"\xff\xfe"])
def test_rejects_bad_output(raw):
    with pytest.raises(ModelOutputError):
        parse_model_output(raw)


def test_accepts_fenced_json():
    parse_model_output("```json\n" + json.dumps(MAIN_SAMPLE) + "\n```")


# ---------------------------------------------------------------- fixtures

def load(name):
    return json.loads((FIXTURES_DIR / name).read_text(encoding="utf-8"))


def check_asset(a, assets_dir: Path):
    assert set(a) == {"id", "url", "width", "height", "scale", "baseline", "template", "bytes"}
    assert re.fullmatch(r"[0-9a-f]{32}", a["id"]) and a["url"] == f"/v1/assets/{a['id']}"
    p = assets_dir / f"{a['id']}.png"
    assert p.exists(), p
    assert p.stat().st_size == a["bytes"]
    with Image.open(p) as im:
        assert im.size == (round(a["width"] * a["scale"]), round(a["height"] * a["scale"]))
        if a["template"]:
            assert im.mode == "RGBA"
        else:
            assert im.mode == "RGB" and a["baseline"] == 0
    assert 0 <= a["baseline"] <= a["height"]


def check_inline(i, assets_dir):
    if i["type"] == "text":
        assert set(i) == {"type", "text"} and i["text"]
    else:
        assert i["type"] == "math" and set(i) == {"type", "latex", "plain", "asset"}
        assert i["latex"] and i["plain"]
        if i["asset"] is not None:
            check_asset(i["asset"], assets_dir)


def check_answer(a, assets_dir):
    assert set(a) == {"schema_version", "language", "title", "notice", "model", "inference_mode", "items"}
    assert a["schema_version"] == 1 and len(a["title"]) <= 60 and a["items"]
    for it in a["items"]:
        assert set(it) == {"label", "conclusion", "blocks"} and it["conclusion"]
        for i in it["conclusion"]:
            check_inline(i, assets_dir)
        for b in it["blocks"]:
            t = b["type"]
            if t == "paragraph":
                assert set(b) == {"type", "step", "inlines"} and b["inlines"]
                for i in b["inlines"]:
                    check_inline(i, assets_dir)
            elif t == "math":
                check_inline(b, assets_dir)
            elif t == "code":
                assert set(b) == {"type", "language", "code"}
            elif t == "figure":
                assert set(b) == {"type", "asset", "caption", "alt"} and b["caption"] and b["alt"]
                check_asset(b["asset"], assets_dir)
            else:
                raise AssertionError(t)


def check_task(t, assets_dir):
    assert set(t) == {"task_id", "client_task_id", "conversation_id", "seq", "status", "created_at", "started_at",
                      "finished_at", "request", "error", "answer", "delivery"}
    for k in ("task_id", "client_task_id", "conversation_id"):
        assert UUID.match(t[k]), k
    for k in ("created_at", "started_at", "finished_at"):
        assert t[k] is None or TS.match(t[k])
    assert set(t["request"]) == {"text", "image_count"}
    assert set(t["delivery"]) == {"phone_received_at", "watch_received_at"}
    if t["status"] == "completed":
        assert t["error"] is None
        check_answer(t["answer"], assets_dir)
    elif t["status"] == "failed":
        assert t["answer"] is None and set(t["error"]) == {"code", "message", "retryable"}
    else:
        assert t["answer"] is None and t["error"] is None


def test_fixture_contract_shape():
    assets_dir = FIXTURES_DIR / "assets"
    completed = load("sample_task_completed.json")["task"]
    failed = load("sample_task_failed.json")["task"]
    feed = load("sample_feed.json")
    conv = load("sample_conversation.json")["conversation"]
    multipart = load("sample_task_multipart.json")["task"]
    check_task(completed, assets_dir)
    check_task(failed, assets_dir)
    check_task(multipart, assets_dir)
    assert completed["status"] == "completed" and failed["status"] == "failed"
    assert failed["error"]["code"] == "cli_timeout"
    assert set(feed) == {"tasks", "cursor", "has_more", "history_mark"}
    seqs = [t["seq"] for t in feed["tasks"]]
    assert seqs == sorted(seqs) and feed["cursor"] == seqs[-1]
    for t in feed["tasks"]:
        check_task(t, assets_dir)
    assert len({t["task_id"] for t in feed["tasks"]}) == len(feed["tasks"])
    assert set(conv) == {"conversation_id", "created_at", "updated_at", "images_available", "tasks"}
    assert len(conv["tasks"]) == 2
    referenced = set(re.findall(r'"id": "([0-9a-f]{32})"', json.dumps([completed, feed, conv, multipart])))
    assert referenced == {p.stem for p in assets_dir.glob("*.png")}, "no missing or stray fixture assets"


def test_fixture_covers_watch_features():
    a = load("sample_task_completed.json")["task"]["answer"]
    text = json.dumps(a)
    labels = [it["label"] for it in a["items"]]
    assert len([lb for lb in labels if lb]) >= 3
    assert a["notice"]
    assert any(not it["blocks"] for it in a["items"]), "a conclusion-only item"
    for needle in (r"\\frac", r"\\sqrt", "^", "_", "-", "pmatrix"):
        assert needle in text, needle
    blocks = [b for it in a["items"] for b in it["blocks"]]
    code = [b for b in blocks if b["type"] == "code"]
    assert code and "\n    " in code[0]["code"] and max(len(line) for line in code[0]["code"].splitlines()) > 80
    assert any(b["type"] == "figure" for b in blocks)
    wide = [b for b in blocks if b["type"] == "math" and b["asset"] and b["asset"]["width"] > 250]
    assert wide, "a display formula wider than a watch screen"


def test_multipart_fixture_groups_subparts_under_main_questions():
    t = load("sample_task_multipart.json")["task"]
    assert t["status"] == "completed"
    labels = [it["label"] for it in t["answer"]["items"]]
    assert labels == ["1(a)", "1(b)", "2(a)", "2(b)"]
    # Its own conversation, a day older than the main sample (demo "newest" stays the main sample).
    main = load("sample_task_completed.json")["task"]
    assert t["conversation_id"] != main["conversation_id"] and t["created_at"] < main["created_at"]
    for it in t["answer"]["items"]:
        assert it["blocks"], "worked solution: the working comes before the answer"


def test_fixtures_are_up_to_date(tmp_path):
    fresh = generate(tmp_path / "fixtures")
    expected = sorted(p.relative_to(FIXTURES_DIR) for p in FIXTURES_DIR.rglob("*") if p.is_file())
    actual = sorted(p.relative_to(fresh) for p in fresh.rglob("*") if p.is_file())
    assert actual == expected, "run: .venv/bin/python -m wisp_server regen-fixtures"
    for rel in expected:
        assert (fresh / rel).read_bytes() == (FIXTURES_DIR / rel).read_bytes(), \
            f"{rel} drifted; run: .venv/bin/python -m wisp_server regen-fixtures"
