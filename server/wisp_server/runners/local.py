"""INFERENCE_MODE=local_model: Codex CLI with --oss against Ollama or LM Studio on this Mac.

Before image tasks are accepted, the configured model must (1) be served by the provider,
(2) advertise vision where the provider reports capabilities, and (3) pass a real probe through
the same `codex exec --oss` path: one image with a random number (single-image support), then two
images with two different numbers that must both be reported (multi-image support). Any
incompatibility fails the task with model_no_image_support / model_multi_image_unsupported.
Images are never dropped and there is no cloud fallback: every exec carries --oss.
"""
from __future__ import annotations

import asyncio
import io
import json
import logging
import random
import shutil
import tempfile
from dataclasses import dataclass
from pathlib import Path

from ..errors import TaskError
from . import RunRequest, Runner
from .codex import CodexRunner

log = logging.getLogger("wisp.local")

PROBE_SCHEMA = json.dumps({
    "type": "object",
    "properties": {"numbers": {"type": "array", "items": {"type": "string"}}},
    "required": ["numbers"],
    "additionalProperties": False,
})
PROBE_PROMPT = ("Each attached image shows exactly one large number. Read them. Reply with JSON "
                '{"numbers": [...]} listing the number from every image, in the order the images are attached. '
                "Do not run commands.\n")


@dataclass
class ProbeResult:
    single_ok: bool
    multi_ok: bool


def probe_image(number: str) -> bytes:
    from PIL import Image, ImageDraw, ImageFont

    img = Image.new("RGB", (640, 360), "white")
    d = ImageDraw.Draw(img)
    try:
        font = ImageFont.load_default(size=160)
    except TypeError:  # very old Pillow
        font = ImageFont.load_default()
    box = d.textbbox((0, 0), number, font=font)
    w, h = box[2] - box[0], box[3] - box[1]
    d.text(((640 - w) / 2 - box[0], (360 - h) / 2 - box[1]), number, fill="black", font=font)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _random_codes(n: int) -> list[str]:
    rng = random.SystemRandom()
    codes: list[str] = []
    while len(codes) < n:
        c = str(rng.randint(1000, 9999))
        if c not in codes:
            codes.append(c)
    return codes


