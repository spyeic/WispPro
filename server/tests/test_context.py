"""Follow-up context: earlier turns as text, earlier images re-attached, limits, expiry (scenario D)."""
from __future__ import annotations

import json
import uuid

from conftest import AUTH, codex_config, make_config, png, submit, wait_task

from wisp_server.fake_samples import MAIN_SAMPLE


class Clock:
    def __init__(self, t=1_800_000_000.0):
        self.t = t

    def __call__(self):
        return self.t


def pages():
    return [png(300, 100), png(100, 300), png(200, 200)]


async def solve(client, conv, **kw):
    status, body = await submit(client, conversation_id=conv, **kw)
    assert status == 201, body
    return await wait_task(client, body["task"]["task_id"])


async def test_explain_step_2_reattaches_previous_images(tmp_path, stub, make_client):
    client = await make_client(codex_config(tmp_path, stub))
    conv = str(uuid.uuid4())
    first = await solve(client, conv, text="Solve all.", images=pages())
    assert first["status"] == "completed"
    second = await solve(client, conv, text="Explain step 2.")
    assert second["status"] == "completed"
    assert second["conversation_id"] == conv
    calls = stub.calls()
    assert len(calls) == 2
    c = calls[1]
    assert [i["size"] for i in c["images"]] == [[300, 100], [100, 300], [200, 200]]
    p = c["stdin"]
    assert "### Turn 1" in p and "User: Solve all." in p
    assert "Images of this turn: attached as images 1-3." in p
    assert "Question 1. Answer: x_1,2 = 2 ± sqrt(5)" in p          # previous answer in plain form
    assert "Step 1. Use the quadratic formula" in p
    assert p.index("### Turn 1") < p.index("## Current message") < p.index("Explain step 2.")
    assert "No new images are attached with this message." in p
    # a third turn with a new image: context images first, then the new one
    third = await solve(client, conv, text="And this one?", images=[png(50, 50)])
    c3 = stub.calls()[2]
    assert [i["size"] for i in c3["images"]] == [[300, 100], [100, 300], [200, 200], [50, 50]]
    assert "Attached with this message: image 4" in c3["stdin"]
    assert "### Turn 2" in c3["stdin"] and "User: Explain step 2." in c3["stdin"]
    assert third["status"] == "completed"
    r = await client.get(f"/v1/conversations/{conv}", headers=AUTH)
    body = (await r.json())["conversation"]
    assert [t["task_id"] for t in body["tasks"]] == [first["task_id"], second["task_id"], third["task_id"]]
    assert body["images_available"] is True


