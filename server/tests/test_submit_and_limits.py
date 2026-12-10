"""Idempotent submit, auth, request limits, image normalisation."""
from __future__ import annotations

import asyncio
import io
import uuid

from conftest import AUTH, KEY, make_config, png, submit, task_form, wait_task
from PIL import Image

from wisp_server.runners.fake import FakeRunner


class CountingRunner(FakeRunner):
    pass


async def test_duplicate_submit_returns_existing_and_runs_once(tmp_path, make_client):
    config = make_config(tmp_path)
    runner = CountingRunner(config)
    client = await make_client(config, runner=runner)
    ctid = str(uuid.uuid4())
    s1, b1 = await submit(client, client_task_id=ctid, text="hello")
    assert s1 == 201
    await wait_task(client, b1["task"]["task_id"])
    # retried request, even with a different body, returns the existing task
    s2, b2 = await submit(client, client_task_id=ctid, text="something else", images=[png()])
    assert s2 == 200
    assert b2["task"]["task_id"] == b1["task"]["task_id"]
    assert b2["task"]["request"]["text"] == "hello"
    await asyncio.sleep(0.05)
    assert len(runner.calls) == 1


async def test_concurrent_duplicate_submits_start_one_process(tmp_path, make_client):
    config = make_config(tmp_path, FAKE_DELAY_SECONDS="0.3")
    runner = CountingRunner(config)
    client = await make_client(config, runner=runner)
    ctid = str(uuid.uuid4())
    imgs = [png(), png(64, 64)]
    results = await asyncio.gather(*[submit(client, client_task_id=ctid, text="x", images=imgs) for _ in range(5)])
    statuses = sorted(s for s, _ in results)
    assert statuses == [200, 200, 200, 200, 201]
    assert len({b["task"]["task_id"] for _, b in results}) == 1
    await wait_task(client, results[0][1]["task"]["task_id"])
    assert len(runner.calls) == 1


async def test_duplicate_wins_over_limit_errors(tmp_path, make_client):
    client = await make_client(make_config(tmp_path, MAX_IMAGES=1))
    ctid = str(uuid.uuid4())
    s1, _ = await submit(client, client_task_id=ctid, text="a")
    s2, b2 = await submit(client, client_task_id=ctid, images=[png(), png()])
    assert (s1, s2) == (201, 200)


