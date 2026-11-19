"""Shared helpers. No test touches a real model, the network beyond localhost, or server/.env."""
from __future__ import annotations

import io
import json
import os
import socket
import stat
import sys
import uuid
from pathlib import Path

import pytest
from aiohttp import FormData
from PIL import Image

from wisp_server.app import MANAGER, create_app
from wisp_server.config import Config
from wisp_server.fake_samples import MAIN_SAMPLE

KEY = "test-pairing-key-0123456789abcdef"
AUTH = {"Authorization": f"Bearer {KEY}"}


@pytest.fixture(autouse=True)
def _no_external_network(monkeypatch):
    """Allow only loopback connections."""
    real_connect = socket.socket.connect

    def guarded(self, address):
        host = address[0] if isinstance(address, tuple) else address
        if isinstance(host, str) and host not in ("127.0.0.1", "::1", "localhost") and not host.startswith("/"):
            raise RuntimeError(f"tests must not connect to {host}")
        return real_connect(self, address)

    monkeypatch.setattr(socket.socket, "connect", guarded)


def make_config(tmp_path: Path, **env) -> Config:
    base = {"PAIRING_KEY": KEY, "INFERENCE_MODE": "fake", "FAKE_DELAY_SECONDS": "0",
            "DATA_DIR": str(tmp_path / "data"), "SERVER_NAME": "test-mac",
            "CODEX_PATH": str(tmp_path / "missing-codex")}
    base.update({k: str(v) for k, v in env.items()})
    return Config.from_env(base)


def png(w=120, h=80, color=(200, 30, 30), fmt="PNG", exif=None) -> bytes:
    img = Image.new("RGB", (w, h), color)
    buf = io.BytesIO()
    kw = {"exif": exif} if exif is not None else {}
    img.save(buf, format=fmt, **kw)
    return buf.getvalue()


def task_form(*, client_task_id=None, conversation_id=None, text=None, images=(), image_type="image/png") -> FormData:
    form = FormData(default_to_multipart=True)
    form.add_field("client_task_id", client_task_id or str(uuid.uuid4()))
    if conversation_id:
        form.add_field("conversation_id", conversation_id)
    if text is not None:
        form.add_field("text", text)
    for i, data in enumerate(images, 1):
        form.add_field("images", data, filename=f"user-secret-name-{i}.png", content_type=image_type)
    return form


async def submit(client, **kw):
    r = await client.post("/v1/tasks", data=task_form(**kw), headers=AUTH)
    return r.status, await r.json()


async def wait_task(client, task_id, wait=30):
    r = await client.get(f"/v1/tasks/{task_id}", params={"wait": str(wait)}, headers=AUTH)
    assert r.status == 200
    return (await r.json())["task"]


@pytest.fixture
def make_client(aiohttp_client):
    async def factory(config, **kw):
        app = create_app(config, **kw)
        client = await aiohttp_client(app)
        client.manager = app[MANAGER]
        return client
    return factory


STUB = r'''#!{python}
import json, os, sys, time, subprocess
args = sys.argv[1:]
if args[:2] == ["login", "status"]:
    if os.environ.get("STUB_LOGIN", "ok") == "ok":
        print("Logged in using ChatGPT")
        sys.exit(0)
    print("Not logged in", file=sys.stderr)
    sys.exit(1)
stdin = sys.stdin.read()
images = args[args.index("-i") + 1:] if "-i" in args else []
info = []
from PIL import Image
for p in images:
    with Image.open(p) as im:
        info.append({{"name": os.path.basename(p), "size": list(im.size), "exif": len(im.getexif()),
                      "format": im.format}})
out = args[args.index("--output-last-message") + 1]
schema = args[args.index("--output-schema") + 1]
entry = {{"argv": args, "stdin": stdin, "images": info, "cwd": os.getcwd(), "cwd_listing": os.listdir(os.getcwd()),
          "schema": json.load(open(schema)), "pid": os.getpid()}}
with open(os.environ["STUB_RECORD"], "a") as f:
    f.write(json.dumps(entry) + "\n")
mode = os.environ.get("STUB_MODE", "ok")
delay = float(os.environ.get("STUB_DELAY", "0"))
if delay:
    time.sleep(delay)
if mode == "sleep":
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
    open(os.environ["STUB_CHILD_PID"], "w").write(str(child.pid))
    time.sleep(120)
if mode == "exit1":
    print("thread panicked: something broke", file=sys.stderr); sys.exit(1)
if mode == "usage":
    print(json.dumps({{"type": "turn.failed", "error": {{"message": "You've hit your usage limit. Try again later."}}}}))
    sys.exit(1)
if mode == "unauth":
    print("Error: unexpected status 401 Unauthorized", file=sys.stderr); sys.exit(1)
if mode == "noimage":
    print("Error: this model does not support image input", file=sys.stderr); sys.exit(1)
if mode == "junk":
    open(out, "w").write("this is not json"); sys.exit(0)
if mode == "nooutput":
    sys.exit(0)
if "exactly one large number" in stdin:
    codes = os.environ.get("STUB_CODES", "1111,2222,3333").split(",")
    behavior = os.environ.get("STUB_PROBE", "all")
    if behavior == "none":
        nums = []
    elif len(images) == 1:
        nums = [codes[0]]
    else:
        nums = codes[1:3] if behavior == "all" else [codes[1]]
    open(out, "w").write(json.dumps({{"numbers": nums}}))
    sys.exit(0)
open(out, "w").write(open(os.environ["STUB_OUTPUT_FILE"]).read())
'''


class Stub:
    def __init__(self, tmp_path: Path):
        self.path = tmp_path / "bin" / "codex"
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.write_text(STUB.format(python=sys.executable))
        self.path.chmod(self.path.stat().st_mode | stat.S_IXUSR)
        self.record = tmp_path / "stub_calls.jsonl"
        self.output = tmp_path / "stub_output.json"
        self.set_output(MAIN_SAMPLE)

    def set_output(self, obj) -> None:
        self.output.write_text(obj if isinstance(obj, str) else json.dumps(obj, ensure_ascii=False))

    def calls(self) -> list[dict]:
        if not self.record.exists():
            return []
        return [json.loads(line) for line in self.record.read_text().splitlines() if line.strip()]


@pytest.fixture
def stub(tmp_path, monkeypatch) -> Stub:
    s = Stub(tmp_path)
    monkeypatch.setenv("STUB_RECORD", str(s.record))
    monkeypatch.setenv("STUB_OUTPUT_FILE", str(s.output))
    for var in ("STUB_MODE", "STUB_LOGIN", "STUB_DELAY", "STUB_PROBE", "STUB_CODES"):
        monkeypatch.delenv(var, raising=False)
    return s


def codex_config(tmp_path, stub: Stub, **env) -> Config:
    return make_config(tmp_path, INFERENCE_MODE="codex_chatgpt", CODEX_PATH=str(stub.path), **env)


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True
