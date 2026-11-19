"""Run `codex exec` once per task, non-interactively.

argv (built as a list, never a shell string; prompt on stdin; images last because -i is variadic):

  codex exec --skip-git-repo-check --ephemeral --sandbox read-only --cd <empty dir>
             --color never --json --output-schema <schema.json> --output-last-message <last.json>
             [--ignore-user-config] [-m MODEL] [-c model_reasoning_effort="high"]
             -c approval_policy="never" -c web_search="disabled"
             [--oss --local-provider ollama|lmstudio -m LOCAL_MODEL]
             [-i img1 img2 ...]

The answer is taken only from --output-last-message (the structured final message), never from
the progress events on stdout. stdout/stderr go to files in the task's temp dir and are only
inspected to classify failures; they are never logged.
"""
from __future__ import annotations

import asyncio
import logging
import os
import re
import signal
import time
from pathlib import Path

from ..errors import TaskError
from . import RunRequest, Runner

log = logging.getLogger("wisp.runner")
MAX_LAST_MESSAGE = 1_000_000
LOGIN_CACHE_SECONDS = 300

_USAGE = re.compile(r"usage limit|rate limit|quota|too many requests|\b429\b|insufficient_quota|limit reached|"
                    r"hit your .*limit|purchase more credits", re.I)
_LOGIN = re.compile(r"not logged in|please log ?in|codex login|unauthori[sz]ed|\b401\b|authentication|"
                    r"auth\.json|refresh token|token (?:has )?expired|sign in", re.I)
_NO_IMAGE = re.compile(r"does not support (?:image|vision)|image input is not supported|"
                       r"model (?:does not|doesn't) support images|no vision|images? (?:are|is) not supported", re.I)
_OSS_DOWN = re.compile(r"connection refused|failed to connect|error connecting|couldn't connect|"
                       r"is (?:ollama|lm ?studio) running|server not reachable", re.I)


def classify_failure(text: str, *, local: bool) -> TaskError:
    if local and _NO_IMAGE.search(text):
        return TaskError("model_no_image_support")
    if local and _OSS_DOWN.search(text):
        return TaskError("cli_failed", "The local model provider is not reachable. Start Ollama / LM Studio on the Mac.")
    if _USAGE.search(text):
        return TaskError("usage_limit")
    if not local and _LOGIN.search(text):
        return TaskError("cli_not_logged_in")
    return TaskError("cli_failed")


def _tail(path: Path, limit: int = 64_000) -> str:
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - limit))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return ""


def _json_error_text(stdout_text: str) -> str:
    """Collect error messages from `--json` events (error / turn.failed) for classification."""
    import json

    found = []
    for line in stdout_text.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        typ = str(ev.get("type", ""))
        if "error" in typ or "failed" in typ:
            found.append(json.dumps(ev)[:2000])
    return "\n".join(found)


