"""aiohttp application implementing shared/contract.md (API v1)."""
from __future__ import annotations

import asyncio
import hmac
import json
import logging
import os
import re
import uuid

from aiohttp import web

from . import API_VERSION, SERVICE
from .assets import ASSET_ID, AssetStore
from .errors import RequestError
from .images import check_declared_type, normalize
from .runners import make_runner
from .store import Store
from .tasks import TaskManager

log = logging.getLogger("wisp.http")
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
CONFIG = web.AppKey("config", object)
MANAGER = web.AppKey("manager", TaskManager)
ASSETS = web.AppKey("assets", AssetStore)
STORE = web.AppKey("store", Store)
DECODE_SEM = web.AppKey("decode_sem", asyncio.Semaphore)


def error_response(status: int, code: str, message: str) -> web.Response:
    return web.json_response({"error": {"code": code, "message": message}}, status=status)


def _uuid(value: str | None, name: str, *, required: bool) -> str | None:
    if value is None or value == "":
        if required:
            raise RequestError(400, "invalid_request", f"{name} is required.")
        return None
    if not UUID_RE.match(value):
        raise RequestError(400, "invalid_request", f"{name} must be a UUID.")
    return value.lower()


def _int_param(request: web.Request, name: str, default: int, lo: int, hi: int) -> int:
    raw = request.query.get(name)
    if raw is None or raw == "":
        return default
    try:
        v = int(raw)
    except ValueError:
        raise RequestError(400, "invalid_request", f"{name} must be an integer.") from None
    if not lo <= v <= hi:
        raise RequestError(400, "invalid_request", f"{name} must be between {lo} and {hi}.")
    return v


@web.middleware
async def error_middleware(request: web.Request, handler):
    try:
        return await handler(request)
    except RequestError as e:
        return error_response(e.status, e.code, e.message)
    except web.HTTPNotFound:
        return error_response(404, "not_found", "Not found.")
    except web.HTTPMethodNotAllowed:
        return error_response(405, "invalid_request", "Method not allowed.")
    except web.HTTPRequestEntityTooLarge:
        return error_response(413, "image_too_large", "The request body is too large.")
    except web.HTTPException as e:
        return error_response(e.status, "invalid_request", e.reason or "Invalid request.")
    except asyncio.CancelledError:
        raise
    except Exception:  # noqa: BLE001
        log.exception("unhandled error")
        return error_response(500, "internal_error", "Internal error.")


@web.middleware
async def auth_middleware(request: web.Request, handler):
    path = request.path
    if path.startswith("/v1/") and path != "/v1/health":
        expected = request.app[CONFIG].pairing_key.encode("utf-8")
        header = request.headers.get("Authorization", "")
        token = header[7:].strip() if header[:7].lower() == "bearer " else ""
        if not hmac.compare_digest(token.encode("utf-8"), expected):
            raise RequestError(401, "unauthorized", "Missing or wrong pairing key.")
    return await handler(request)


# ---------------------------------------------------------------- handlers

async def health(request: web.Request) -> web.Response:
    return web.json_response({"ok": True, "service": SERVICE, "api_version": API_VERSION})


async def status(request: web.Request) -> web.Response:
    c = request.app[CONFIG]
    manager = request.app[MANAGER]
    err = await manager.runner.readiness()
    return web.json_response({
        "service": SERVICE, "api_version": API_VERSION, "server_name": c.server_name,
        "inference_mode": c.inference_mode, "model": c.model_name, "data_leaves_lan": c.data_leaves_lan,
        "runner_ready": err is None,
        "runner_error": None if err is None else {"code": err.code, "message": err.message},
        "limits": c.public_limits(),
        "history_mark": manager.store.history_mark,
    })


async def _read_part(part, limit: int) -> bytes | None:
    """Read a part up to `limit` bytes; None if it is larger."""
    chunks, size = [], 0
    while True:
        chunk = await part.read_chunk(64 * 1024)
        if not chunk:
            break
        size += len(chunk)
        if size > limit:
            return None
        chunks.append(chunk)
    return b"".join(chunks)


