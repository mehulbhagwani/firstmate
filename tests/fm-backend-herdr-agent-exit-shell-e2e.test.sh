#!/usr/bin/env bash
# Real-Herdr regression: `herdr agent get` (not `pane get` `.agent_status`)
# distinguishes a Pi that exited to a leftover shell from a live idle Pi, so
# the recovery classifier maps the leftover shell to no-agent/dead
# (relaunch-allowed) and keeps the live idle pane alive.
#
# The same real panes are then read through bin/fm-crew-state.sh, the reader a
# supervisor trusts for a worker's current state: an exited Pi must not read as
# working from an untouched launch seed, a healthy slow launch and an active turn
# must, and a declaration that outlives the agent keeps its own state.
#
# Do not launch Pi with `exec`: the pane shell must survive when the agent
# exits. That is the #4115 shape.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"

herdr_forget_inherited_pane
fm_live_gate default-on FM_HERDR_AGENT_EXIT_SHELL_E2E herdr jq pi python3

HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
[ -x "$HERDR_LAB_HELPER" ] || { echo "skip: live: Herdr lab helper not executable at $HERDR_LAB_HELPER"; exit 0; }

HERDR_ORIGINAL_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot fm-herdr-agent-exit-shell-e2e)
FAKEBIN="$TMP_ROOT/fakebin"
PROJECT="$TMP_ROOT/project"
PI_DIR="$TMP_ROOT/pi-agent"
mkdir -p "$FAKEBIN" "$PROJECT" "$PI_DIR"
printf '# Isolated herdr agent-exit lab\n' > "$PROJECT/AGENTS.md"

HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-herdr-agent-exit-shell)
export HERDR_LAB_HELPER HERDR_LAB_SESSION HERDR_ORIGINAL_PATH

HANG_PID=
cleanup() {
  local status=$?
  [ -z "$HANG_PID" ] || kill "$HANG_PID" 2>/dev/null || true
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || status=1
  fm_test_cleanup
  exit "$status"
}
trap cleanup EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"

cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
last=$((${#args[@]} - 1))
flag=$((last - 1))
if [ "${#args[@]}" -ge 2 ] \
  && [ "${args[$flag]}" = --session ] \
  && [ "${args[$last]}" = "$HERDR_LAB_SESSION" ]; then
  unset "args[$last]" "args[$flag]"
fi
set -- "${args[@]}"
for arg in "$@"; do
  case "$arg" in --session|--session=*) exit 9 ;; esac
done
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
SH
chmod +x "$FAKEBIN/herdr"

lab() { env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }

# Same wrapper, with one injected transport fault: AMBIG_MODE=agent-get makes the
# registration read answer garbage, AMBIG_MODE=process-info makes the pane's
# process view fail. The panes themselves stay real.
FAKEBIN_FAULT="$TMP_ROOT/fakebin-fault"
mkdir -p "$FAKEBIN_FAULT"
cat > "$FAKEBIN_FAULT/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
last=$((${#args[@]} - 1))
flag=$((last - 1))
if [ "${#args[@]}" -ge 2 ] \
  && [ "${args[$flag]}" = --session ] \
  && [ "${args[$last]}" = "$HERDR_LAB_SESSION" ]; then
  unset "args[$last]" "args[$flag]"
fi
set -- "${args[@]}"
for arg in "$@"; do
  case "$arg" in --session|--session=*) exit 9 ;; esac
done
case "${AMBIG_MODE:-}:${1:-} ${2:-}" in
  agent-get:"agent get") printf 'not json\n'; exit 0 ;;
  process-info:"pane process-info") exit 1 ;;
esac
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
SH
chmod +x "$FAKEBIN_FAULT/herdr"

# The supervisor's reader over a real pane: one task record per pane, scout kind
# so no pipeline run is consulted, the untouched launch seed armed exactly as
# fm-spawn arms it.
HOME_DIR="$TMP_ROOT/home"
STATE_DIR="$HOME_DIR/state"
mkdir -p "$STATE_DIR" "$HOME_DIR/data" "$HOME_DIR/config"

task_meta() {  # <id> <pane_id>
  printf 'window=%s:%s\nbackend=herdr\nharness=pi\nkind=scout\nworktree=%s\n' \
    "$HERDR_LAB_SESSION" "$2" "$PROJECT" > "$STATE_DIR/$1.meta"
  "$ROOT/bin/fm-busy-event.sh" arm "$STATE_DIR" "$1" >/dev/null || fail "could not arm the launch seed for $1"
}

task_status() {  # <id> <status line>...
  local id=$1
  shift
  : > "$STATE_DIR/$id.status"
  local line
  for line in "$@"; do printf '%s\n' "$line" >> "$STATE_DIR/$id.status"; done
}

crew_state() {  # <id> [fakebin]
  PATH="${2:-$FAKEBIN}:$HERDR_ORIGINAL_PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    "$ROOT/bin/fm-crew-state.sh" "$1" 2>&1 | head -1
}

assert_crew() {  # <id> <label> <want-substring> [fakebin]
  local out
  out=$(crew_state "$1" "${4:-}")
  case "$out" in
    *"$3"*) ;;
    *) fail "$2: crew-state read '$out', want it to contain '$3'" ;;
  esac
}

