"""local_model mode against a fake Ollama / LM Studio and the stub Codex CLI. Never the cloud."""
from __future__ import annotations

import asyncio
import uuid

import pytest
from aiohttp import web
from conftest import AUTH, make_config, png, submit, wait_task

from wisp_server.runners.codex import CodexRunner
from wisp_server.runners.local import LocalModelRunner

CODES = ["1111", "2222", "3333"]


def provider_app(*, capabilities=("completion", "vision"), models=("qwen2.5vl:7b",), lm_type="vlm"):
    app = web.Application()

    async def tags(request):
        return web.json_response({"models": [{"name": m, "model": m} for m in models]})

    async def show(request):
        body = await request.json()
        if body.get("model") not in models:
            return web.json_response({"error": "not found"}, status=404)
        info = {"details": {}}
        if capabilities is not None:
            info["capabilities"] = list(capabilities)
        return web.json_response(info)

    async def lm_models(request):
        data = [{"id": m, **({"type": lm_type} if lm_type else {})} for m in models]
        return web.json_response({"data": data})

    app.router.add_get("/api/tags", tags)
    app.router.add_post("/api/show", show)
    app.router.add_get("/api/v0/models", lm_models)
    return app


async def local_client(tmp_path, stub, make_client, aiohttp_server, *, provider="ollama", model="qwen2.5vl:7b",
                       base_url=None, **provider_kw):
    if base_url is None:
        server = await aiohttp_server(provider_app(**provider_kw))
        base_url = str(server.make_url("")).rstrip("/")
    env = {"INFERENCE_MODE": "local_model", "LOCAL_PROVIDER": provider, "LOCAL_MODEL": model,
           "CODEX_PATH": str(stub.path), "OLLAMA_BASE_URL": base_url, "LMSTUDIO_BASE_URL": base_url}
    config = make_config(tmp_path, **env)
    runner = LocalModelRunner(config, CodexRunner(config), code_factory=lambda n: CODES[:n])
    client = await make_client(config, runner=runner)
    client.runner = runner
    return client


async def solve(client, **kw):
    status, body = await submit(client, **kw)
    assert status == 201
    return await wait_task(client, body["task"]["task_id"])


def assert_all_local(stub):
    for call in stub.calls():
        argv = call["argv"]
        assert "--oss" in argv, "local mode must never run without --oss (no cloud fallback)"
        assert argv[argv.index("--local-provider") + 1] in ("ollama", "lmstudio")
        assert argv[argv.index("-m") + 1] == "qwen2.5vl:7b"


async def test_probe_passes_and_multi_image_task_runs_locally(tmp_path, stub, make_client, aiohttp_server):
    client = await local_client(tmp_path, stub, make_client, aiohttp_server)
    task = await solve(client, text="Solve.", images=[png(300, 100), png(100, 300), png(200, 200)])
    assert task["status"] == "completed", task["error"]
    assert task["answer"]["inference_mode"] == "local_model" and task["answer"]["model"] == "qwen2.5vl:7b"
    calls = stub.calls()
    probe_calls = [c for c in calls if "exactly one large number" in c["stdin"]]
    assert [len(c["images"]) for c in probe_calls] == [1, 2]
    task_calls = [c for c in calls if c not in probe_calls]
    assert len(task_calls) == 1 and [i["size"] for i in task_calls[0]["images"]] == [[300, 100], [100, 300], [200, 200]]
    assert_all_local(stub)
    status = await (await client.get("/v1/status", headers=AUTH)).json()
    assert status["runner_ready"] is True and status["data_leaves_lan"] is False