class CodexRunner(Runner):
    mode = "codex"

    def __init__(self, config, *, local: bool | None = None):
        self.config = config
        self.local = config.inference_mode == "local_model" if local is None else local
        self._login_ok_until = 0.0

    # ------------------------------------------------------------ argv
    def build_argv(self, *, cwd: Path, schema_path: Path, output_path: Path, images: list[Path]) -> list[str]:
        c = self.config
        argv = [c.codex_path, "exec", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only",
                "--cd", str(cwd), "--color", "never", "--json",
                "--output-schema", str(schema_path), "--output-last-message", str(output_path)]
        if not c.codex_use_user_config:
            argv.append("--ignore-user-config")
        argv += ["-c", 'approval_policy="never"', "-c", 'web_search="disabled"']
        if self.local:
            # Never falls back to the cloud: --oss pins the local provider for this run.
            argv += ["--oss", "--local-provider", c.local_provider, "-m", c.local_model]
        else:
            if c.codex_model:
                argv += ["-m", c.codex_model]
            if c.codex_reasoning_effort:
                argv += ["-c", f'model_reasoning_effort="{c.codex_reasoning_effort}"']
        if images:
            argv.append("-i")
            argv += [str(p) for p in images]
        return argv

    # ------------------------------------------------------------ preflight
    def binary_ok(self) -> bool:
        p = Path(self.config.codex_path)
        return p.is_absolute() and p.is_file() and os.access(p, os.X_OK)

    async def login_ok(self) -> bool:
        if time.monotonic() < self._login_ok_until:
            return True
        try:
            proc = await asyncio.create_subprocess_exec(
                self.config.codex_path, "login", "status", stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT, start_new_session=True)
        except (FileNotFoundError, PermissionError):
            raise TaskError("cli_not_found") from None
        try:
            out, _ = await asyncio.wait_for(proc.communicate(), timeout=30)
        except asyncio.TimeoutError:
            _kill_group(proc)
            await proc.wait()
            return False
        text = out.decode("utf-8", "replace")
        ok = proc.returncode == 0 and "logged in" in text.lower() and "not logged in" not in text.lower()
        if ok:
            self._login_ok_until = time.monotonic() + LOGIN_CACHE_SECONDS
        return ok

    async def readiness(self) -> TaskError | None:
        if not self.binary_ok():
            return TaskError("cli_not_found")
        if self.local:
            return None
        try:
            if not await self.login_ok():
                return TaskError("cli_not_logged_in")
        except TaskError as e:
            return e
        return None

    async def preflight(self) -> None:
        err = await self.readiness()
        if err:
            raise err

    # ------------------------------------------------------------ run
    async def run(self, req: RunRequest) -> str:
        await self.preflight()
        return await self.exec_once(req.workdir, req.prompt, req.images, req.schema_json,
                                    timeout=self.config.task_timeout_seconds)

    async def exec_once(self, workdir: Path, prompt: str, images: list[Path], schema_json: str, *,
                        timeout: float) -> str:
        cwd = workdir / "cwd"
        cwd.mkdir(parents=True, exist_ok=True)
        schema_path = workdir / "output_schema.json"
        schema_path.write_text(schema_json, encoding="utf-8")
        output_path = workdir / "last_message.json"
        stdout_path, stderr_path = workdir / "stdout.jsonl", workdir / "stderr.txt"
        argv = self.build_argv(cwd=cwd, schema_path=schema_path, output_path=output_path, images=images)
        env = dict(os.environ)
        env.update({"NO_COLOR": "1", "TERM": "dumb"})
        with open(stdout_path, "wb") as out_f, open(stderr_path, "wb") as err_f:
            try:
                proc = await asyncio.create_subprocess_exec(
                    *argv, stdin=asyncio.subprocess.PIPE, stdout=out_f, stderr=err_f, cwd=str(cwd), env=env,
                    start_new_session=True)
            except (FileNotFoundError, PermissionError, NotADirectoryError):
                raise TaskError("cli_not_found") from None
            try:
                try:
                    proc.stdin.write(prompt.encode("utf-8"))
                    await proc.stdin.drain()
                except (BrokenPipeError, ConnectionResetError):
                    pass
                finally:
                    proc.stdin.close()
                await asyncio.wait_for(proc.wait(), timeout=timeout)
            except asyncio.TimeoutError:
                await _terminate(proc)
                raise TaskError("cli_timeout", f"The solver did not finish within {int(timeout)} s.") from None
            except asyncio.CancelledError:
                await _terminate(proc)
                raise
        if proc.returncode != 0:
            text = _tail(stderr_path) + "\n" + _json_error_text(_tail(stdout_path, 256_000))
            raise classify_failure(text, local=self.local)
        try:
            size = output_path.stat().st_size
        except FileNotFoundError:
            text = _json_error_text(_tail(stdout_path, 256_000))
            if text:
                raise classify_failure(text, local=self.local)
            raise TaskError("invalid_model_output", "The solver finished without a final answer.") from None
        if size == 0 or size > MAX_LAST_MESSAGE:
            raise TaskError("invalid_model_output")
        return output_path.read_text(encoding="utf-8", errors="replace")


def _kill_group(proc, sig=signal.SIGKILL) -> None:
    try:
        os.killpg(proc.pid, sig)
    except (ProcessLookupError, PermissionError):
        pass


async def _terminate(proc) -> None:
    """Stop the whole process group: SIGTERM, then SIGKILL after a grace period."""
    _kill_group(proc, signal.SIGTERM)
    try:
        await asyncio.wait_for(proc.wait(), timeout=5)
    except asyncio.TimeoutError:
        pass
    _kill_group(proc, signal.SIGKILL)
    try:
        await asyncio.wait_for(proc.wait(), timeout=5)
    except asyncio.TimeoutError:
        log.warning("solver process did not exit after SIGKILL")