assert_crew_not() {  # <id> <label> <unwanted-substring> [fakebin]
  local out
  out=$(crew_state "$1" "${4:-}")
  case "$out" in
    *"$3"*) fail "$2: crew-state read '$out', want it NOT to contain '$3'" ;;
  esac
}

classify_pane() {  # <pane_id>
  PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" bash -c '
    set -u
    . "$1/bin/backends/herdr.sh"
    fm_backend_herdr_pane_agent_state "$2" "$3"
  ' _ "$ROOT" "$HERDR_LAB_SESSION" "$1"
}

classify_recovery() {  # <pane_id>
  PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" bash -c '
    set -u
    . "$1/bin/backends/herdr.sh"
    fm_backend_herdr_agent_state "$2:$3"
  ' _ "$ROOT" "$HERDR_LAB_SESSION" "$1"
}

agent_get_code() {  # <pane_id>
  local out
  out=$(lab agent get "$1" 2>&1) || true
  printf '%s' "$out" | jq -r '.error.code // empty'
}

agent_get_status() {  # <pane_id>
  local out
  out=$(lab agent get "$1" 2>&1) || true
  printf '%s' "$out" | jq -r '.result.agent.agent_status // empty'
}

agent_get_kind() {  # <pane_id>
  local out
  out=$(lab agent get "$1" 2>&1) || true
  printf '%s' "$out" | jq -r '.result.agent.agent // empty'
}

pane_present() {  # <pane_id>
  lab pane get "$1" >/dev/null 2>&1
}

pane_agent_status_field() {  # <pane_id>
  lab pane get "$1" 2>/dev/null | jq -r '.result.pane.agent_status // empty'
}

wait_until() {  # <pane_id> <idle|gone> [attempts]
  local pane=$1 want=$2 attempts=${3:-90} code status
  for _ in $(seq 1 "$attempts"); do
    code=$(agent_get_code "$pane")
    status=$(agent_get_status "$pane")
    case "$want" in
      idle)
        case "$status" in idle|done|blocked) return 0 ;; esac
        ;;
      gone)
        [ "$code" = agent_not_found ] && return 0
        ;;
    esac
    sleep 0.5
  done
  return 1
}

assert_live_idle() {  # <pane_id> <label>
  local pane=$1 label=$2 kind status pane_state recov pane_field
  pane_present "$pane" || fail "$label: pane disappeared while the agent should still be live"
  kind=$(agent_get_kind "$pane")
  status=$(agent_get_status "$pane")
  [ "$kind" = pi ] || fail "$label: agent get kind was '$kind', want pi"
  [ "$status" = idle ] || fail "$label: agent get status was '$status', want idle (authority is agent get, not pane get)"
  pane_state=$(classify_pane "$pane")
  recov=$(classify_recovery "$pane")
  [ "$pane_state" = live ] || fail "$label: pane classifier was '$pane_state', want live"
  [ "$recov" = alive ] || fail "$label: recovery classifier was '$recov', want alive (must not reclaim a live idle agent)"
  pane_field=$(pane_agent_status_field "$pane")
  : "$pane_field"
}