async def create_task(request: web.Request) -> web.Response:
    c = request.app[CONFIG]
    manager = request.app[MANAGER]
    fields: dict[str, str] = {}
    raw_images: list[tuple[bytes, str]] = []
    pending_error: RequestError | None = None
    text_limit_bytes = c.max_text_chars * 4 + 16
    if request.content_type == "application/x-www-form-urlencoded":
        # Lenient: a text-only follow-up may arrive url-encoded (no images possible).
        if (request.content_length or 0) > text_limit_bytes + 4096:
            raise RequestError(413, "text_too_long", f"Text is limited to {c.max_text_chars} characters.")
        form = await request.post()
        fields = {k: str(form[k]) for k in ("client_task_id", "conversation_id", "text") if k in form}
        reader = None
    elif request.content_type.startswith("multipart/form-data"):
        try:
            reader = await request.multipart()
        except (AssertionError, ValueError, KeyError):
            raise RequestError(400, "invalid_request", "Malformed multipart body.") from None
    else:
        raise RequestError(400, "invalid_request", "Use multipart/form-data.")
    try:
        while reader is not None:
            part = await reader.next()
            if part is None:
                break
            name = part.name or ""
            if name == "images":
                if len(raw_images) >= c.max_images:
                    pending_error = RequestError(413, "too_many_images", f"At most {c.max_images} images per task.")
                    break
                try:
                    check_declared_type(part.headers.get("Content-Type"))
                except RequestError as e:
                    pending_error = e
                    break
                data = await _read_part(part, c.max_image_bytes)
                if data is None:
                    pending_error = RequestError(413, "image_too_large",
                                                 f"Each image must be at most {c.max_image_bytes} bytes.")
                    break
                raw_images.append((data, part.headers.get("Content-Type", "")))
            elif name in ("client_task_id", "conversation_id", "text"):
                data = await _read_part(part, text_limit_bytes)
                if data is None:
                    if name == "text":
                        pending_error = RequestError(413, "text_too_long", f"Text is limited to {c.max_text_chars} characters.")
                        break
                    raise RequestError(400, "invalid_request", f"{name} is too long.")
                try:
                    fields[name] = data.decode("utf-8")
                except UnicodeDecodeError:
                    raise RequestError(400, "invalid_request", f"{name} must be UTF-8.") from None
            else:
                await _read_part(part, 1024 * 1024)  # ignore unknown parts (bounded)
    except RequestError:
        raise
    except Exception:  # noqa: BLE001 - malformed multipart framing
        raise RequestError(400, "invalid_request", "Malformed multipart body.") from None

    if pending_error is not None and not fields.get("client_task_id"):
        raise pending_error  # the limit was hit before the idempotency key arrived
    client_task_id = _uuid(fields.get("client_task_id"), "client_task_id", required=True)
    # Idempotency first: an existing client_task_id returns the existing task whatever the body contains.
    existing = manager.existing(client_task_id)
    if existing is not None:
        return web.json_response({"task": existing}, status=200)
    if pending_error is not None:
        raise pending_error
    conversation_id = _uuid(fields.get("conversation_id"), "conversation_id", required=False)
    text = fields.get("text")
    text = text.strip() if text is not None else None
    text = text or None
    if text is not None and len(text) > c.max_text_chars:
        raise RequestError(413, "text_too_long", f"Text is limited to {c.max_text_chars} characters.")
    if text is None and not raw_images:
        raise RequestError(400, "empty_request", "Send at least one image or some text.")

    sem = request.app[DECODE_SEM]
    normalized = []
    for data, _ in raw_images:
        async with sem:
            normalized.append(await asyncio.to_thread(normalize, data, max_bytes=c.max_image_bytes,
                                                      max_pixels=c.max_image_pixels))
    task, created = await manager.submit(client_task_id, conversation_id, text, normalized)
    return web.json_response({"task": task}, status=201 if created else 200)


async def get_task(request: web.Request) -> web.Response:
    task_id = _uuid(request.match_info["task_id"], "task_id", required=True)
    wait = _int_param(request, "wait", 0, 0, 600)
    task = await request.app[MANAGER].get_task(task_id, wait)
    if task is None:
        raise RequestError(404, "not_found", "Task not found.")
    return web.json_response({"task": task})


