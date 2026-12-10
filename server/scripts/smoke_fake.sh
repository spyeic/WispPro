#!/bin/bash
# End-to-end smoke test against a real server process in fake mode, driven with curl.
# Starts the service on a spare localhost port with a throwaway data dir, then:
# submit 3 images -> duplicate submit -> long-poll task -> feed (cursor, long-poll) -> asset download
# -> follow-up in the same conversation -> ack -> conversation -> stop.
# Usage: scripts/smoke_fake.sh            (from server/)
set -euo pipefail
cd "$(dirname "$0")/.."
PY=.venv/bin/python
PORT=${PORT:-18799}
KEY="smoke-test-pairing-key-0123456789"
WORK=$(mktemp -d -t wisp-smoke)
BASE="http://127.0.0.1:$PORT"
AUTH="Authorization: Bearer $KEY"
cleanup() { [[ -n "${PID:-}" ]] && kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
json() { "$PY" -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {'d': d}))" "$1"; }
step() { echo "== $*"; }

"$PY" - "$WORK" <<'EOF'
import sys
from pathlib import Path
sys.path.insert(0, ".")
from wisp_server.sample_images import three_pages
for i, data in enumerate(three_pages(), 1):
    Path(sys.argv[1], f"page{i}.png").write_bytes(data)
EOF

PAIRING_KEY=$KEY INFERENCE_MODE=fake FAKE_DELAY_SECONDS=2 DATA_DIR="$WORK/data" HOST=127.0.0.1 PORT=$PORT \
  "$PY" -m wisp_server serve > "$WORK/server.log" 2>&1 &
PID=$!
for _ in $(seq 1 50); do curl -sf "$BASE/v1/health" >/dev/null && break; sleep 0.2; done

step "health (no auth) and status"
curl -sf "$BASE/v1/health"; echo
test "$(curl -s -o /dev/null -w '%{http_code}' "$BASE/v1/status")" = 401
curl -sf -H "$AUTH" "$BASE/v1/status" | json 'd["inference_mode"], d["runner_ready"]'

step "submit three images in one task"
CTID=$("$PY" -c 'import uuid; print(uuid.uuid4())')
CONV=$("$PY" -c 'import uuid; print(uuid.uuid4())')
RESP=$(curl -s -w '\n%{http_code}' -H "$AUTH" -F client_task_id=$CTID -F conversation_id=$CONV -F text='Solve all.' \
  -F "images=@$WORK/page1.png;type=image/png" -F "images=@$WORK/page2.png;type=image/png" \
  -F "images=@$WORK/page3.png;type=image/png" "$BASE/v1/tasks")
CODE=$(tail -1 <<<"$RESP"); BODY=$(sed '$d' <<<"$RESP")
echo "HTTP $CODE"; test "$CODE" = 201
TASK=$(json 'd["task"]["task_id"]' <<<"$BODY")
json 'd["task"]["status"], d["task"]["request"]' <<<"$BODY"

step "duplicate submit (same client_task_id) returns the same task with 200"
CODE=$(curl -s -o "$WORK/dup.json" -w '%{http_code}' -H "$AUTH" -F client_task_id=$CTID -F text='again' "$BASE/v1/tasks")
test "$CODE" = 200; test "$(json 'd["task"]["task_id"]' < "$WORK/dup.json")" = "$TASK"; echo "HTTP 200, same task"

step "feed since=0 (cursor)"
CURSOR=$(curl -sf -H "$AUTH" "$BASE/v1/feed?since=0&limit=20" | json 'd["cursor"]'); echo "cursor=$CURSOR"

step "long-poll the task until it is terminal"
START=$(date +%s)
curl -sf -H "$AUTH" "$BASE/v1/tasks/$TASK?wait=60" > "$WORK/task.json"
echo "waited $(( $(date +%s) - START ))s"; json 'd["task"]["status"], d["task"]["answer"]["title"]' < "$WORK/task.json"
test "$(json 'd["task"]["status"]' < "$WORK/task.json")" = completed

step "feed long-poll from the old cursor returns the newer state"
curl -sf -H "$AUTH" "$BASE/v1/feed?since=$CURSOR&wait=30" | json '[(t["seq"], t["status"]) for t in d["tasks"]], d["cursor"], d["has_more"]'

