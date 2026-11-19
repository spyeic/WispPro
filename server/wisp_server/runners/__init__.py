"""Solvers. Each run is one model invocation that returns the model's raw final message."""
from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path

from ..errors import TaskError


@dataclass
class RunRequest:
    task_id: str
    prompt: str
    images: list[Path]          # attachment order == order the model sees them
    current_text: str | None
    is_followup: bool
    workdir: Path               # this task's private temp directory (removed afterwards)
    schema_json: str = ""
    current_image_count: int = 0
    meta: dict = field(default_factory=dict)


class Runner:
    """Interface. `run` returns the raw final message (JSON text) or raises TaskError."""

    mode = "abstract"

    async def startup(self) -> None:
        return None

    async def readiness(self) -> TaskError | None:
        return None

    async def run(self, req: RunRequest) -> str:  # pragma: no cover - interface
        raise NotImplementedError

    async def close(self) -> None:
        return None


def make_runner(config) -> Runner:
    if config.inference_mode == "fake":
        from .fake import FakeRunner

        return FakeRunner(config)
    from .codex import CodexRunner

    if config.inference_mode == "local_model":
        from .local import LocalModelRunner

        return LocalModelRunner(config, CodexRunner(config))
    return CodexRunner(config)


__all__ = ["RunRequest", "Runner", "TaskError", "make_runner"]
