"""Every task error code the Codex runner can produce, via the stub executable."""
from __future__ import annotations

import asyncio
import json
import logging
import time

import pytest
from conftest import KEY, codex_config, make_config, pid_alive, png, submit, wait_task

from wisp_server.fake_samples import MAIN_SAMPLE


async def run_one(make_client, config, **kw):
    client = await make_client(config)
    status, body = await submit(client, text=kw.pop("text", "Solve."), **kw)
    assert status == 201
    return await wait_task(client, body["task"]["task_id"])


async def test_cli_not_found(tmp_path, make_client):
    task = await run_one(make_client, make_config(tmp_path, INFERENCE_MODE="codex_chatgpt"))
    assert task["status"] == "failed"
    assert task["error"] == {"code": "cli_not_found", "message": task["error"]["message"], "retryable": False}
    assert task["answer"] is None


async def test_cli_not_logged_in_preflight(tmp_path, stub, make_client, monkeypatch):
    monkeypatch.setenv("STUB_LOGIN", "no")
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["error"]["code"] == "cli_not_logged_in"
    assert stub.calls() == []  # never reached `codex exec`


async def test_cli_not_logged_in_from_exec_output(tmp_path, stub, make_client, monkeypatch):
    monkeypatch.setenv("STUB_MODE", "unauth")
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["error"]["code"] == "cli_not_logged_in"


@pytest.mark.parametrize("mode,code", [("exit1", "cli_failed"), ("usage", "usage_limit"),
                                       ("junk", "invalid_model_output"), ("nooutput", "invalid_model_output")])
async def test_exec_failures(tmp_path, stub, make_client, monkeypatch, mode, code):
    monkeypatch.setenv("STUB_MODE", mode)
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["status"] == "failed"
    assert task["error"]["code"] == code
    assert task["error"]["retryable"] is True


@pytest.mark.parametrize("output", [
    {"language": "en", "title": "t", "notice": None, "needs_earlier_images": False, "items": []},
    {**MAIN_SAMPLE, "extra_field": 1},
    {**MAIN_SAMPLE, "items": [{"label": "1", "conclusion": [], "blocks": []}]},
    {**MAIN_SAMPLE, "items": [{"label": "1", "conclusion": [{"type": "text", "value": "  ", "plain": None}], "blocks": []}]},
    {**MAIN_SAMPLE, "items": [{"label": "1", "conclusion": [{"type": "text", "value": "x", "plain": None}],
                               "blocks": [{"type": "video", "url": "x"}]}]},
    "[1, 2, 3]",
])
async def test_invalid_model_output(tmp_path, stub, make_client, output):
    stub.set_output(output)
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["error"]["code"] == "invalid_model_output"


async def test_timeout_kills_whole_process_group(tmp_path, stub, make_client, monkeypatch):
    child_file = tmp_path / "child.pid"
    monkeypatch.setenv("STUB_MODE", "sleep")
    monkeypatch.setenv("STUB_CHILD_PID", str(child_file))
    config = codex_config(tmp_path, stub).with_overrides(task_timeout_seconds=2)
    started = time.monotonic()
    task = await run_one(make_client, config)
    assert task["error"]["code"] == "cli_timeout"
    assert task["error"]["retryable"] is True
    assert "2 s" in task["error"]["message"]
    assert time.monotonic() - started < 20
    stub_pid = stub.calls()[0]["pid"]
    child_pid = int(child_file.read_text())
    for _ in range(50):
        if not pid_alive(child_pid) and not pid_alive(stub_pid):
            break
        await asyncio.sleep(0.1)
    assert not pid_alive(stub_pid)
    assert not pid_alive(child_pid), "the solver's child process must be killed with its group"


async def test_failed_formula_keeps_answer(tmp_path, stub, make_client):
    sample = json.loads(json.dumps(MAIN_SAMPLE))
    sample["items"][3]["conclusion"] = [{"type": "math", "value": r"\begin{tikzpicture} x \end{tikzpicture}",
                                         "plain": "x"}]
    stub.set_output(sample)
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["status"] == "completed"
    m = task["answer"]["items"][3]["conclusion"][0]
    assert m["asset"] is None and m["plain"] == "x"


async def test_invalid_plot_degrades_to_text(tmp_path, stub, make_client, caplog):
    caplog.set_level(logging.INFO, logger="wisp.answer")
    sample = json.loads(json.dumps(MAIN_SAMPLE))
    plot_block = sample["items"][0]["blocks"][5]
    assert plot_block["type"] == "plot"
    plot_block["plot"]["x_min"], plot_block["plot"]["x_max"] = 5, 1  # invalid range
    stub.set_output(sample)
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["status"] == "completed"
    block = task["answer"]["items"][0]["blocks"][5]
    assert block["type"] == "paragraph" and block["inlines"][0]["text"].startswith("[Figure not drawn]")
    assert "plot dropped: x_min must be below x_max" in caplog.text


async def test_plot_render_failure_logs_only_exception_class(tmp_path, stub, make_client, caplog, monkeypatch):
    from wisp_server import plotrender

    def fail(_):
        raise ValueError("PRIVATE PLOT LABEL")

    monkeypatch.setattr(plotrender, "render", fail)
    caplog.set_level(logging.INFO, logger="wisp.answer")
    task = await run_one(make_client, codex_config(tmp_path, stub))
    assert task["status"] == "completed"
    assert "plot dropped: ValueError" in caplog.text
    assert "PRIVATE PLOT LABEL" not in caplog.text


async def test_logs_contain_no_user_content(tmp_path, stub, make_client, caplog):
    caplog.set_level(logging.DEBUG)
    secret_text = "MY-PRIVATE-QUESTION-TEXT"
    task = await run_one(make_client, codex_config(tmp_path, stub), text=secret_text, images=[png()])
    assert task["status"] == "completed"
    logs = caplog.text
    assert task["task_id"] in logs and "status=completed" in logs and "duration=" in logs
    for forbidden in (secret_text, KEY, "user-secret-name", "x_{1,2}", "count_pairs"):
        assert forbidden not in logs
