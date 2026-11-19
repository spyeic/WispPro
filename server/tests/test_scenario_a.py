"""Scenario A: three images in one submission -> exactly one solver process, images in upload order."""
from __future__ import annotations

import asyncio

from conftest import AUTH, codex_config, png, submit, wait_task

from wisp_server.sample_images import three_pages


async def test_three_images_one_process_in_order(tmp_path, stub, make_client):
    client = await make_client(codex_config(tmp_path, stub))
    # Distinct sizes identify each page; upload order is deliberately not size order.
    pages = [png(300, 100, (255, 0, 0)), png(100, 300, (0, 255, 0)), png(200, 200, (0, 0, 255))]
    status, body = await submit(client, text="Solve all.", images=pages)
    assert status == 201
    task = await wait_task(client, body["task"]["task_id"])
    assert task["status"] == "completed", task["error"]
    assert task["request"] == {"text": "Solve all.", "image_count": 3}

    calls = stub.calls()
    assert len(calls) == 1, "one task must start exactly one solver process"
    call = calls[0]
    argv = call["argv"]
    assert [i["size"] for i in call["images"]] == [[300, 100], [100, 300], [200, 200]]
    assert [i["name"] for i in call["images"]] == ["image-01.png", "image-02.png", "image-03.png"]
    # -i is variadic: the image group comes last and nothing (no positional prompt) follows it.
    i = argv.index("-i")
    assert len(argv) - i - 1 == 3 and argv.count("-i") == 1
    assert argv[0] == "exec"
    for flag in ("--skip-git-repo-check", "--ephemeral", "--json", "--ignore-user-config"):
        assert flag in argv
    assert argv[argv.index("--sandbox") + 1] == "read-only"
    assert "--output-schema" in argv and "--output-last-message" in argv
    assert "--oss" not in argv
    # The prompt arrives on stdin, never on the command line.
    assert "Solve all." in call["stdin"]
    assert "Attached with this message: images 1-3" in call["stdin"]
    assert not any("Solve all." in a for a in argv)
    # Empty working directory; the strict schema was handed over.
    assert call["cwd_listing"] == []
    assert call["schema"]["additionalProperties"] is False
    # The per-task temp dir is gone afterwards.
    assert list((tmp_path / "data" / "tmp").iterdir()) == []


async def test_real_pages_kept_in_order_and_answer_rendered(tmp_path, stub, make_client):
    client = await make_client(codex_config(tmp_path, stub))
    status, body = await submit(client, images=three_pages())
    task = await wait_task(client, body["task"]["task_id"])
    assert task["status"] == "completed"
    answer = task["answer"]
    assert answer["inference_mode"] == "codex_chatgpt"
    assert len(answer["items"]) == 4
    # every asset referenced can be downloaded
    ids = set()

    def walk(x):
        if isinstance(x, dict):
            if "asset" in x and x["asset"]:
                ids.add(x["asset"]["id"])
            for v in x.values():
                walk(v)
        elif isinstance(x, list):
            for v in x:
                walk(v)
    walk(answer)
    assert ids
    for aid in ids:
        r = await client.get(f"/v1/assets/{aid}", headers=AUTH)
        assert r.status == 200 and r.content_type == "image/png"
    # no text typed: default request goes on stdin
    assert "No text was typed" in stub.calls()[0]["stdin"]


async def test_concurrent_tasks_respect_concurrency_limit(tmp_path, stub, make_client, monkeypatch):
    monkeypatch.setenv("STUB_DELAY", "0.5")
    client = await make_client(codex_config(tmp_path, stub, MAX_CONCURRENT_TASKS=1))
    results = await asyncio.gather(*[submit(client, text=f"q{i}") for i in range(3)])
    tasks = [await wait_task(client, b["task"]["task_id"]) for _, b in results]
    assert all(t["status"] == "completed" for t in tasks)
    spans = sorted((t["started_at"], t["finished_at"]) for t in tasks)
    for (s1, f1), (s2, f2) in zip(spans, spans[1:]):
        assert s2 >= f1  # never overlapping with one worker
    assert len(stub.calls()) == 3
