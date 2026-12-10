#!/usr/bin/env bash
# Live Herdr agent_status=unknown scenario on a pinned Pi, isolated fm-lab session.
set -u
ROOT=$PWD
fail() { printf 'not ok - %s\n' "$1"; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }
note() { printf '# %s\n' "$1"; }
. "$ROOT/tests/lib.sh"
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane
SESSION="fm-lab-piunk-$$"; export HERDR_SESSION="$SESSION"
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-piunk.XXXXXX"); W=$(cd "$W" && pwd); mkdir -p "$W/pi" "$W/cwd"
STUB=
cleanup_all() { local s=$?; [ -n "$STUB" ] && kill "$STUB" 2>/dev/null; rm -rf "$W"; herdr_safe_stop_and_delete "$SESSION"; note "lab $SESSION torn down"; exit $s; }
trap cleanup_all EXIT
fm_herdr_lab_prepare "$SESSION" || fail "prepare"
. "$ROOT/bin/fm-backend.sh"; fm_backend_source herdr || fail source
lab() { fm_herdr_lab_cli "$SESSION" "$@"; }
PIBIN=$(command -v pi); note "pane pi binary: $PIBIN ($($PIBIN --version))"
note "herdr $(herdr --version); pi $(pi --version); session $SESSION"
cat > "$W/stub.mjs" <<'JS'
import http from "node:http";
const message = "The usage limit has been reached";
const s = http.createServer((q, r) => { q.on("data", () => {}); q.on("end", () => { r.writeHead(200, {"content-type":"text/event-stream"}); r.write(`data: ${JSON.stringify({type:"error",message})}\n\n`); r.end(); }); });
s.on("upgrade", (_q, so) => so.destroy()); s.listen(0, "127.0.0.1", () => console.log(s.address().port));
JS
node "$W/stub.mjs" > "$W/port" & STUB=$!
for _ in $(seq 50); do [ -s "$W/port" ] && break; sleep 0.1; done; PORT=$(cat "$W/port")
b64url() { printf '%s' "$1" | base64 | tr '+/' '-_' | tr -d '=\n'; }
JWT="$(b64url '{"alg":"none","typ":"JWT"}').$(b64url '{"https://api.openai.com/auth":{"chatgpt_account_id":"fm-lab"}}').unsigned"
printf '{"providers":{"openai-codex":{"baseUrl":"http://127.0.0.1:%s","apiKey":"%s"}}}\n' "$PORT" "$JWT" > "$W/pi/models.json"
fm_backend_herdr_server_ensure "$SESSION" || fail "server ensure"
WS=$(lab workspace create --label fm-piunk --cwd "$W/cwd" 2>&1) || fail "ws: $WS"
PANE_ID=$(printf '%s' "$WS" | jq -r '.result.root_pane.pane_id // empty'); TARGET="$SESSION:$PANE_ID"
reg() { herdr agent get "$PANE_ID" --session "$SESSION" 2>/dev/null | jq -c '{agent:.result.agent.agent,status:.result.agent.agent_status}'; }
lab pane run "$PANE_ID" zsh >/dev/null 2>&1 || fail "nested shell"; sleep 1
lab pane run "$PANE_ID" "env PI_CODING_AGENT_DIR=$W/pi PI_SKIP_VERSION_CHECK=1 NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 $PIBIN --model openai-codex/gpt-5.5 --no-session --no-context-files" >/dev/null 2>&1 || fail "pi run"
for _ in $(seq 100); do [ "$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE_ID")" = agent ] && break; sleep 0.3; done
sleep 3
lab pane send-text "$PANE_ID" 'hello there' >/dev/null 2>&1; sleep 0.3; lab pane send-keys "$PANE_ID" Enter >/dev/null 2>&1
BANNER=0; for _ in $(seq 60); do fm_backend_herdr_visible_capture "$TARGET" 2>/dev/null | grep -q 'Codex error' && { BANNER=1; break; }; sleep 1; done
note "registration before report: $(reg)"
lab pane report-agent --source fm-lab --agent pi --state unknown "$PANE_ID" >/dev/null 2>&1 || note "report-agent returned non-zero"
sleep 1
note "registration after report-agent --state unknown: $(reg)"
note "visible screen (banner seen=$BANNER):"; fm_backend_herdr_visible_capture "$TARGET" 2>/dev/null | grep '[^[:space:]]' | tail -9 | sed 's/^/#   /'; [ "$BANNER" = 1 ] || fail "banner never rendered" 
ST=$(herdr agent get "$PANE_ID" --session "$SESSION" 2>/dev/null | jq -r '.result.agent.agent_status')
[ "$ST" = unknown ] || fail "registration status is '$ST', not unknown"
PS=$(fm_backend_herdr_pane_agent_state "$SESSION" "$PANE_ID"); AS=$(fm_backend_agent_state herdr "$TARGET")
note "running pi: pane_agent_state=$PS agent_state=$AS"
[ "$PS" = live ] && [ "$AS" = alive ] || fail "running pi with unknown status is not live/alive"
pass "running pinned pi with Herdr agent_status=unknown reads live/alive"
CS=$(FM_COMPOSER_PI_EXECUTABLE=pi fm_backend_composer_state herdr "$TARGET"); note "composer on banner with unknown status: $CS"
[ "$CS" = empty ] || fail "banner + unknown status composer read '$CS', expected empty"
pass "Herdr composer read of the live banner pane with unknown status settles empty"
lab pane send-text "$PANE_ID" '/quit' >/dev/null 2>&1; sleep 0.5; lab pane send-keys "$PANE_ID" Enter >/dev/null 2>&1
for i in $(seq 60); do [ "$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE_ID")" = shell ] && break; [ "$i" = 20 ] && lab pane send-keys "$PANE_ID" Enter >/dev/null 2>&1; sleep 0.5; done
sleep 2
note "registration after /quit: $(reg)"
PS=$(fm_backend_herdr_pane_agent_state "$SESSION" "$PANE_ID"); AS=$(fm_backend_agent_state herdr "$TARGET")
note "exited pi: process_state=$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE_ID") pane_agent_state=$PS agent_state=$AS"
[ "$AS" = dead ] || fail "exited pi reads '$AS', not dead"
[ "$PS" = stale-agent ] || [ "$PS" = no-agent ] || fail "pane state '$PS'"
herdr pane get "$PANE_ID" --session "$SESSION" >/dev/null 2>&1 || fail "pane was closed"
note "pane $PANE_ID still exists: $(herdr pane get "$PANE_ID" --session "$SESSION" 2>/dev/null | jq -c '.result.pane | {pane_id}' 2>/dev/null)"
pass "exited pinned pi with unknown registration reads $PS/dead and keeps its pane"