step "download every asset"
for ID in $("$PY" -c 'import json,re,sys; print(" ".join(sorted(set(re.findall(r"\"id\": \"([0-9a-f]{32})\"", open(sys.argv[1]).read())))))' "$WORK/task.json"); do
  curl -sf -H "$AUTH" -o "$WORK/$ID.png" -D "$WORK/h.txt" "$BASE/v1/assets/$ID"
  grep -qi 'content-type: image/png' "$WORK/h.txt"
  file "$WORK/$ID.png" | grep -q 'PNG image data'
  N=$(( ${N:-0} + 1 ))
done
echo "$N assets downloaded as PNG"

step "follow-up in the same conversation without images"
CTID2=$("$PY" -c 'import uuid; print(uuid.uuid4())')
TASK2=$(curl -sf -H "$AUTH" -F client_task_id=$CTID2 -F conversation_id=$CONV -F text='Explain step 2.' "$BASE/v1/tasks" | json 'd["task"]["task_id"]')
curl -sf -H "$AUTH" "$BASE/v1/tasks/$TASK2?wait=60" | json 'd["task"]["status"], d["task"]["answer"]["title"], len(d["task"]["answer"]["items"])'

step "ack from the watch (twice: idempotent)"
A1=$(curl -sf -H "$AUTH" -H 'Content-Type: application/json' -d '{"device":"watch"}' "$BASE/v1/tasks/$TASK/ack")
A2=$(curl -sf -H "$AUTH" -H 'Content-Type: application/json' -d '{"device":"watch"}' "$BASE/v1/tasks/$TASK/ack")
json 'd["task"]["delivery"], d["task"]["seq"]' <<<"$A1"
test "$(json 'd["task"]["seq"]' <<<"$A1")" = "$(json 'd["task"]["seq"]' <<<"$A2")"

step "conversation"
curl -sf -H "$AUTH" "$BASE/v1/conversations/$CONV" | json '[t["request"]["text"] for t in d["conversation"]["tasks"]], d["conversation"]["images_available"]'

step "clear history: everything gone, seq kept, mark in feed and status"
LAST=$(curl -sf -H "$AUTH" "$BASE/v1/feed?since=0&limit=50" | json 'd["cursor"]')
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/v1/history/clear")" = 401
MARK=$(curl -sf -X POST -H "$AUTH" "$BASE/v1/history/clear" | json 'd["history_mark"]')
echo "cursor before=$LAST mark=$MARK"; test "$MARK" -gt "$LAST"
test "$(curl -sf -H "$AUTH" "$BASE/v1/feed?since=0" | json 'len(d["tasks"]), d["history_mark"]')" = "(0, $MARK)"
test "$(curl -sf -H "$AUTH" "$BASE/v1/feed?since=$LAST" | json 'len(d["tasks"]), d["cursor"]')" = "(0, $LAST)"
test "$(curl -sf -H "$AUTH" "$BASE/v1/status" | json 'd["history_mark"]')" = "$MARK"
test "$(curl -s -o /dev/null -w '%{http_code}' -H "$AUTH" "$BASE/v1/tasks/$TASK")" = 404
test -z "$(find "$WORK/data/images" "$WORK/data/assets" -type f)"
CTID3=$("$PY" -c 'import uuid; print(uuid.uuid4())')
curl -sf -H "$AUTH" -F client_task_id=$CTID3 -F text='After the clear.' "$BASE/v1/tasks" > "$WORK/after.json"
test "$(json 'd["task"]["seq"]' < "$WORK/after.json")" -gt "$MARK"
test "$(curl -sf -H "$AUTH" "$BASE/v1/feed?since=$MARK" | json 'len(d["tasks"])')" = 1
echo "cleared; a new task after the clear gets seq > $MARK"

step "server log (must not contain question text or key)"
cat "$WORK/server.log"
! grep -q -e 'Solve all' -e 'Explain step' -e "$KEY" -e page1.png -e 'After the clear' "$WORK/server.log"
echo "SMOKE TEST PASSED"