async def test_multi_image_unsupported(tmp_path, stub, make_client, aiohttp_server, monkeypatch):
    monkeypatch.setenv("STUB_PROBE", "first")   # model reports only one of the two probe numbers
    client = await local_client(tmp_path, stub, make_client, aiohttp_server)
    two = await solve(client, text="Solve.", images=[png(), png(60, 60)])
    assert two["status"] == "failed"
    assert two["error"]["code"] == "model_multi_image_unsupported" and two["error"]["retryable"] is False
    conv = str(uuid.uuid4())
    one = await solve(client, conversation_id=conv, text="Solve.", images=[png()])
    assert one["status"] == "completed"
    # a follow-up that re-attaches the earlier image plus a new one is also multi-image
    follow = await solve(client, conversation_id=conv, text="And this?", images=[png(70, 70)])
    assert follow["error"]["code"] == "model_multi_image_unsupported"
    status = await (await client.get("/v1/status", headers=AUTH)).json()
    assert status["runner_error"]["code"] == "model_multi_image_unsupported"
    assert_all_local(stub)
    # images are never dropped: no solver call ever received fewer images than the task had
    for c in stub.calls():
        assert "exactly one large number" in c["stdin"] or len(c["images"]) <= 1


async def test_no_vision_capability(tmp_path, stub, make_client, aiohttp_server):
    client = await local_client(tmp_path, stub, make_client, aiohttp_server, capabilities=("completion",))
    t = await solve(client, text="Solve.", images=[png()])
    assert t["error"]["code"] == "model_no_image_support"
    text_only = await solve(client, text="What is 2 + 2?")
    assert text_only["status"] == "completed"
    assert not any("exactly one large number" in c["stdin"] for c in stub.calls())
    assert_all_local(stub)


async def test_probe_fails_single_image(tmp_path, stub, make_client, aiohttp_server, monkeypatch):
    monkeypatch.setenv("STUB_PROBE", "none")
    client = await local_client(tmp_path, stub, make_client, aiohttp_server, capabilities=None)
    t = await solve(client, text="Solve.", images=[png()])
    assert t["error"]["code"] == "model_no_image_support"


async def test_cli_reports_no_image_support(tmp_path, stub, make_client, aiohttp_server, monkeypatch):
    monkeypatch.setenv("STUB_MODE", "noimage")
    client = await local_client(tmp_path, stub, make_client, aiohttp_server)
    t = await solve(client, text="Solve.", images=[png()])
    assert t["error"]["code"] == "model_no_image_support"


async def test_provider_unreachable_and_model_missing(tmp_path, stub, make_client, aiohttp_server):
    client = await local_client(tmp_path, stub, make_client, aiohttp_server, base_url="http://127.0.0.1:9")
    t = await solve(client, text="Solve.")
    assert t["error"]["code"] == "cli_failed" and "not reachable" in t["error"]["message"]
    status = await (await client.get("/v1/status", headers=AUTH)).json()
    assert status["runner_ready"] is False and status["runner_error"]["code"] == "cli_failed"
    assert stub.calls() == []


async def test_model_not_installed(tmp_path, stub, make_client, aiohttp_server):
    client = await local_client(tmp_path, stub, make_client, aiohttp_server, models=("llama3:8b",))
    t = await solve(client, text="Solve.", images=[png()])
    assert t["error"]["code"] == "cli_failed" and "not installed" in t["error"]["message"]


@pytest.mark.parametrize("lm_type,expected", [("vlm", "completed"), ("llm", "model_no_image_support")])
async def test_lmstudio(tmp_path, stub, make_client, aiohttp_server, lm_type, expected):
    client = await local_client(tmp_path, stub, make_client, aiohttp_server, provider="lmstudio", lm_type=lm_type)
    t = await solve(client, text="Solve.", images=[png(), png(50, 50)])
    assert (t["status"] if expected == "completed" else t["error"]["code"]) == expected
    for c in stub.calls():
        assert c["argv"][c["argv"].index("--local-provider") + 1] == "lmstudio"


async def test_startup_probe_runs_in_background(tmp_path, stub, make_client, aiohttp_server):
    client = await local_client(tmp_path, stub, make_client, aiohttp_server)
    for _ in range(100):
        if client.runner.probe_result is not None:
            break
        await asyncio.sleep(0.05)
    assert client.runner.probe_result is not None
    assert client.runner.probe_result.single_ok and client.runner.probe_result.multi_ok
