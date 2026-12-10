# Wisp wire contract (API v1, answer schema v1)

Single source of truth for the Mac service (`server/`) and the iOS / watchOS apps (`apple/`).
Both sides implement exactly this. Changes must be additive, recorded in the changelog at the
bottom, and must not rename or remove existing fields. Clients ignore unknown fields.

## Conventions

- Base URL: `http://<mac-host>:<port>`, default port `8787`. Plain HTTP on a private LAN.
- Every `/v1/*` route except `/v1/health` requires `Authorization: Bearer <PAIRING_KEY>`.
- IDs are lowercase UUID strings. Timestamps are ISO 8601 UTC, second precision, `Z` suffix
  (`2026-11-19T12:00:00Z`), no fractional seconds. Absent values are JSON `null`, never omitted.
- Non-2xx responses carry `{"error": {"code": "<snake_case>", "message": "<human readable>"}}`.
  Request-level codes: `unauthorized` (401), `not_found` (404), `empty_request` (400),
  `invalid_request` (400), `too_many_images` (413), `image_too_large` (413),
  `image_too_many_pixels` (413), `text_too_long` (413), `unsupported_image_type` (415),
  `queue_full` (429), `history_busy` (409).

## Endpoints

### `GET /v1/health` (no auth)
`{"ok": true, "service": "wisp", "api_version": 1}`

### `GET /v1/status`
```json
{
  "service": "wisp", "api_version": 1, "server_name": "Wisp-Mac",
  "inference_mode": "codex_chatgpt",
  "model": "gpt-5.5",
  "data_leaves_lan": true,
  "runner_ready": true,
  "runner_error": null,
  "limits": {"max_images": 8, "max_image_bytes": 10485760, "max_image_pixels": 40000000,
             "max_text_chars": 4000, "task_timeout_seconds": 300},
  "history_mark": 0
}
```
`inference_mode` is `codex_chatgpt`, `local_model` or `fake`. `data_leaves_lan` is what the app
shows in Settings. `runner_error` is `{"code", "message"}` using the task error codes below.
`history_mark` is the same value as in the feed (see "History mark" below).

### `POST /v1/tasks` (multipart/form-data)
| part | required | meaning |
|---|---|---|
| `client_task_id` | yes | UUID generated once per tap on Send. Idempotency key. |
| `conversation_id` | no | UUID. Client generates it for a new conversation; an unknown id creates the conversation. Omitted: server creates one. |
| `text` | no | UTF-8 note or follow-up question. |
| `images` | 0..N | Repeated file parts. **Part order is image order.** `image/jpeg` or `image/png` only (the app converts HEIC before upload). |

At least one of `text` / `images` is required. Response `{"task": Task}`: `201` for a new task,
`200` when `client_task_id` already exists (the existing task is returned and nothing is run
again, whatever the body contains). One task is exactly one model invocation with all its images.

### `GET /v1/tasks/{task_id}?wait=<0..600>`
`{"task": Task}`. With `wait`, the server holds the response until the task is terminal
(`completed` / `failed`) or `wait` seconds pass, then returns the current state.

### `GET /v1/feed?since=<int>&limit=<1..50>&wait=<0..60>`
`{"tasks": [Task], "cursor": 57, "has_more": false, "history_mark": 0}`

Every task state change (created, running, completed, failed, delivery ack) assigns the task a
new, strictly increasing server-wide `seq`.
- `since` omitted or `0`: the most recent `limit` tasks, ascending by `seq`.
- `since=N`: tasks with `seq > N`, ascending, at most `limit`; `has_more` tells the client to call again.
- `cursor`: the highest `seq` returned, or `since` when the list is empty. Clients persist it.
- `wait`: hold until something newer than `since` exists, the history is cleared, or the wait
  elapses.
- `history_mark`: see "History mark" below.

Clients upsert by `task_id`; receiving the same task twice must never create a second entry.

### `GET /v1/conversations/{conversation_id}`
```json
{"conversation": {"conversation_id": "…", "created_at": "…", "updated_at": "…",
                  "images_available": true, "tasks": [Task]}}
```
`tasks` ascending by `created_at`. `images_available` is false once the retained original
images of this conversation have expired.

### `GET /v1/assets/{asset_id}`
PNG bytes, `Content-Type: image/png`. Asset ids are content hashes, so the body never changes;
clients cache forever by id. Assets live as long as the task that references them.

### `POST /v1/tasks/{task_id}/ack`
Body `{"device": "watch"}` or `{"device": "phone"}`. Idempotent; the first ack records the
timestamp. Response `{"task": Task}`. This is how "Mac finished" and "watch received" stay
distinct: the watch acks after it has stored the answer **and** its assets locally.

### `POST /v1/history/clear`
No body. Deletes every conversation, task, retained image and answer asset on the Mac, rows and
files, in one transaction. Response `200`:
```json
{"cleared": true, "history_mark": 58}
```
- Refused with `409` and code `history_busy` while any task is `queued` or `running`; nothing is
  deleted and no running model call is cancelled. Try again once it is terminal.
- The clear takes a `seq` of its own: `seq` stays strictly increasing across clears, so feed cursors
  stay valid, and every task created afterwards has `seq > history_mark`.
- A clear is not undoable. Every device that uses the same pairing key purges its copy when it
  next sees the new mark.

### History mark
`history_mark` (integer, in `GET /v1/feed` and `GET /v1/status`) is the `seq` at which history
was last cleared, `0` if never. It only increases (unless the Mac's data directory itself is
deleted, which resets `seq` too). A client stores the highest mark it has seen; when the Mac
reports a higher one, the client deletes every local task with `seq <= history_mark` and the
assets only those tasks used, then stores the mark; it ignores any later copy of a task with
`seq <= history_mark`. Its feed cursor stays valid. Clients that do not know the field ignore it.

