"""Task lifecycle: submit (idempotent), queue, run, context assembly, long-poll, ack, recovery, retention.

Restart policy: tasks that were `running` when the service stopped become `failed` with
`internal_error` (retryable: true); they are NOT re-run automatically because the interrupted
model call may already have consumed quota. Tasks still `queued` never started, so they are
re-queued in their original order.
"""
from __future__ import annotations

import asyncio
import json
import logging
import shutil
import tempfile
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

from .answer_builder import answer_to_plain, build_answer
from .assets import AssetStore
from .errors import RequestError, TaskError
from .images import NormalizedImage
from .model_schema import ModelOutputError, parse_model_output, schema_json
from .prompt import ContextTurn, PromptParts, build_prompt
from .runners import RunRequest, Runner
from .store import TERMINAL, Store, row_to_task

log = logging.getLogger("wisp.tasks")
RESTART_MESSAGE = "The Mac service restarted while this task was running. Send it again."


def iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Notifier:
    """Wakes every long-poll waiter on any state change. No thread per waiter."""

    def __init__(self):
        self._event = asyncio.Event()

    @property
    def event(self) -> asyncio.Event:
        return self._event

    def notify(self) -> None:
        self._event.set()
        self._event = asyncio.Event()


@dataclass
class Context:
    parts: PromptParts
    image_paths: list[Path]
    images_unavailable: int = 0
    attachments_expired: bool = False
    turns: list = field(default_factory=list)