class LocalModelRunner(Runner):
    mode = "local"

    def __init__(self, config, codex: CodexRunner, *, code_factory=_random_codes):
        self.config = config
        self.codex = codex
        self.code_factory = code_factory
        self.probe_result: ProbeResult | None = None
        self.last_error: TaskError | None = None
        self._probe_lock = asyncio.Lock()
        self._startup_task: asyncio.Task | None = None

    # ------------------------------------------------------------ provider
    @property
    def base_url(self) -> str:
        c = self.config
        return c.ollama_base_url if c.local_provider == "ollama" else c.lmstudio_base_url

    async def provider_check(self) -> bool | None:
        """Raise if the provider or model is unavailable. Returns the advertised vision support
        (True / False) or None when the provider does not report capabilities."""
        import aiohttp

        c = self.config
        timeout = aiohttp.ClientTimeout(total=5)
        try:
            async with aiohttp.ClientSession(timeout=timeout) as s:
                if c.local_provider == "ollama":
                    async with s.get(f"{self.base_url}/api/tags") as r:
                        r.raise_for_status()
                        tags = await r.json()
                    names = {m.get("name") for m in tags.get("models", [])} | {m.get("model") for m in tags.get("models", [])}
                    wanted = {c.local_model, f"{c.local_model}:latest"}
                    if not names & wanted:
                        raise TaskError("cli_failed", f"Model {c.local_model} is not installed in Ollama. "
                                                      f"Run `ollama pull {c.local_model}` on the Mac.")
                    async with s.post(f"{self.base_url}/api/show", json={"model": c.local_model}) as r:
                        r.raise_for_status()
                        info = await r.json()
                    caps = info.get("capabilities")
                    return None if caps is None else "vision" in caps
                async with s.get(f"{self.base_url}/api/v0/models") as r:
                    r.raise_for_status()
                    data = await r.json()
                for m in data.get("data", []):
                    if m.get("id") == c.local_model:
                        typ = m.get("type")
                        return None if typ is None else typ == "vlm"
                raise TaskError("cli_failed", f"Model {c.local_model} is not available in LM Studio. "
                                              "Download it and load it in LM Studio on the Mac.")
        except TaskError:
            raise
        except Exception:  # noqa: BLE001 - any connection / HTTP / JSON problem
            raise TaskError("cli_failed", f"The local provider {c.local_provider} is not reachable at "
                                          f"{self.base_url}. Start it on the Mac.") from None

    # ------------------------------------------------------------ probe
    async def _ask(self, images: list[bytes]) -> list[str] | None:
        tmp = Path(tempfile.mkdtemp(prefix="probe-", dir=self.config.data_dir / "tmp"))
        try:
            paths = []
            for i, data in enumerate(images, 1):
                p = tmp / f"probe-{i}.png"
                p.write_bytes(data)
                paths.append(p)
            raw = await self.codex.exec_once(tmp, PROBE_PROMPT, paths, PROBE_SCHEMA,
                                             timeout=self.config.local_probe_timeout_seconds)
            try:
                nums = json.loads(raw).get("numbers")
            except (ValueError, AttributeError):
                return None
            return [str(n).strip() for n in nums] if isinstance(nums, list) else None
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    async def probe(self) -> ProbeResult:
        async with self._probe_lock:
            if self.probe_result is not None:
                return self.probe_result
            advertised = await self.provider_check()
            if advertised is False:
                self.probe_result = ProbeResult(False, False)
                return self.probe_result
            a, b, c = self.code_factory(3)
            try:
                single = await self._ask([probe_image(a)])
            except TaskError as e:
                if e.code != "model_no_image_support":
                    raise  # transient / provider problem: do not cache
                single = None
            single_ok = bool(single) and a in single
            multi_ok = False
            if single_ok:
                try:
                    multi = await self._ask([probe_image(b), probe_image(c)])
                except TaskError as e:
                    if e.code not in ("model_no_image_support", "cli_failed"):
                        raise
                    multi = None
                multi_ok = bool(multi) and b in multi and c in multi
            self.probe_result = ProbeResult(single_ok, multi_ok)
            log.info("local model probe: single_image=%s multi_image=%s", single_ok, multi_ok)
            return self.probe_result

    # ------------------------------------------------------------ Runner API
    async def startup(self) -> None:
        async def go():
            try:
                await self.probe()
                self.last_error = None
            except TaskError as e:
                self.last_error = e
                log.warning("local model not ready: %s", e.code)
            except Exception:  # noqa: BLE001
                log.exception("local model probe crashed")
        self._startup_task = asyncio.create_task(go())

    async def readiness(self) -> TaskError | None:
        if not self.codex.binary_ok():
            return TaskError("cli_not_found")
        try:
            await self.provider_check()
        except TaskError as e:
            return e
        p = self.probe_result
        if p is not None and not p.single_ok:
            return TaskError("model_no_image_support")
        if p is not None and not p.multi_ok:
            return TaskError("model_multi_image_unsupported")
        return None

    async def run(self, req: RunRequest) -> str:
        if not self.codex.binary_ok():
            raise TaskError("cli_not_found")
        advertised = await self.provider_check()
        if req.images:
            if advertised is False:
                raise TaskError("model_no_image_support",
                                f"The local model {self.config.local_model} does not accept images.")
            result = await self.probe()
            if not result.single_ok:
                raise TaskError("model_no_image_support",
                                f"The local model {self.config.local_model} failed the image probe.")
            if len(req.images) > 1 and not result.multi_ok:
                raise TaskError("model_multi_image_unsupported",
                                f"The local model {self.config.local_model} failed the two-image probe; "
                                "send one image per question or use a model that reads several images.")
        return await self.codex.exec_once(req.workdir, req.prompt, req.images, req.schema_json,
                                          timeout=self.config.task_timeout_seconds)

    async def close(self) -> None:
        if self._startup_task and not self._startup_task.done():
            self._startup_task.cancel()
