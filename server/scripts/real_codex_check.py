"""Manual check against the real, logged-in Codex CLI (consumes ChatGPT plan quota; run sparingly).

Runs the full service pipeline in-process: HTTP submit -> one `codex exec` -> validation ->
formula / plot rendering -> stored Answer. Uses the self-made three-page question from
wisp_server.sample_images (stem, chart, options; correct answer: Q = 40, P = 12, option A).

  WISP_CHECK_DIR=$(mktemp -d -t wisp-real)
  .venv/bin/python scripts/real_codex_check.py --out "$WISP_CHECK_DIR"        # 3 images, one call
  .venv/bin/python scripts/real_codex_check.py --out "$WISP_CHECK_DIR" --followup "Explain step 2."

The follow-up reuses the data dir and conversation of the previous run (scenario D).
Writes argv.json, answer.json, events.jsonl (Codex progress events, for diagnosis only) and the
assets into --out.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import shutil
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from aiohttp import FormData  # noqa: E402
from aiohttp.test_utils import TestClient, TestServer  # noqa: E402

from wisp_server.app import create_app  # noqa: E402
from wisp_server.config import Config  # noqa: E402
from wisp_server.runners.codex import CodexRunner  # noqa: E402
from wisp_server.sample_images import three_pages  # noqa: E402

KEY = "real-check-local-key-not-a-secret-0000"


class RecordingRunner(CodexRunner):
    def __init__(self, config, out: Path):
        super().__init__(config)
        self.out = out

    async def exec_once(self, workdir, prompt, images, schema_json, *, timeout):
        argv = self.build_argv(cwd=workdir / "cwd", schema_path=workdir / "output_schema.json",
                               output_path=workdir / "last_message.json", images=images)
        n = len(list(self.out.glob("argv*.json")))
        (self.out / f"argv{n or ''}.json").write_text(json.dumps(argv, indent=2))
        (self.out / f"prompt{n or ''}.txt").write_text(prompt)
        try:
            return await super().exec_once(workdir, prompt, images, schema_json, timeout=timeout)
        finally:
            for name in ("stdout.jsonl", "stderr.txt", "last_message.json"):
                if (workdir / name).exists():
                    shutil.copyfile(workdir / name, self.out / f"{n or ''}{name}")


async def main(args) -> int:
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    state_file = out / "state.json"
    state = json.loads(state_file.read_text()) if state_file.exists() else {}
    env = {"PAIRING_KEY": KEY, "INFERENCE_MODE": "codex_chatgpt", "DATA_DIR": str(out / "data"),
           "CODEX_PATH": args.codex, "CODEX_MODEL": args.model, "CODEX_REASONING_EFFORT": args.effort,
           "TASK_TIMEOUT_SECONDS": str(args.timeout)}
    config = Config.from_env(env)
    runner = RecordingRunner(config, out)
    app = create_app(config, runner=runner)
    headers = {"Authorization": f"Bearer {KEY}"}
    async with TestClient(TestServer(app)) as client:
        ready = await (await client.get("/v1/status", headers=headers)).json()
        print("status:", json.dumps(ready))
        if not ready["runner_ready"]:
            return 1
        form = FormData(default_to_multipart=True)
        form.add_field("client_task_id", str(uuid.uuid4()))
        if args.followup:
            form.add_field("conversation_id", state["conversation_id"])
            form.add_field("text", args.followup)
        else:
            form.add_field("text", "Solve it.")
            for i, data in enumerate(three_pages(), 1):
                form.add_field("images", data, filename=f"page{i}.png", content_type="image/png")
        t0 = time.monotonic()
        r = await client.post("/v1/tasks", data=form, headers=headers)
        task = (await r.json())["task"]
        r = await client.get(f"/v1/tasks/{task['task_id']}", params={"wait": "600"}, headers=headers)
        task = (await r.json())["task"]
        print(f"status={task['status']} seconds={time.monotonic() - t0:.1f}")
        suffix = "_followup" if args.followup else ""
        (out / f"task{suffix}.json").write_text(json.dumps(task, indent=2, ensure_ascii=False))
        state["conversation_id"] = task["conversation_id"]
        state_file.write_text(json.dumps(state))
        if task["status"] != "completed":
            print("error:", json.dumps(task["error"]))
            return 1
        answer = task["answer"]
        print("title:", answer["title"], "| language:", answer["language"], "| notice:", answer["notice"])
        for it in answer["items"]:
            concl = "".join(i.get("text") or i.get("plain", "") for i in it["conclusion"])
            kinds = [b["type"] for b in it["blocks"]]
            print(f"  item {it['label']}: {concl} | blocks={kinds}")
    return 0


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--out", required=True)
    p.add_argument("--followup")
    p.add_argument("--codex", default="codex")
    p.add_argument("--model", default="")
    p.add_argument("--effort", default="high")
    p.add_argument("--timeout", type=int, default=300)
    sys.exit(asyncio.run(main(p.parse_args())))