## Task

```json
{
  "task_id": "…", "client_task_id": "…", "conversation_id": "…",
  "seq": 57,
  "status": "completed",
  "created_at": "…", "started_at": "…", "finished_at": "…",
  "request": {"text": "Solve all.", "image_count": 3},
  "error": null,
  "answer": Answer,
  "delivery": {"phone_received_at": null, "watch_received_at": null}
}
```
`status`: `queued` → `running` → `completed` | `failed`. ("Uploading" exists only in the app.)
`answer` is non-null only when `completed`; `error` is non-null only when `failed`:

```json
{"code": "cli_timeout", "message": "The solver did not finish within 300 s.", "retryable": true}
```
Task error codes: `cli_not_found`, `cli_not_logged_in`, `cli_timeout`, `cli_failed`,
`usage_limit`, `invalid_model_output`, `model_no_image_support`,
`model_multi_image_unsupported`, `attachments_expired`, `internal_error`.
`attachments_expired` means: re-upload the images.

## Answer (schema v1)

One submission produces exactly one Answer. Every question appears exactly once, as one item:
its label and final answer first, then only the explanation that is needed.

```json
{
  "schema_version": 1,
  "language": "en",
  "title": "1: x = 5 · 2: B",
  "notice": null,
  "model": "gpt-5.5",
  "inference_mode": "codex_chatgpt",
  "items": [
    {
      "label": "1",
      "conclusion": [
        {"type": "math", "latex": "x = \\frac{5}{2}", "plain": "x = 5/2", "asset": Asset}
      ],
      "blocks": [
        {"type": "paragraph", "step": 1, "inlines": [
          {"type": "text", "text": "Subtract 3 from both sides: "},
          {"type": "math", "latex": "2x = 5", "plain": "2x = 5", "asset": Asset}
        ]},
        {"type": "math", "latex": "x = \\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}",
         "plain": "x = (-b ± sqrt(b^2 - 4ac)) / (2a)", "asset": Asset},
        {"type": "code", "language": "python", "code": "def f(n):\n    return n * 2\n"},
        {"type": "figure", "asset": Asset, "caption": "Demand and supply cross at Q = 40.",
         "alt": "Line chart, price against quantity, two lines crossing at (40, 12)."}
      ]
    }
  ]
}
```

- `title`: at most 60 characters, plain text, used for list rows and the single notification.
- `notice`: what is wrong with the input (blurry, cropped, which part is missing), or `null`.
- `items`: in the original question order. `label` is the number as printed on the page
  (`"1"`, `"3(b)"`), or `null` for an unnumbered question or a follow-up reply.
- `conclusion`: list of Inline. The final answer, short. May not be empty.
- `blocks`: list of Block in reading order. May be empty for simple questions.

**Inline**
- `{"type": "text", "text": "…"}`
- `{"type": "math", "latex": "…", "plain": "…", "asset": Asset | null}`

**Block**
- `{"type": "paragraph", "step": 2 | null, "inlines": [Inline]}`: `step` is the step number shown before the paragraph.
- `{"type": "math", "latex": "…", "plain": "…", "asset": Asset | null}`: a display formula on its own line.
- `{"type": "code", "language": "python" | null, "code": "…"}`: `code` keeps indentation and newlines verbatim.
- `{"type": "figure", "asset": Asset, "caption": "…", "alt": "…"}`: sits next to the step it belongs to.

`plain` is always present and readable on its own (`x^2`, `sqrt(x)`, `(a+b)/(c+d)`). When
`asset` is `null` (rendering failed) the client shows `plain` in a monospaced font. Clients skip
block or inline types they do not know.

**Asset**
```json
{"id": "9f2c…", "url": "/v1/assets/9f2c…", "width": 96.0, "height": 31.5, "scale": 3,
 "baseline": 9.0, "template": true, "bytes": 2143}
```
- `width` / `height` are in points; the PNG is `width*scale` × `height*scale` pixels.
- Math assets: rendered for a 17 pt body font. `template: true` means a single-color alpha mask
  on a transparent background; the client tints it with its text color (white on the watch) and
  scales it by `clientBodyFontSize / 17`. `baseline` is the distance in points from the bottom
  edge of the image up to the text baseline, so inline math can be aligned with surrounding text.
- Figure assets: `template: false`, full color, opaque background, `baseline: 0`.
- Clients never shrink a math asset below its natural scaled size to make it fit; wide formulas
  scroll horizontally and open in a zoom view.

## Changelog

- v1: initial contract.
- v1 clarifications (server, additive, no field added, renamed or removed):
  - Figure assets may use a `scale` other than 3 (the server renders figures at `scale: 4`,
    200 × 160 pt = 800 × 640 px, so they stay sharp when enlarged on the phone). Clients must use
    the `scale` field, not assume 3. Math assets are always `scale: 3`.
  - `images_available` is `true` for a conversation that never had images (nothing expired).
  - Asset ids are 32 lowercase hex characters (truncated SHA-256 of the PNG bytes).
  - A local-model provider that is unreachable or does not serve the configured model fails the
    task with `cli_failed` and an explanatory `message` (no new error code).
- v1 addition (2026-12-10, additive): `POST /v1/history/clear` (Clear History in the iPhone app),
  request error code `history_busy` (409), and the field `history_mark` in `GET /v1/feed` and
  `GET /v1/status`. A feed long poll also returns early when the history is cleared.