async def feed(request: web.Request) -> web.Response:
    since = _int_param(request, "since", 0, 0, 2**62)
    limit = _int_param(request, "limit", 20, 1, 50)
    wait = _int_param(request, "wait", 0, 0, 60)
    return web.json_response(await request.app[MANAGER].feed(since, limit, wait))


async def conversation(request: web.Request) -> web.Response:
    cid = _uuid(request.match_info["conversation_id"], "conversation_id", required=True)
    conv = request.app[MANAGER].conversation(cid)
    if conv is None:
        raise RequestError(404, "not_found", "Conversation not found.")
    return web.json_response({"conversation": conv})


async def asset(request: web.Request) -> web.Response:
    aid = request.match_info["asset_id"].lower()
    if not ASSET_ID.match(aid) or not request.app[STORE].asset_referenced(aid):
        raise RequestError(404, "not_found", "Asset not found.")
    data = request.app[ASSETS].get(aid)
    if data is None:
        raise RequestError(404, "not_found", "Asset not found.")
    return web.Response(body=data, content_type="image/png",
                        headers={"Cache-Control": "private, max-age=31536000, immutable", "ETag": f'"{aid}"'})


async def ack(request: web.Request) -> web.Response:
    task_id = _uuid(request.match_info["task_id"], "task_id", required=True)
    try:
        body = await request.json()
    except (json.JSONDecodeError, ValueError, UnicodeDecodeError):
        raise RequestError(400, "invalid_request", 'Body must be {"device": "watch"} or {"device": "phone"}.') from None
    device = body.get("device") if isinstance(body, dict) else None
    if device not in ("watch", "phone"):
        raise RequestError(400, "invalid_request", 'device must be "watch" or "phone".')
    task = request.app[MANAGER].ack(task_id, device)
    if task is None:
        raise RequestError(404, "not_found", "Task not found.")
    return web.json_response({"task": task})


async def clear_history(request: web.Request) -> web.Response:
    mark = request.app[MANAGER].clear_history()
    return web.json_response({"cleared": True, "history_mark": mark})


async def not_found(request: web.Request) -> web.Response:
    raise RequestError(404, "not_found", "Not found.")


# ---------------------------------------------------------------- app factory

def create_app(config, *, runner=None, clock=None, new_id=None, start_workers: bool = True) -> web.Application:
    app = web.Application(middlewares=[error_middleware, auth_middleware],
                          client_max_size=config.max_images * config.max_image_bytes + 1024 * 1024)
    config.data_dir.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(config.data_dir, 0o700)  # uploaded images and answers: owner only
    except OSError:
        pass
    store = Store(config.db_path)
    assets = AssetStore(config.data_dir / "assets")
    kwargs = {}
    if clock is not None:
        kwargs["clock"] = clock
    if new_id is not None:
        kwargs["new_id"] = new_id
    manager = TaskManager(config, store, assets, runner or make_runner(config), **kwargs)
    app[CONFIG] = config
    app[STORE] = store
    app[ASSETS] = assets
    app[MANAGER] = manager

    async def on_startup(app):
        app[DECODE_SEM] = asyncio.Semaphore(2)
        await manager.start(background=start_workers)

    async def on_cleanup(app):
        await manager.stop()
        store.close()

    app.on_startup.append(on_startup)
    app.on_cleanup.append(on_cleanup)
    r = app.router
    r.add_get("/v1/health", health)
    r.add_get("/v1/status", status)
    r.add_post("/v1/tasks", create_task)
    r.add_get("/v1/tasks/{task_id}", get_task)
    r.add_post("/v1/tasks/{task_id}/ack", ack)
    r.add_get("/v1/feed", feed)
    r.add_get("/v1/conversations/{conversation_id}", conversation)
    r.add_get("/v1/assets/{asset_id}", asset)
    r.add_post("/v1/history/clear", clear_history)
    r.add_route("*", "/{tail:.*}", not_found)
    return app


def new_uuid() -> str:
    return str(uuid.uuid4())