assert_exited_to_shell() {  # <pane_id> <label>
  local pane=$1 label=$2 code pane_state recov pane_field
  pane_present "$pane" || fail "$label: pane was reaped; launch used exec or the shell did not survive"
  code=$(agent_get_code "$pane")
  [ "$code" = agent_not_found ] || fail "$label: agent get code was '$code', want agent_not_found"
  pane_state=$(classify_pane "$pane")
  recov=$(classify_recovery "$pane")
  [ "$pane_state" = no-agent ] || fail "$label: pane classifier was '$pane_state', want no-agent"
  [ "$recov" = dead ] || fail "$label: recovery classifier was '$recov', want dead (relaunch-allowed), not alive"
  # pane get .agent_status may still read idle after the occupant is gone.
  # Liveness comes from agent get; a lagged idle field must not keep the pane alive.
  pane_field=$(pane_agent_status_field "$pane")
  case "$pane_field" in
    idle|done|blocked|working)
      [ "$recov" = dead ] || fail "$label: pane get agent_status=$pane_field lagged but recovery was '$recov'"
      ;;
  esac
}

TRUST="$TMP_ROOT/trust.ts"
cat > "$TRUST" <<'EOF'
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
export default function (pi: ExtensionAPI) {
  pi.on("project_trust", () => ({ trusted: "yes", remember: false }));
}
EOF

# A loopback provider that accepts a connection and never answers: Pi starts a
# real turn and stays in it, with no request leaving this host and no tokens spent.
HANG_PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()') \
  || fail 'could not pick a loopback port'
python3 -c '
import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(8); held=[]
while True:
    c,_=s.accept(); held.append(c)
' "$HANG_PORT" &
HANG_PID=$!
HANG_EXT="$TMP_ROOT/hang.ts"
cat > "$HANG_EXT" <<EOF
export default function (pi: any) {
  pi.on("project_trust", () => ({ trusted: "yes", remember: false }));
  pi.registerProvider("fm-lab-hang", {
    baseUrl: "http://127.0.0.1:$HANG_PORT/v1", apiKey: "lab-dummy-key", api: "openai-completions",
    models: [{ id: "tiny", name: "Lab hang", reasoning: false, input: ["text"],
      contextWindow: 128000, maxTokens: 1024, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }],
  });
}
EOF

# Child of the pane shell, never exec, so /quit and SIGKILL return to zsh.
PI_CMD=$(printf 'env PI_CODING_AGENT_DIR=%q pi -e %q --no-context-files --no-session' "$PI_DIR" "$TRUST")
PI_ACTIVE_CMD=$(printf 'env PI_OFFLINE=1 PI_CODING_AGENT_DIR=%q pi -e %q --model fm-lab-hang/tiny --no-context-files --no-session' "$PI_DIR" "$HANG_EXT")

CREATE=$(lab workspace create --cwd "$PROJECT" --label 'agent-exit-shell' --no-focus) \
  || fail 'could not create the lab workspace'
P_LIVE=$(printf '%s' "$CREATE" | jq -er '.result.root_pane.pane_id') \
  || fail 'could not read the live pane id'
WS=$(printf '%s' "$CREATE" | jq -er '.result.workspace.workspace_id') \
  || fail 'could not read the workspace id'

new_pane() {  # <label>
  lab tab create --workspace "$WS" --cwd "$PROJECT" --label "$1" --no-focus \
    | jq -er '.result.root_pane.pane_id // .result.pane.pane_id'
}
P_QUIT=$(new_pane quit-to-shell) || fail 'could not create the /quit tab'
P_KILL=$(new_pane kill-to-shell) || fail 'could not create the SIGKILL tab'
P_SLOW=$(new_pane slow-start) || fail 'could not create the slow-start tab'
P_ACTIVE=$(new_pane active-turn) || fail 'could not create the active-turn tab'

