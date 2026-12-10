"""seq / feed cursor semantics, long-poll, ack, and restart recovery."""
from __future__ import annotations

import asyncio
import time
import uuid

from conftest import AUTH, make_config, submit, wait_task

from wisp_server.app import create_app


async def feed(client, **params):
    r = await client.get("/v1/feed", params={k: str(v) for k, v in params.items()}, headers=AUTH)
    assert r.status == 200
    return await r.json()


async def test_seq_increases_on_every_change(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    _, b = await submit(client, text="a")
    created_seq = b["task"]["seq"]
    assert b["task"]["status"] == "queued"
    t = await wait_task(client, b["task"]["task_id"])
    assert t["status"] == "completed" and t["seq"] == created_seq + 2  # running, completed
    f = await feed(client)
    assert [x["seq"] for x in f["tasks"]] == [t["seq"]] and f["cursor"] == t["seq"] and f["has_more"] is False


async def test_feed_cursor_and_pagination(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    ids = []
    for i in range(5):
        _, b = await submit(client, text=f"t{i}")
        ids.append((await wait_task(client, b["task"]["task_id"]))["task_id"])
    f = await feed(client, since=0, limit=2)
    assert [t["task_id"] for t in f["tasks"]] == ids[-2:]           # most recent, ascending
    assert f["cursor"] == f["tasks"][-1]["seq"] and f["has_more"] is False
    seen, cursor, pages = [], 0, 0
    first = await feed(client, since=1, limit=2)
    assert first["has_more"] is True
    cursor = 1
    while True:
        page = await feed(client, since=cursor, limit=2)
        pages += 1
        seqs = [t["seq"] for t in page["tasks"]]
        assert seqs == sorted(seqs) and all(s > cursor for s in seqs)
        seen += [t["task_id"] for t in page["tasks"]]
        cursor = page["cursor"]
        if not page["has_more"]:
            break
    assert sorted(set(seen)) == sorted(ids) and len(seen) == len(ids)  # each task once, latest state
    empty = await feed(client, since=cursor, limit=2)
    assert empty == {"tasks": [], "cursor": cursor, "has_more": False, "history_mark": 0}
    far = await feed(client, since=10_000)
    assert far["cursor"] == 10_000


async def test_feed_long_poll_wakes_on_change(tmp_path, make_client):
    client = await make_client(make_config(tmp_path, FAKE_DELAY_SECONDS="0.2"))
    started = time.monotonic()
    nothing = await feed(client, since=0, wait=1)
    assert nothing["tasks"] == [] and nothing["cursor"] == 0 and time.monotonic() - started >= 0.9

    async def later():
        await asyncio.sleep(0.3)
        return await submit(client, text="late")
    waiter = asyncio.create_task(feed(client, since=0, wait=30))
    poster = asyncio.create_task(later())
    started = time.monotonic()
    got = await waiter
    assert time.monotonic() - started < 5
    assert got["tasks"] and got["tasks"][0]["status"] == "queued"
    await poster
    # waiting from that cursor returns the next change (running / completed)
    nxt = await feed(client, since=got["cursor"], wait=30)
    assert nxt["tasks"][0]["seq"] > got["cursor"]


async def test_task_long_poll_until_terminal(tmp_path, make_client):
    client = await make_client(make_config(tmp_path, FAKE_DELAY_SECONDS="0.5"))
    _, b = await submit(client, text="x")
    r = await client.get(f"/v1/tasks/{b['task']['task_id']}", params={"wait": "0"}, headers=AUTH)
    assert (await r.json())["task"]["status"] in ("queued", "running")
    t = await wait_task(client, b["task"]["task_id"], wait=30)
    assert t["status"] == "completed" and t["answer"]["schema_version"] == 1


async def test_many_waiters_are_cheap(tmp_path, make_client):
    import threading

    client = await make_client(make_config(tmp_path, FAKE_DELAY_SECONDS="0.3"))
    threads_before = threading.active_count()
    waiters = [asyncio.create_task(feed(client, since=0, wait=20)) for _ in range(50)]
    await asyncio.sleep(0.2)
    assert threading.active_count() <= threads_before + 2  # no thread per waiter
    await submit(client, text="wake everyone")
    results = await asyncio.wait_for(asyncio.gather(*waiters), timeout=10)
    assert all(r["tasks"] for r in results)


async def test_ack(tmp_path, make_client):
    client = await make_client(make_config(tmp_path))
    _, b = await submit(client, text="x")
    t = await wait_task(client, b["task"]["task_id"])
    url = f"/v1/tasks/{t['task_id']}/ack"
    r = await client.post(url, json={"device": "watch"}, headers=AUTH)
    a1 = (await r.json())["task"]
    assert r.status == 200 and a1["delivery"]["watch_received_at"] and a1["delivery"]["phone_received_at"] is None
    assert a1["seq"] > t["seq"] and a1["status"] == "completed"
    r = await client.post(url, json={"device": "watch"}, headers=AUTH)
    a2 = (await r.json())["task"]
    assert a2["delivery"] == a1["delivery"] and a2["seq"] == a1["seq"]  # idempotent, no new seq
    r = await client.post(url, json={"device": "phone"}, headers=AUTH)
    a3 = (await r.json())["task"]
    assert a3["delivery"]["phone_received_at"] and a3["seq"] > a2["seq"]
    f = await feed(client, since=a2["seq"])
    assert [x["task_id"] for x in f["tasks"]] == [t["task_id"]]
    for bad in ({"device": "tv"}, {}, ["watch"]):
        r = await client.post(url, json=bad, headers=AUTH)
        assert r.status == 400
    r = await client.post(url, data=b"not json", headers=AUTH)
    assert r.status == 400
    r = await client.post(f"/v1/tasks/{uuid.uuid4()}/ack", json={"device": "watch"}, headers=AUTH)
    assert r.status == 404


async def test_restart_recovery(tmp_path, aiohttp_client):
    slow = make_config(tmp_path, FAKE_DELAY_SECONDS="30", MAX_CONCURRENT_TASKS=1)
    fast_done = make_config(tmp_path)
    # 1) a completed task with assets
    app0 = create_app(fast_done)
    c0 = await aiohttp_client(app0)
    _, b = await submit(c0, text="done before restart")
    done = await wait_task(c0, b["task"]["task_id"])
    asset_id = done["answer"]["items"][0]["conclusion"][0]["asset"]["id"]
    await c0.close()
    # 2) one running, one queued when the service stops
    app1 = create_app(slow)
    c1 = await aiohttp_client(app1)
    _, running = await submit(c1, text="interrupted")
    _, queued = await submit(c1, text="never started")
    for _ in range(50):
        r = await c1.get(f"/v1/tasks/{running['task']['task_id']}", headers=AUTH)
        if (await r.json())["task"]["status"] == "running":
            break
        await asyncio.sleep(0.05)
    await c1.close()
    # 3) restart
    app2 = create_app(fast_done)
    c2 = await aiohttp_client(app2)
    t = await wait_task(c2, running["task"]["task_id"], wait=0)
    assert t["status"] == "failed"
    assert t["error"]["code"] == "internal_error" and t["error"]["retryable"] is True
    q = await wait_task(c2, queued["task"]["task_id"], wait=30)
    assert q["status"] == "completed"  # re-queued, ran once after restart
    d = await wait_task(c2, done["task_id"], wait=0)
    assert d["status"] == "completed" and d["answer"] == done["answer"]
    r = await c2.get(f"/v1/assets/{asset_id}", headers=AUTH)
    assert r.status == 200
    # seq keeps increasing across restarts
    assert t["seq"] > done["seq"]
    # duplicates across restarts are still recognised
    s, again = await submit(c2, client_task_id=done["client_task_id"], text="again")
    assert s == 200 and again["task"]["task_id"] == done["task_id"]