async def test_fake_followup_is_shorter_and_language_follows(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    conv = str(uuid.uuid4())
    first = await solve(client, conv, text="Solve all.", images=pages())
    en = await solve(client, conv, text="Explain step 2.")
    zh = await solve(client, conv, text="请用中文解释第二步")
    assert len(first["answer"]["items"]) == 4
    assert len(en["answer"]["items"]) == 1 and en["answer"]["items"][0]["label"] is None
    assert en["answer"]["language"] == "en" and zh["answer"]["language"] == "zh"
    assert en["answer"]["title"] != first["answer"]["title"]


async def test_context_limits(tmp_path, stub, make_client):
    config = codex_config(tmp_path, stub, CONTEXT_MAX_TURNS=1, CONTEXT_MAX_IMAGES=2)
    client = await make_client(config)
    conv = str(uuid.uuid4())
    await solve(client, conv, text="first turn text", images=pages())   # 3 images > 2 allowed
    await solve(client, conv, text="second turn text")
    await solve(client, conv, text="third")
    p = stub.calls()[1]["stdin"]
    assert stub.calls()[1]["images"] == []                              # whole turn did not fit
    assert "3 earlier image(s) of this turn are no longer available." in p
    p3 = stub.calls()[2]["stdin"]
    assert "second turn text" in p3 and "first turn text" not in p3     # only the latest turn


async def test_context_char_and_age_limits(tmp_path, stub, make_client):
    clock = Clock()
    config = codex_config(tmp_path, stub, CONTEXT_MAX_CHARS=1000, CONTEXT_MAX_AGE_SECONDS=600)
    client = await make_client(config, clock=clock)
    conv = str(uuid.uuid4())
    await solve(client, conv, text="big turn")       # the main sample is far over 1000 chars
    await solve(client, conv, text="next")
    assert "### Turn" not in stub.calls()[1]["stdin"]
    small = {"language": "en", "title": "ok", "notice": None, "needs_earlier_images": False,
             "items": [{"label": None, "conclusion": [{"type": "text", "value": "short", "plain": None}], "blocks": []}]}
    stub.set_output(small)
    conv2 = str(uuid.uuid4())
    await solve(client, conv2, text="a")
    await solve(client, conv2, text="b")
    assert "### Turn 1" in stub.calls()[3]["stdin"]
    clock.t += 601
    await solve(client, conv2, text="c")
    assert "### Turn" not in stub.calls()[4]["stdin"]


async def test_attachments_expired_deterministic(tmp_path, stub, make_client):
    clock = Clock()
    config = codex_config(tmp_path, stub, IMAGE_RETENTION_SECONDS=60, CONTEXT_MAX_AGE_SECONDS=120)
    client = await make_client(config, clock=clock)
    conv = str(uuid.uuid4())
    await solve(client, conv, text="Solve all.", images=pages())
    clock.t += 200
    stats = client.manager.cleanup_once()
    assert stats["images"] == 3
    r = await client.get(f"/v1/conversations/{conv}", headers=AUTH)
    assert (await r.json())["conversation"]["images_available"] is False
    task = await solve(client, conv, text="Explain question 3.")
    assert task["status"] == "failed"
    assert task["error"] == {"code": "attachments_expired", "message": task["error"]["message"], "retryable": False}
    assert len(stub.calls()) == 1  # no model call was spent
    # re-uploading works
    again = await solve(client, conv, text="Explain question 3.", images=pages())
    assert again["status"] == "completed"


async def test_attachments_expired_when_model_needs_images(tmp_path, stub, make_client):
    clock = Clock()
    config = codex_config(tmp_path, stub, IMAGE_RETENTION_SECONDS=60)
    client = await make_client(config, clock=clock)
    conv = str(uuid.uuid4())
    await solve(client, conv, text="Solve all.", images=pages())
    clock.t += 61
    client.manager.cleanup_once()
    needs = json.loads(json.dumps(MAIN_SAMPLE))
    needs["needs_earlier_images"] = True
    stub.set_output(needs)
    task = await solve(client, conv, text="What does the chart's y-axis say?")
    assert task["error"]["code"] == "attachments_expired"
    p = stub.calls()[1]["stdin"]
    assert "3 earlier image(s) of this turn are no longer available." in p
    assert stub.calls()[1]["images"] == []
    # text context is enough: the model says so and the follow-up succeeds
    needs["needs_earlier_images"] = False
    stub.set_output(needs)
    ok = await solve(client, conv, text="Explain step 2.")
    assert ok["status"] == "completed"


async def test_retention_deletes_old_tasks_and_assets(tmp_path, make_client):
    clock = Clock()
    config = make_config(tmp_path, TASK_RETENTION_DAYS=1)
    client = await make_client(config, clock=clock)
    old = await solve(client, str(uuid.uuid4()), text="old", images=[png()])
    clock.t += 2 * 86400
    new = await solve(client, str(uuid.uuid4()), text="new")
    assets_dir = tmp_path / "data" / "assets"
    before = {p.name for p in assets_dir.iterdir()}
    stats = client.manager.cleanup_once()
    assert stats["tasks"] == 1
    r = await client.get(f"/v1/tasks/{old['task_id']}", headers=AUTH)
    assert r.status == 404
    r = await client.get(f"/v1/tasks/{new['task_id']}", headers=AUTH)
    assert r.status == 200
    # the new task uses the same fake sample, so its assets stay referenced
    assert {p.name for p in assets_dir.iterdir()} == before
    assert not (tmp_path / "data" / "images" / old["task_id"]).exists()
