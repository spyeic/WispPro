"""INFERENCE_MODE=fake: no model. Returns fixed model outputs that go through the real pipeline.

Failure samples, so the apps can show error states:
- FAKE_FAILURE=<task error code> makes every task fail with that code, or
- put `[fake:<code>]` in the task text to fail just that task, e.g. `[fake:cli_timeout]`.
  `[fake:invalid_output]` returns malformed JSON so the real validation path rejects it.
- `[fake:delay=5]` overrides FAKE_DELAY_SECONDS for that task.
- `[fake:multipart]` answers a first message with the multi-part sample (questions 1 and 2, each
  with subparts (a) and (b)) instead of the main sample.
"""
from __future__ import annotations

import asyncio
import re

from ..errors import TASK_ERROR_CODES, TaskError
from ..fake_samples import sample_for
from . import RunRequest, Runner

DIRECTIVE = re.compile(r"\[fake:([a-z_]+)(?:=([0-9.]+))?\]")


class FakeRunner(Runner):
    mode = "fake"

    def __init__(self, config):
        self.config = config
        self.calls: list[RunRequest] = []
        # First-turn sample for every task ("multipart"); None: the main sample unless the text asks.
        self.sample: str | None = None

    async def run(self, req: RunRequest) -> str:
        self.calls.append(req)
        delay = self.config.fake_delay_seconds
        failure = self.config.fake_failure or None
        sample = self.sample
        for name, value in DIRECTIVE.findall(req.current_text or ""):
            if name == "delay" and value:
                delay = min(float(value), 600.0)
            elif name in TASK_ERROR_CODES or name == "invalid_output":
                failure = name
            elif name == "multipart":
                sample = name
        if delay:
            await asyncio.sleep(delay)
        if failure == "invalid_output":
            return '{"language": "en", "items": "not a list"}'
        if failure == "cli_timeout":
            raise TaskError("cli_timeout", f"The solver did not finish within {self.config.task_timeout_seconds} s.")
        if failure:
            raise TaskError(failure)
        return sample_for(req.is_followup, req.current_text, sample)