async def test_auth(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    r = await client.get("/v1/health")
    assert r.status == 200 and (await r.json()) == {"ok": True, "service": "wisp", "api_version": 1}
    for headers in ({}, {"Authorization": "Bearer wrong"}, {"Authorization": KEY},
                    {"Authorization": f"Bearer {KEY}x"}, {"Authorization": f"Basic {KEY}"}):
        for method, path in (("GET", "/v1/status"), ("GET", "/v1/feed"), ("POST", "/v1/tasks"),
                             ("GET", f"/v1/tasks/{uuid.uuid4()}"), ("GET", "/v1/assets/" + "0" * 32)):
            r = await client.request(method, path, headers=headers)
            assert r.status == 401, (headers, path)
            assert (await r.json())["error"]["code"] == "unauthorized"
    r = await client.get("/v1/status", headers=AUTH)
    assert r.status == 200
    body = await r.json()
    assert body["inference_mode"] == "fake" and body["data_leaves_lan"] is False and body["runner_ready"] is True


async def test_status_codex_mode_reports_cloud_and_missing_cli(tmp_path, make_client):
    client = await make_client(make_config(tmp_path, INFERENCE_MODE="codex_chatgpt"))
    body = await (await client.get("/v1/status", headers=AUTH)).json()
    assert body["data_leaves_lan"] is True
    assert body["runner_ready"] is False
    assert body["runner_error"]["code"] == "cli_not_found"


async def _error(client, **kw):
    s, b = await submit(client, **kw)
    return s, b["error"]["code"]


async def test_request_limits(tmp_path, make_client):
    client = await make_client(make_config(tmp_path, MAX_IMAGES=2, MAX_IMAGE_BYTES=20000,
                                           MAX_IMAGE_PIXELS=40000, MAX_TEXT_CHARS=100))
    assert await _error(client) == (400, "empty_request")
    assert await _error(client, text="   ") == (400, "empty_request")
    assert await _error(client, images=[png(), png(), png()]) == (413, "too_many_images")
    noisy = Image.effect_noise((150, 150), 100).convert("RGB")
    buf = io.BytesIO()
    noisy.save(buf, format="PNG")
    assert len(buf.getvalue()) > 20000
    assert await _error(client, images=[buf.getvalue()]) == (413, "image_too_large")
    assert await _error(client, images=[png(250, 200)]) == (413, "image_too_many_pixels")
    assert await _error(client, text="x" * 101) == (413, "text_too_long")
    assert await _error(client, images=[png()], image_type="image/gif") == (415, "unsupported_image_type")
    gif = png(fmt="GIF")
    assert await _error(client, images=[gif]) == (415, "unsupported_image_type")  # declared png, really gif
    assert await _error(client, images=[b"\x89PNG\r\n\x1a\nnot really"]) == (415, "unsupported_image_type")
    truncated = png(100, 100)[:-30]
    assert await _error(client, images=[truncated]) == (415, "unsupported_image_type")
    r = await client.post("/v1/tasks", data=task_form(client_task_id="not-a-uuid", text="x"), headers=AUTH)
    assert r.status == 400 and (await r.json())["error"]["code"] == "invalid_request"
    r = await client.post("/v1/tasks", data=task_form(conversation_id="nope", text="x"), headers=AUTH)
    assert r.status == 400
    r = await client.post("/v1/tasks", json={"text": "x"}, headers=AUTH)
    assert r.status == 400 and (await r.json())["error"]["code"] == "invalid_request"
    # exactly at the limits is fine
    s, _ = await submit(client, text="x" * 100, images=[png(200, 200), png(10, 10)])
    assert s == 201


async def test_decompression_bomb_rejected_without_decoding(tmp_path, make_client):
    # 20000 x 20000 PNG of one colour: tiny file, 400 MP when decoded.
    img = Image.new("1", (20000, 20000), 0)
    buf = io.BytesIO()
    img.save(buf, format="PNG", optimize=True)
    data = buf.getvalue()
    assert len(data) < 10 * 1024 * 1024
    client = await make_client(make_config(tmp_path))
    assert await _error(client, images=[data]) == (413, "image_too_many_pixels")


async def test_queue_full(tmp_path, make_client):
    config = make_config(tmp_path, MAX_QUEUED_TASKS=1, MAX_CONCURRENT_TASKS=1, FAKE_DELAY_SECONDS="5")
    client = await make_client(config)
    assert (await submit(client, text="1"))[0] == 201
    assert (await submit(client, text="2"))[0] == 201
    assert await _error(client, text="3") == (429, "queue_full")


async def test_exif_stripped_and_orientation_applied(tmp_path, make_client):
    exif = Image.Exif()
    exif[0x0112] = 6            # orientation: rotate 90 CW
    exif[0x010F] = "SecretCam"  # camera make
    data = png(200, 100, fmt="JPEG", exif=exif.tobytes())
    client = await make_client(make_config(tmp_path))
    s, b = await submit(client, images=[data])
    assert s == 201
    task_id = b["task"]["task_id"]
    stored = list((tmp_path / "data" / "images" / task_id).iterdir())
    assert len(stored) == 1
    raw = stored[0].read_bytes()
    assert b"SecretCam" not in raw
    with Image.open(stored[0]) as im:
        assert im.size == (100, 200)  # rotated upright
        assert len(im.getexif()) == 0
    assert "user-secret-name" not in stored[0].name


async def test_text_only_urlencoded_followup_accepted(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    r = await client.post("/v1/tasks", data={"client_task_id": str(uuid.uuid4()), "text": "hi"}, headers=AUTH)
    assert r.status == 201


async def test_unknown_routes_and_ids(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    r = await client.get(f"/v1/tasks/{uuid.uuid4()}", headers=AUTH)
    assert r.status == 404 and (await r.json())["error"]["code"] == "not_found"
    r = await client.get(f"/v1/conversations/{uuid.uuid4()}", headers=AUTH)
    assert r.status == 404
    r = await client.get("/v1/assets/" + "a" * 32, headers=AUTH)
    assert r.status == 404
    r = await client.get("/v1/assets/../../etc/passwd", headers=AUTH)
    assert r.status in (401, 404)
    r = await client.get("/v1/nothing", headers=AUTH)
    assert r.status == 404
    r = await client.get("/v1/tasks/abc", headers=AUTH)
    assert r.status == 400
    r = await client.get("/v1/feed", params={"limit": "0"}, headers=AUTH)
    assert r.status == 400
    r = await client.get(f"/v1/tasks/{uuid.uuid4()}", params={"wait": "601"}, headers=AUTH)
    assert r.status == 400


async def test_fake_multipart_directive_returns_the_multipart_sample(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config, runner=FakeRunner(config))
    s, b = await submit(client, client_task_id=str(uuid.uuid4()), text="[fake:multipart] Solve 1 and 2.")
    assert s == 201
    task = await wait_task(client, b["task"]["task_id"])
    assert [it["label"] for it in task["answer"]["items"]] == ["1(a)", "1(b)", "2(a)", "2(b)"]