task_meta t-live "$P_LIVE"
task_meta t-quit "$P_QUIT"
task_meta t-kill "$P_KILL"
task_meta t-slow "$P_SLOW"
task_meta t-active "$P_ACTIVE"
for id in t-live t-quit t-kill t-slow t-active; do
  task_status "$id" 'working [at=1]: writing the report'
done

# Slow start: the pane runs a real foreground process for several seconds before
# Pi exists, so Herdr answers agent_not_found while the worker is healthy. Every
# crew-state read in that window must keep the ordinary reading, and at least one
# read must really have fallen inside it so the check cannot pass vacuously.
lab pane run "$P_SLOW" "sleep 8 && $PI_CMD" >/dev/null || fail 'could not launch the slow-start Pi'
unregistered_reads=0
for _ in $(seq 1 12); do
  code=$(agent_get_code "$P_SLOW")
  [ "$code" = agent_not_found ] || break
  out=$(crew_state t-slow)
  case "$out" in
    *"agent gone"*) fail "slow start: a healthy launch read as agent gone while unregistered: $out" ;;
    "state: working"*) unregistered_reads=$((unregistered_reads + 1)) ;;
    *) fail "slow start: unexpected reading while unregistered: $out" ;;
  esac
done
[ "$unregistered_reads" -ge 1 ] || fail 'slow start: no crew-state read fell inside the unregistered launch window'

lab pane run "$P_LIVE" "$PI_CMD" >/dev/null || fail 'could not launch live-idle Pi'
lab pane run "$P_QUIT" "$PI_CMD" >/dev/null || fail 'could not launch /quit Pi'
lab pane run "$P_KILL" "$PI_CMD" >/dev/null || fail 'could not launch SIGKILL Pi'
lab pane run "$P_ACTIVE" "$PI_ACTIVE_CMD 'say hello'" >/dev/null || fail 'could not launch the active-turn Pi'

wait_until "$P_SLOW" idle || fail 'slow-start Pi never became idle on agent get'
wait_until "$P_LIVE" idle || fail 'live-idle Pi never became idle on agent get'
wait_until "$P_QUIT" idle || fail '/quit Pi never became idle on agent get'
wait_until "$P_KILL" idle || fail 'SIGKILL Pi never became idle on agent get'
for _ in $(seq 1 90); do
  [ "$(agent_get_status "$P_ACTIVE")" = working ] && break
  sleep 0.5
done
[ "$(agent_get_status "$P_ACTIVE")" = working ] || fail 'the active-turn Pi never reported working'

assert_live_idle "$P_LIVE" 'before-exit live-idle'

# Controls: a live idle Pi, a Pi that finished a slow start, and a genuinely
# active turn all keep the ordinary reading from the untouched launch seed.
assert_crew t-live 'live idle Pi with a seed and a working event' 'state: working'
assert_crew t-slow 'Pi after its slow start' 'state: working'
assert_crew t-active 'genuinely active Pi turn' 'state: working'
assert_crew_not t-live 'live idle Pi' 'agent gone'

lab pane run "$P_QUIT" '/quit' >/dev/null || fail 'could not send /quit'
lab pane run "$P_SLOW" '/quit' >/dev/null || fail 'could not send /quit to the slow-start Pi'