class TaskManager:
    def __init__(self, config, store: Store, assets: AssetStore, runner: Runner, *,
                 clock=time.time, new_id=lambda: str(uuid.uuid4())):
        self.config = config
        self.store = store
        self.assets = assets
        self.runner = runner
        self.clock = clock
        self.new_id = new_id
        self.notifier = Notifier()
        self.images_dir = config.data_dir / "images"
        self.tmp_dir = config.data_dir / "tmp"
        self.images_dir.mkdir(parents=True, exist_ok=True)
        self.tmp_dir.mkdir(parents=True, exist_ok=True)
        self.queue: asyncio.Queue[str] = asyncio.Queue()
        self._workers: list[asyncio.Task] = []
        self._cleanup_task: asyncio.Task | None = None
        self._conv_locks: dict[str, asyncio.Lock] = {}
        self._active_tmp: set[Path] = set()

    # ------------------------------------------------------------ lifecycle
    async def start(self, *, background: bool = True) -> None:
        shutil.rmtree(self.tmp_dir, ignore_errors=True)
        self.tmp_dir.mkdir(parents=True, exist_ok=True)
        self.recover()
        await self.runner.startup()
        if background:
            self._workers = [asyncio.create_task(self._worker(), name=f"wisp-worker-{i}")
                             for i in range(self.config.max_concurrent_tasks)]
            self._cleanup_task = asyncio.create_task(self._cleanup_loop(), name="wisp-cleanup")

    async def stop(self) -> None:
        for t in [*self._workers, *( [self._cleanup_task] if self._cleanup_task else [])]:
            t.cancel()
        for t in [*self._workers, *([self._cleanup_task] if self._cleanup_task else [])]:
            try:
                await t
            except (asyncio.CancelledError, Exception):  # noqa: BLE001
                pass
        self._workers = []
        await self.runner.close()

    def recover(self) -> None:
        now = self.clock()
        for row in self.store.tasks_with_status("running"):
            err = TaskError("internal_error", RESTART_MESSAGE, retryable=True)
            self.store.update_task(row["task_id"], status="failed", finished_at=iso(now),
                                   error_json=json.dumps(err.to_json()))
            log.info("task=%s status=failed error=internal_error reason=restart", row["task_id"])
        for row in self.store.tasks_with_status("queued"):
            imgs = self.store.task_images(row["task_id"])
            if len(imgs) != row["image_count"] or any(not Path(i["path"]).exists() for i in imgs):
                err = TaskError("internal_error", RESTART_MESSAGE, retryable=True)
                self.store.update_task(row["task_id"], status="failed", finished_at=iso(now),
                                       error_json=json.dumps(err.to_json()))
                continue
            self.queue.put_nowait(row["task_id"])
            log.info("task=%s status=queued reason=requeued_after_restart", row["task_id"])

    # ------------------------------------------------------------ submit
    def existing(self, client_task_id: str) -> dict | None:
        row = self.store.task_by_client_id(client_task_id)
        return row_to_task(row) if row else None

    async def submit(self, client_task_id: str, conversation_id: str | None, text: str | None,
                     images: list[NormalizedImage]) -> tuple[dict, bool]:
        # Check-then-insert runs without an await in between, so it is atomic on the event loop:
        # two simultaneous identical POSTs produce one task and one solver process.
        row = self.store.task_by_client_id(client_task_id)
        if row is not None:
            return row_to_task(row), False
        if self.store.active_count() >= self.config.max_queued_tasks + self.config.max_concurrent_tasks:
            raise RequestError(429, "queue_full", "Too many tasks are waiting. Try again in a moment.")
        now = self.clock()
        task_id = self.new_id()
        conv = conversation_id or self.new_id()
        row = self.store.insert_task(task_id=task_id, client_task_id=client_task_id, conversation_id=conv,
                                     now_iso=iso(now), now_ts=now, text=text, image_count=len(images))
        self.notifier.notify()
        log.info("task=%s status=queued", task_id)
        try:
            entries = await asyncio.to_thread(self._write_images, task_id, images)
            self.store.add_images(task_id, entries, now)
        except Exception:  # noqa: BLE001
            log.exception("task=%s status=failed error=internal_error reason=image_write", task_id)
            row = self._fail(task_id, TaskError("internal_error"))
            return row_to_task(row), True
        self.queue.put_nowait(task_id)
        return row_to_task(self.store.task(task_id)), True

    def _write_images(self, task_id: str, images: list[NormalizedImage]) -> list[tuple[int, str, int]]:
        if not images:
            return []
        d = self.images_dir / task_id
        d.mkdir(parents=True, exist_ok=True)
        out = []
        for i, img in enumerate(images, 1):
            p = d / f"{i:02d}.{img.ext}"
            p.write_bytes(img.data)
            out.append((i, str(p), len(img.data)))
        return out

    # ------------------------------------------------------------ execution
    async def _worker(self) -> None:
        while True:
            task_id = await self.queue.get()
            try:
                await self.execute(task_id)
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001
                log.exception("task=%s status=failed error=internal_error", task_id)
                try:
                    self._fail(task_id, TaskError("internal_error"))
                except Exception:  # noqa: BLE001
                    pass
            finally:
                self.queue.task_done()

    def _lock_for(self, conversation_id: str) -> asyncio.Lock:
        lock = self._conv_locks.get(conversation_id)
        if lock is None:
            lock = self._conv_locks[conversation_id] = asyncio.Lock()
        return lock

    def _fail(self, task_id: str, err: TaskError):
        row = self.store.update_task(task_id, status="failed", finished_at=iso(self.clock()),
                                     error_json=json.dumps(err.to_json()))
        self.notifier.notify()
        return row

    async def execute(self, task_id: str) -> None:
        row = self.store.task(task_id)
        if row is None or row["status"] != "queued":
            return
        async with self._lock_for(row["conversation_id"]):
            started = self.clock()
            mono = time.monotonic()
            row = self.store.update_task(task_id, status="running", started_at=iso(started))
            self.notifier.notify()
            log.info("task=%s status=running", task_id)
            tmp = Path(tempfile.mkdtemp(prefix="task-", dir=self.tmp_dir))
            self._active_tmp.add(tmp)
            try:
                ctx = self.assemble_context(row)
                if ctx.attachments_expired:
                    raise TaskError("attachments_expired")
                img_dir = tmp / "images"
                img_dir.mkdir()
                attached = []
                for n, src in enumerate(ctx.image_paths, 1):
                    dst = img_dir / f"image-{n:02d}{src.suffix}"
                    shutil.copyfile(src, dst)
                    attached.append(dst)
                req = RunRequest(task_id=task_id, prompt=build_prompt(ctx.parts), images=attached,
                                 current_text=row["request_text"], is_followup=bool(ctx.turns), workdir=tmp,
                                 schema_json=schema_json(), current_image_count=row["image_count"])
                raw = await self.runner.run(req)
                try:
                    out = parse_model_output(raw)
                    if out.needs_earlier_images and ctx.images_unavailable and not row["image_count"]:
                        raise TaskError("attachments_expired")
                    answer, asset_ids = await asyncio.to_thread(
                        build_answer, out, self.assets, model=self.config.model_name,
                        inference_mode=self.config.inference_mode, default_language=self.config.default_language)
                except ModelOutputError:
                    raise TaskError("invalid_model_output") from None
                self.store.set_task_assets(task_id, asset_ids)
                self.store.update_task(task_id, status="completed", finished_at=iso(self.clock()),
                                       answer_json=json.dumps(answer, ensure_ascii=False))
                self.notifier.notify()
                log.info("task=%s status=completed duration=%.1fs", task_id, time.monotonic() - mono)
            except TaskError as e:
                self._fail(task_id, e)
                log.info("task=%s status=failed duration=%.1fs error=%s", task_id, time.monotonic() - mono, e.code)
            except asyncio.CancelledError:
                # Shutdown: the subprocess was terminated; the row stays `running` and is recovered on restart.
                raise
            except Exception:  # noqa: BLE001
                log.exception("task=%s status=failed error=internal_error", task_id)
                self._fail(task_id, TaskError("internal_error"))
            finally:
                self._active_tmp.discard(tmp)
                shutil.rmtree(tmp, ignore_errors=True)

    # ------------------------------------------------------------ conversation context
    def assemble_context(self, row) -> Context:
        c = self.config
        now = self.clock()
        priors = self.store.prior_tasks(row["conversation_id"], row["created_ts"], row["task_id"])
        turns, chars = [], 0
        for p in priors:  # newest first
            if p["status"] != "completed" or not p["answer_json"]:
                continue
            if len(turns) >= c.context_max_turns or now - p["created_ts"] > c.context_max_age_seconds:
                break
            plain = answer_to_plain(json.loads(p["answer_json"]))
            size = len(plain) + len(p["request_text"] or "")
            if chars + size > c.context_max_chars:
                break
            chars += size
            turns.append((p, plain))
        # Re-attach recent original images, newest turn first, whole turns only, within count/bytes limits.
        selected: dict[str, list[Path]] = {}
        unavailable: dict[str, int] = {}
        count = size_sum = 0
        for p, _ in turns:
            if not p["image_count"]:
                continue
            imgs = self.store.task_images(p["task_id"])
            live = [i for i in imgs if not i["expired"] and Path(i["path"]).exists()]
            missing = p["image_count"] - len(live)
            nbytes = sum(i["bytes"] for i in live)
            if live and count + len(live) <= c.context_max_images and size_sum + nbytes <= c.context_max_image_bytes:
                selected[p["task_id"]] = [Path(i["path"]) for i in live]
                count += len(live)
                size_sum += nbytes
            else:
                missing = p["image_count"]
            if missing:
                unavailable[p["task_id"]] = missing
        turns.reverse()  # oldest first
        image_paths: list[Path] = []
        ctx_turns = []
        for p, plain in turns:
            paths = selected.get(p["task_id"], [])
            numbers = list(range(len(image_paths) + 1, len(image_paths) + len(paths) + 1))
            image_paths += paths
            ctx_turns.append(ContextTurn(when=p["created_at"], user_text=p["request_text"], image_numbers=numbers,
                                         images_unavailable=unavailable.get(p["task_id"], 0), answer_plain=plain))
        current = [Path(i["path"]) for i in self.store.task_images(row["task_id"])]
        current_numbers = list(range(len(image_paths) + 1, len(image_paths) + len(current) + 1))
        image_paths += current
        n_unavailable = sum(unavailable.values())
        # Deterministic expiry: a follow-up without new images, in a conversation whose earlier images are
        # gone, with no usable earlier turn left in context -> ask the user to re-upload.
        expired = False
        if not current and not ctx_turns:
            had_images = any(p["image_count"] for p in priors)
            if had_images and not any(
                    not i["expired"] and Path(i["path"]).exists()
                    for p in priors if p["image_count"] for i in self.store.task_images(p["task_id"])):
                expired = True
        parts = PromptParts(current_text=row["request_text"], current_image_numbers=current_numbers,
                            turns=ctx_turns, default_language=c.default_language)
        return Context(parts=parts, image_paths=image_paths, images_unavailable=n_unavailable,
                       attachments_expired=expired, turns=ctx_turns)

    # ------------------------------------------------------------ reads / long-poll
    async def _wait(self, ready, wait: float):
        loop = asyncio.get_running_loop()
        deadline = loop.time() + wait
        while True:
            ev = self.notifier.event  # grab before checking so no wake-up is lost
            result, done = ready()
            remaining = deadline - loop.time()
            if done or remaining <= 0:
                return result
            try:
                await asyncio.wait_for(ev.wait(), timeout=remaining)
            except asyncio.TimeoutError:
                pass

    async def get_task(self, task_id: str, wait: float = 0) -> dict | None:
        def ready():
            row = self.store.task(task_id)
            if row is None:
                return None, True
            return row_to_task(row), row["status"] in TERMINAL
        return await self._wait(ready, wait)

    async def feed(self, since: int, limit: int, wait: float = 0) -> dict:
        mark_at_start = self.store.history_mark

        def ready():
            rows, has_more = self.store.feed(since, limit)
            tasks = [row_to_task(r) for r in rows]
            cursor = max((t["seq"] for t in tasks), default=since)
            mark = self.store.history_mark
            # A clear during the wait is news too: the client purges on the new mark.
            return ({"tasks": tasks, "cursor": cursor, "has_more": has_more, "history_mark": mark},
                    bool(tasks) or mark != mark_at_start)
        return await self._wait(ready, wait)

    def conversation(self, conversation_id: str) -> dict | None:
        conv = self.store.conversation(conversation_id)
        if conv is None:
            return None
        return {"conversation_id": conv["conversation_id"], "created_at": conv["created_at"],
                "updated_at": conv["updated_at"],
                "images_available": self.store.conversation_images_available(conversation_id),
                "tasks": [row_to_task(r) for r in self.store.conversation_tasks(conversation_id)]}

    def ack(self, task_id: str, device: str) -> dict | None:
        row = self.store.task(task_id)
        if row is None:
            return None
        col = f"{device}_received_at"
        if row[col] is None:
            row = self.store.update_task(task_id, **{col: iso(self.clock())})
            self.notifier.notify()
            log.info("task=%s delivered=%s", task_id, device)
        return row_to_task(row)

    # ------------------------------------------------------------ clear history
    def clear_history(self) -> int:
        """Deletes all conversations, tasks, images and answer assets, rows and files.

        Refused with 409 `history_busy` while a task is queued or running: a running model call is
        never cancelled. The busy check and the delete run without an await in between, so no
        submit can slip in on the event loop. Returns the new history mark.
        """
        if self.store.active_count() > 0:
            raise RequestError(409, "history_busy",
                               "A question is still being solved. Try again when it finishes.")
        mark, image_paths = self.store.clear_history()
        self._conv_locks.clear()
        for p in image_paths:
            Path(p).unlink(missing_ok=True)
        if self.images_dir.exists():
            for d in self.images_dir.iterdir():
                if d.is_dir():
                    shutil.rmtree(d, ignore_errors=True)
                else:
                    d.unlink(missing_ok=True)
        for aid in self.assets.ids():
            self.assets.delete(aid)
        self.notifier.notify()
        log.info("history cleared mark=%d", mark)
        return mark

    # ------------------------------------------------------------ retention
    async def _cleanup_loop(self) -> None:
        while True:
            try:
                self.cleanup_once()
            except Exception:  # noqa: BLE001
                log.exception("cleanup failed")
            await asyncio.sleep(self.config.cleanup_interval_seconds)

    def cleanup_once(self) -> dict:
        c = self.config
        now = self.clock()
        stats = {"images": 0, "tasks": 0, "assets": 0}
        for img in self.store.images_older_than(now - c.image_retention_seconds):
            Path(img["path"]).unlink(missing_ok=True)
            self.store.mark_image_expired(img["task_id"], img["idx"])
            stats["images"] += 1
            try:
                Path(img["path"]).parent.rmdir()
            except OSError:
                pass
        for t in self.store.expired_tasks(now - c.task_retention_days * 86400, c.max_stored_tasks):
            for img in self.store.task_images(t["task_id"]):
                Path(img["path"]).unlink(missing_ok=True)
            shutil.rmtree(self.images_dir / t["task_id"], ignore_errors=True)
            self.store.delete_task(t["task_id"])
            stats["tasks"] += 1
        self.store.delete_empty_conversations()
        referenced = self.store.referenced_assets()
        wall = time.time()
        for aid in self.assets.ids() - referenced:
            p = self.assets.path(aid)
            try:
                if wall - p.stat().st_mtime > 3600:  # never race an answer that is being built
                    p.unlink()
                    stats["assets"] += 1
            except FileNotFoundError:
                pass
        for d in self.tmp_dir.iterdir():
            if d not in self._active_tmp and d.name.startswith("task-"):
                try:
                    if wall - d.stat().st_mtime > c.task_timeout_seconds * 2:
                        shutil.rmtree(d, ignore_errors=True)
                except FileNotFoundError:
                    pass
        return stats
