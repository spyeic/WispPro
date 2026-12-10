"""POST /v1/history/clear: auth, busy refusal, rows and files gone, seq and the history mark."""
from __future__ import annotations

import asyncio
import sqlite3
import time

from conftest import AUTH, make_config, png, submit, wait_task


async def clear(client, headers=AUTH):
    r = await client.post("/v1/history/clear", headers=headers)
    return r.status, await r.json()


async def feed(client, **params):
    r = await client.get("/v1/feed", params={k: str(v) for k, v in params.items()}, headers=AUTH)
    assert r.status == 200
    return await r.json()


async def status(client):
    r = await client.get("/v1/status", headers=AUTH)
    assert r.status == 200
    return await r.json()


def count(config, table: str) -> int:
    db = sqlite3.connect(str(config.db_path))
    try:
        return db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]
    finally:
        db.close()


def files(directory) -> list:
    return [p for p in directory.rglob("*") if p.is_file()] if directory.exists() else []


async def solved(client, **kw):
    code, body = await submit(client, **kw)
    assert code == 201
    return await wait_task(client, body["task"]["task_id"])


async def test_clear_requires_the_pairing_key(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config)
    await solved(client, text="keep me")
    for headers in ({}, {"Authorization": "Bearer wrong-key"}):
        code, body = await clear(client, headers=headers)
        assert code == 401 and body["error"]["code"] == "unauthorized"
    assert count(config, "tasks") == 1


async def test_clear_refuses_while_a_task_is_queued_or_running(tmp_path, make_client):
    config = make_config(tmp_path, FAKE_DELAY_SECONDS="1.5")
    client = await make_client(config)
    code, body = await submit(client, text="slow")
    task_id = body["task"]["task_id"]
    code, err = await clear(client)
    assert code == 409 and err["error"]["code"] == "history_busy"
    assert "still being solved" in err["error"]["message"]
    # Running too, and the running model call is not cancelled.
    deadline = time.monotonic() + 5
    while (await wait_task(client, task_id, wait=0))["status"] != "running" and time.monotonic() < deadline:
        await asyncio.sleep(0.05)
    code, err = await clear(client)
    assert code == 409 and err["error"]["code"] == "history_busy"
    done = await wait_task(client, task_id)
    assert done["status"] == "completed" and done["answer"] is not None
    assert (await status(client))["history_mark"] == 0
    code, _ = await clear(client)
    assert code == 200


async def test_clear_deletes_rows_and_files_and_keeps_last_seq(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config)
    first = await solved(client, text="Solve all.", images=[png(), png(color=(10, 200, 10))])
    follow = await solved(client, text="Explain step 2.", conversation_id=first["conversation_id"])
    assert files(config.data_dir / "images") and files(config.data_dir / "assets")
    asset_ids = {a for a in (p.stem for p in (config.data_dir / "assets").glob("*.png"))}
    assert asset_ids
    last_seq = client.manager.store.last_seq
    assert last_seq >= follow["seq"]

    code, body = await clear(client)
    assert code == 200 and body["cleared"] is True
    assert body["history_mark"] == last_seq + 1  # the clear takes its own seq
    for table in ("tasks", "conversations", "images", "task_assets"):
        assert count(config, table) == 0, table
    assert files(config.data_dir / "images") == []
    assert files(config.data_dir / "assets") == []
    # seq kept and monotonic: meta.last_seq survives in the database and in a restart.
    db = sqlite3.connect(str(config.db_path))
    stored = int(db.execute("SELECT value FROM meta WHERE key='last_seq'").fetchone()[0])
    db.close()
    assert stored == body["history_mark"] == client.manager.store.last_seq
    # Reads of what was there are gone.
    r = await client.get(f"/v1/tasks/{first['task_id']}", headers=AUTH)
    assert r.status == 404
    r = await client.get(f"/v1/conversations/{first['conversation_id']}", headers=AUTH)
    assert r.status == 404
    r = await client.get(f"/v1/assets/{next(iter(asset_ids))}", headers=AUTH)
    assert r.status == 404


async def test_mark_advances_on_every_clear_and_survives_restart(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config)
    assert (await status(client))["history_mark"] == 0
    assert (await feed(client))["history_mark"] == 0
    _, a = await clear(client)        # an empty history still advances the mark
    _, b = await clear(client)
    assert 0 < a["history_mark"] < b["history_mark"]
    await solved(client, text="x")
    _, c = await clear(client)
    assert c["history_mark"] > b["history_mark"]
    await client.close()
    again = await make_client(make_config(tmp_path))
    assert (await status(again))["history_mark"] == c["history_mark"]
    t = await solved(again, text="after restart")
    assert t["seq"] > c["history_mark"]


async def test_mark_in_feed_and_status(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config)
    t = await solved(client, text="old")
    cursor = (await feed(client))["cursor"]
    assert cursor == t["seq"]
    _, body = await clear(client)
    mark = body["history_mark"]
    assert (await status(client))["history_mark"] == mark
    for since in (0, cursor, mark, mark + 100):
        f = await feed(client, since=since)
        assert f["tasks"] == [] and f["history_mark"] == mark and f["has_more"] is False
        assert f["cursor"] == since  # contract unchanged: `since` when the list is empty


async def test_feed_long_poll_wakes_on_clear(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config)
    t = await solved(client, text="old")
    waiter = asyncio.create_task(feed(client, since=t["seq"], wait=30))
    await asyncio.sleep(0.3)
    started = time.monotonic()
    _, body = await clear(client)
    got = await waiter
    assert time.monotonic() - started < 5
    assert got["tasks"] == [] and got["history_mark"] == body["history_mark"]


async def test_new_task_after_clear_syncs_normally(tmp_path, make_client):
    config = make_config(tmp_path)
    client = await make_client(config)
    old = await solved(client, text="old", images=[png()])
    cursor = (await feed(client))["cursor"]
    _, body = await clear(client)
    mark = body["history_mark"]
    # The same client_task_id can be sent again: the old task is gone.
    code, created = await submit(client, text="new", client_task_id=old["client_task_id"],
                                 conversation_id=old["conversation_id"])
    assert code == 201 and created["task"]["task_id"] != old["task_id"]
    new = await wait_task(client, created["task"]["task_id"])
    assert new["status"] == "completed" and new["seq"] > mark
    # A client with a pre-clear cursor and a fresh client both receive it, and only it.
    for since in (cursor, mark, 0):
        f = await feed(client, since=since)
        assert [x["task_id"] for x in f["tasks"]] == [new["task_id"]]
        assert f["history_mark"] == mark
    # Its assets download, and the follow-up context does not see the cleared turn.
    for item in new["answer"]["items"]:
        for inline in item["conclusion"]:
            if inline.get("asset"):
                r = await client.get(inline["asset"]["url"], headers=AUTH)
                assert r.status == 200
    r = await client.get(f"/v1/conversations/{new['conversation_id']}", headers=AUTH)
    conv = (await r.json())["conversation"]
    assert [x["task_id"] for x in conv["tasks"]] == [new["task_id"]]
    r = await client.post(f"/v1/tasks/{new['task_id']}/ack", json={"device": "watch"}, headers=AUTH)
    assert r.status == 200 and (await r.json())["task"]["seq"] > new["seq"]


async def test_clear_logs_no_content(tmp_path, make_client, caplog):
    config = make_config(tmp_path)
    client = await make_client(config)
    caplog.set_level("DEBUG")
    await solved(client, text="Secret question text")
    await clear(client)
    assert "history cleared" in caplog.text
    assert "Secret question text" not in caplog.text
