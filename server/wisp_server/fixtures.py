"""Regenerate shared/fixtures by driving the real HTTP app in fake mode.

Deterministic: fixed ids, a stepping clock and pinned rendering libraries, so the files are
exactly what the server emits for the same requests. tests/test_fixtures.py fails on drift.
"""
from __future__ import annotations

import asyncio
import json
import shutil
import tempfile
import uuid
from datetime import datetime, timezone
from pathlib import Path

from .config import SERVER_DIR, Config

FIXTURES_DIR = SERVER_DIR.parent / "shared" / "fixtures"
KEY = "fixture-pairing-key-not-a-secret-000000"
NS = uuid.UUID("6d1f1c52-4f3e-4b55-9a57-1d2c3b4a5f60")
CLIENT_TASK_1 = "8e0c3b9e-2f4a-4c1e-9d55-0a1b2c3d4e01"
CLIENT_TASK_2 = "8e0c3b9e-2f4a-4c1e-9d55-0a1b2c3d4e02"
CLIENT_TASK_3 = "8e0c3b9e-2f4a-4c1e-9d55-0a1b2c3d4e03"
CONVERSATION_1 = "3c9a7d10-5b2e-4f61-8a0d-2e4f6a8b0c01"
CONVERSATION_2 = "3c9a7d10-5b2e-4f61-8a0d-2e4f6a8b0c02"
START = datetime(2026, 11, 19, 12, 0, 0, tzinfo=timezone.utc).timestamp()
# The multi-part sample runs in a server of its own, so the files above keep their bytes. It is a
# day older than the main sample, so "newest" in demo mode is still the main sample.
CLIENT_TASK_MULTIPART = "8e0c3b9e-2f4a-4c1e-9d55-0a1b2c3d4e11"
CONVERSATION_MULTIPART = "3c9a7d10-5b2e-4f61-8a0d-2e4f6a8b0c11"
START_MULTIPART = START - 86400


class SteppingClock:
    def __init__(self, t: float, step: float = 1.0):
        self.t, self.step = t, step

    def __call__(self) -> float:
        now = self.t
        self.t += self.step
        return now


def _ids(prefix: str = "wisp-fixture"):
    n = 0

    def new_id() -> str:
        nonlocal n
        n += 1
        return str(uuid.uuid5(NS, f"{prefix}-{n}"))
    return new_id


def _collect_assets(obj, out: set[str]) -> None:
    if isinstance(obj, dict):
        if set(obj) >= {"id", "url", "scale", "template"}:
            out.add(obj["id"])
        for v in obj.values():
            _collect_assets(v, out)
    elif isinstance(obj, list):
        for v in obj:
            _collect_assets(v, out)


def _fake_app(data_dir: Path, start: float, id_prefix: str):
    from .app import create_app
    from .runners.fake import FakeRunner

    env = {"PAIRING_KEY": KEY, "INFERENCE_MODE": "fake", "FAKE_DELAY_SECONDS": "0",
           "DATA_DIR": str(data_dir), "SERVER_NAME": "Wisp-Mac", "CODEX_PATH": "/nonexistent/codex"}
    config = Config.from_env(env)
    runner = FakeRunner(config)
    app = create_app(config, runner=runner, clock=SteppingClock(start), new_id=_ids(id_prefix),
                     start_workers=False)
    return config, runner, app


def _poster(client, app):
    from aiohttp import FormData

    from .app import MANAGER

    manager = app[MANAGER]
    headers = {"Authorization": f"Bearer {KEY}"}

    async def post(ctid, conv, text, images):
        form = FormData(default_to_multipart=True)
        form.add_field("client_task_id", ctid)
        form.add_field("conversation_id", conv)
        if text is not None:
            form.add_field("text", text)
        for i, data in enumerate(images, 1):
            form.add_field("images", data, filename=f"page{i}.png", content_type="image/png")
        r = await client.post("/v1/tasks", data=form, headers=headers)
        assert r.status == 201, await r.text()
        task = (await r.json())["task"]
        await manager.execute(task["task_id"])
        r = await client.get(f"/v1/tasks/{task['task_id']}", headers=headers)
        return await r.json()
    return post


async def _generate(data_dir: Path) -> dict:
    from aiohttp.test_utils import TestClient, TestServer

    from .sample_images import three_pages

    config, runner, app = _fake_app(data_dir, START, "wisp-fixture")
    headers = {"Authorization": f"Bearer {KEY}"}
    out: dict = {}
    async with TestClient(TestServer(app)) as client:
        post = _poster(client, app)
        out["sample_task_completed.json"] = await post(CLIENT_TASK_1, CONVERSATION_1, "Solve all.", three_pages())
        t1 = out["sample_task_completed.json"]["task"]["task_id"]
        followup = await post(CLIENT_TASK_2, CONVERSATION_1, "Explain step 2.", [])
        runner.config = config.with_overrides(fake_failure="cli_timeout")
        out["sample_task_failed.json"] = await post(CLIENT_TASK_3, CONVERSATION_2, "Solve question 2.", three_pages()[:1])
        runner.config = config
        r = await client.post(f"/v1/tasks/{t1}/ack", json={"device": "phone"}, headers=headers)
        assert r.status == 200
        r = await client.get("/v1/feed", params={"since": "0", "limit": "50"}, headers=headers)
        out["sample_feed.json"] = await r.json()
        r = await client.get(f"/v1/conversations/{CONVERSATION_1}", headers=headers)
        out["sample_conversation.json"] = await r.json()
        r = await client.get("/v1/status", headers=headers)
        out["sample_status.json"] = await r.json()
        out["_followup"] = followup
    return out


async def _generate_multipart(data_dir: Path) -> dict:
    """Questions 1 and 2 with subparts (a) and (b): sample_task_multipart.json."""
    from aiohttp.test_utils import TestClient, TestServer

    from .sample_images import three_pages

    _, runner, app = _fake_app(data_dir, START_MULTIPART, "wisp-fixture-multipart")
    runner.sample = "multipart"
    async with TestClient(TestServer(app)) as client:
        post = _poster(client, app)
        task = await post(CLIENT_TASK_MULTIPART, CONVERSATION_MULTIPART, "Solve questions 1 and 2.",
                          three_pages()[:1])
    return {"sample_task_multipart.json": task}


def generate(target: Path) -> Path:
    """Write all fixture files into `target` (created / cleaned)."""
    target = Path(target)
    with tempfile.TemporaryDirectory(prefix="wisp-fixtures-") as tmp:
        runs = [(Path(tmp) / "data", _generate), (Path(tmp) / "data-multipart", _generate_multipart)]
        target.mkdir(parents=True, exist_ok=True)
        assets_dir = target / "assets"
        if assets_dir.exists():
            shutil.rmtree(assets_dir)
        assets_dir.mkdir()
        for data_dir, run in runs:
            out = asyncio.run(run(data_dir))
            out.pop("_followup", None)
            ids: set[str] = set()
            for name, obj in out.items():
                (target / name).write_text(json.dumps(obj, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
                _collect_assets(obj, ids)
            for aid in sorted(ids):
                shutil.copyfile(data_dir / "assets" / f"{aid}.png", assets_dir / f"{aid}.png")
    return target


def write_fixtures(target: str | Path = FIXTURES_DIR) -> Path:
    return generate(Path(target))