KILL_PID=$(lab pane process-info --pane "$P_KILL" | jq -r '
  .result.process_info.foreground_processes[]?
  | select((.name // "") == "pi" or ((.argv0 // "") == "pi"))
  | .pid
' | head -1)
[ -n "$KILL_PID" ] && [ "$KILL_PID" != null ] \
  || fail 'SIGKILL pane had no pi pid in process-info'
kill -KILL "$KILL_PID" || fail "kill -KILL $KILL_PID failed"

wait_until "$P_QUIT" gone || fail '/quit pane never dropped off agent get'
wait_until "$P_KILL" gone || fail 'SIGKILL pane never dropped off agent get'
wait_until "$P_SLOW" gone || fail 'slow-start pane never dropped off agent get after /quit'

assert_exited_to_shell "$P_QUIT" '/quit leftover shell'
assert_exited_to_shell "$P_KILL" 'SIGKILL leftover shell'
assert_live_idle "$P_LIVE" 'sibling live-idle after exits'

# The reported shape: Pi exited, the pane is a readable shell, the launch seed is
# untouched, and the last event is a stale `working:`.
for id in t-quit t-kill t-slow; do
  assert_crew "$id" "exited Pi ($id) with a fresh seed and a working event" 'agent gone, pane shell remains'
  assert_crew_not "$id" "exited Pi ($id)" 'state: working'
done
assert_crew t-live 'sibling live-idle after the others exited' 'state: working'

# Ambiguous transport: with the pane really agent-free but one read failing, the
# death evidence is incomplete, so the ordinary reading stands.
AMBIG_MODE=agent-get assert_crew_not t-quit 'unparseable registration read' 'agent gone' "$FAKEBIN_FAULT"
AMBIG_MODE=process-info assert_crew_not t-quit 'failed process view' 'agent gone' "$FAKEBIN_FAULT"
AMBIG_MODE=process-info assert_crew t-quit 'failed process view keeps the fallback' 'state: working' "$FAKEBIN_FAULT"

# Declarations that outlive the agent keep their own state, with the agent-gone
# fact kept visible; a decision a later resolved line closed no longer does.
task_status t-quit 'working [at=1]: writing the report' 'done [at=2]: report saved'
assert_crew t-quit 'terminal done after exit' 'state: done'
task_status t-quit 'working [at=1]: writing the report' 'failed [at=2]: provider refused'
assert_crew t-quit 'terminal failed after exit' 'state: failed'
task_status t-quit 'working [at=1]: x' 'needs-decision [at=2] [key=q1]: choose A or B'
assert_crew t-quit 'open decision after exit' 'state: parked'
assert_crew t-quit 'open decision after exit keeps the agent-gone fact' 'agent gone, pane shell remains'
task_status t-quit 'working [at=1]: x' 'blocked [at=2]: waiting for a credential'
assert_crew t-quit 'blocker after exit' 'state: blocked'
task_status t-quit 'working [at=1]: x' 'paused [at=2]: waiting for upstream CI until 2099-01-01T00:00Z'
assert_crew t-quit 'declared wait after exit' 'state: paused'

# Unresolved pending steering: an unacknowledged record in the task's inbox is not
# an answer. The open decision stays open, and the read never consumes the record.
task_status t-quit 'working [at=1]: x' 'needs-decision [at=2] [key=q1]: choose A or B'
mkdir -p "$STATE_DIR/t-quit.inbox"
printf 'steer: go with A\n' > "$STATE_DIR/t-quit.inbox/001.msg"
PENDING_SUM=$(cksum < "$STATE_DIR/t-quit.inbox/001.msg")
assert_crew t-quit 'open decision with an unacknowledged steering record' 'state: parked'
[ -f "$STATE_DIR/t-quit.inbox/001.msg" ] && [ "$(cksum < "$STATE_DIR/t-quit.inbox/001.msg")" = "$PENDING_SUM" ] \
  || fail 'reading crew state consumed or changed the pending steering record'
task_status t-quit 'working [at=1]: x' 'needs-decision [at=2] [key=q1]: choose A or B' 'resolved [at=3] [key=q1]: A'
assert_crew t-quit 'closed decision after exit' 'agent gone, pane shell remains'
assert_crew_not t-quit 'closed decision after exit' 'state: parked'

pass 'agent get distinguishes leftover-shell (dead/no-agent) from live idle Pi'
pass 'pane get agent_status lag cannot keep an exited occupant classified alive'
pass 'crew-state keeps a slow launch, a live idle Pi, and an active turn working'
pass 'crew-state reads an exited Pi as agent gone over a fresh seed and a stale working event'
pass 'crew-state keeps terminal outcomes, open decisions, blockers, and declared waits after exit'
pass 'crew-state treats a failed registration or process read as ambiguous, never as death'
