#!/usr/bin/env bash
# Live drive: real fm-watch.sh, fm-wake-drain.sh, fm-teardown.sh and a real private tmux server.
set -u
ROOT=$1
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX TMUX_PANE
BASE=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")" && pwd -P)
LAB=$BASE/lab; mkdir "$LAB"; "$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || exit 1
export TMUX_TMPDIR; TMUX_TMPDIR=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$LAB") || exit 1
SOCK=$TMUX_TMPDIR/tmux-$(id -u)/default
W=
cleanup(){ [ -z "$W" ] || kill "$W" 2>/dev/null; [ ! -S "$SOCK" ] || tmux -S "$SOCK" kill-server; sleep 1; "$ROOT/bin/fm-lab-home.sh" teardown "$LAB"; rm -rf "$BASE"; echo "lab removed: $([ -e "$BASE" ] && echo no || echo yes)"; }
trap cleanup EXIT
export FM_HOME=$LAB FM_BACKEND=tmux
S=$LAB/state; Q=$S/.wake-queue; bad=0
ck(){ if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; bad=1; fi; }
q(){ echo "--- wake queue ($1)"; [ -s "$Q" ] && cut -f2- "$Q" || echo "(empty)"; }
mate(){ # id
  local h=$BASE/home-$1; mkdir -p "$h"/{state,data,config,projects,bin}; git init -q -b main "$h"
  echo "$1" > "$h/.fm-secondmate-home"; echo '# Firstmate' > "$h/AGENTS.md"; echo charter > "$h/data/charter.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$LAB" > "$h/.fm-secondmate-parent"
  printf 'window=firstmate:fm-%s\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nkind=secondmate\nmode=local-only\nharness=claude\nbackend=tmux\nspawn_gen=lab-%s\nhome=%s\n' "$1" "$1" "$h" "$h" "$1" "$h" > "$S/$1.meta"
  echo "- $1 - Lab mate (home: $h; scope: lab; projects: none; added 2026-01-01)" >> "$LAB/data/secondmates.md"
  # An unknown foreground program is what makes the real classifier say "ambiguous".
  tmux new-window -d -t firstmate: -n "fm-$1" "exec sleep 100000"
}
watch(){ # tag, env...
  local t=$1; shift; rm -f "$S/.secondmate-liveness-tick"
  env "$@" FM_SECONDMATE_LIVENESS_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$ROOT/bin/fm-watch.sh" >"$BASE/$t.out" 2>"$BASE/$t.err" & W=$!; }
waitexit(){ local i; for ((i=0;i<600;i++)); do kill -0 "$W" 2>/dev/null || break; sleep .1; done; kill -0 "$W" 2>/dev/null && return 1; wait "$W" 2>/dev/null; RC=$?; W=; }
drain(){ "$ROOT/bin/fm-wake-drain.sh" >"$BASE/d.out" 2>"$BASE/d.err"; sed "s#$BASE#<lab>#g" "$BASE/d.out" | head -8
  local seq gen; seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\).*/\1/p' "$BASE/d.err"); gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-]*\).*/\1/p' "$BASE/d.err")
  "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" >"$BASE/a.out" 2>&1; echo "ack-through $seq -> exit $?"; }
ep(){ cat "$S/.secondmate-uncertain-episode-$1" 2>/dev/null; }
cnt(){ ep "$1" | cut -f2; }; tok(){ ep "$1" | cut -f3; }

tmux new-session -d -s firstmate -n main -x 200 -y 50 "exec sleep 100000"
echo "tmux socket: private=$([ -S "$SOCK" ] && echo yes)"; echo codex > "$LAB/config/crew-harness"

echo; echo "=== A. three uncertain probes give one alert"
mate ops; PANE=$(tmux list-panes -t firstmate:fm-ops -F '#{pane_pid}')
watch a; ck "watcher wakes on the uncertain mate" waitexit; cat "$BASE/a.out"
q "after alert"; ck "exactly one uncertainty row" '[ "$(grep -c secondmate-liveness-uncertain-ops- "$Q")" = 1 ]'
ck "receipt names the current episode" '[ "$(cat "$S/.secondmate-uncertain-alert-ops")" = "$(tok ops)" ]'
ck "endpoint process untouched" '[ "$(tmux list-panes -t firstmate:fm-ops -F "#{pane_pid}")" = "$PANE" ]'
drain; q "after ack"

echo; echo "=== B. SIGKILL between wake append and receipt, ack, restart"
rm -f "$S"/.secondmate-uncertain-*; mkdir "$BASE/shim"
cat > "$BASE/shim/mktemp" <<SH
#!/usr/bin/env bash
case "\$1" in */.secondmate-uncertain-alert.XXXXXX) kill -KILL "\$(cat "$BASE/wpid")"; exit 1;; esac
exec $(command -v mktemp) "\$@"
SH
chmod +x "$BASE/shim/mktemp"
watch b PATH="$BASE/shim:$PATH"; echo "$W" > "$BASE/wpid"; waitexit; echo "watcher exit: $RC"
ck "watcher was SIGKILLed" '[ "$RC" = 137 ]'
ck "receipt is absent after the crash" '[ ! -e "$S/.secondmate-uncertain-alert-ops" ]'
E=$(tok ops); echo "episode: $E"; q "after crash"; ck "wake row is durable" 'grep -q "uncertain-ops-$E" "$Q"'
drain; q "after ack"; ck "ack recorded the receipt" '[ "$(cat "$S/.secondmate-uncertain-alert-ops")" = "$E" ]'
C=$(cnt ops); watch b2 FM_WATCH_HANDLING_SUCCESSOR=1
for ((i=0;i<300;i++)); do [ "$(cnt ops)" -lt $((C+4)) ] && kill -0 "$W" 2>/dev/null || break; sleep .1; done
echo "probe count $C -> $(cnt ops)"
ck "same episode, at least four more probes" '[ "$(tok ops)" = "$E" ] && [ "$(cnt ops)" -ge $((C+4)) ]'
ck "restarted watcher still running (no wake)" 'kill -0 $W'; q "after restart"; ck "no repeated row" '! grep -q uncertain-ops "$Q" 2>/dev/null'

echo; echo "=== C. recovery then new uncertainty alerts again"
tmux respawn-window -k -t firstmate:fm-ops "exec bash -c 'exec -a claude sleep 100000'"
for ((i=0;i<200;i++)); do [ -e "$S/.secondmate-uncertain-episode-ops" ] || break; sleep .1; done
ck "a live agent clears episode and receipt" '[ ! -e "$S/.secondmate-uncertain-episode-ops" ] && [ ! -e "$S/.secondmate-uncertain-alert-ops" ]'
tmux respawn-window -k -t firstmate:fm-ops "exec sleep 100000"
ck "watcher wakes for the new episode" waitexit; cat "$BASE/b2.out"; q "new episode"
ck "one row with a new token" '[ -n "$(tok ops)" ] && [ "$(tok ops)" != "$E" ] && [ "$(grep -c "uncertain-ops-$(tok ops)" "$Q")" = 1 ]'

echo; echo "=== D. retire ops with its alert pending; ops-ui shares its prefix"
mate ops-ui; watch d FM_WATCH_HANDLING_SUCCESSOR=1; waitexit; q "before retirement"
ck "both mates have a pending row" '[ -n "$(tok ops)" ] && [ -n "$(tok ops-ui)" ] && grep -q "uncertain-ops-$(tok ops)	" "$Q" && grep -q "uncertain-ops-ui-$(tok ops-ui)" "$Q"'
U=$(tok ops-ui); "$ROOT/bin/fm-teardown.sh" ops --force >"$BASE/t.out" 2>&1; RC=$?; sed "s#$BASE#<lab>#g" "$BASE/t.out" | tail -5; echo "teardown exit: $RC"
ck "teardown succeeds" '[ "$RC" = 0 ]'; q "after retirement"
ck "no row for retired ops" '! grep -Eq "uncertain-ops-[A-Za-z0-9]+	" "$Q"'
ck "ops-ui row, episode and receipt survive" 'grep -q "uncertain-ops-ui-$U" "$Q" && [ "$(tok ops-ui)" = "$U" ] && [ -e "$S/.secondmate-uncertain-alert-ops-ui" ]'
ck "ops markers, metadata and window are gone" '[ ! -e "$S/.secondmate-uncertain-episode-ops" ] && [ ! -e "$S/.secondmate-uncertain-alert-ops" ] && [ ! -e "$S/ops.meta" ] && ! tmux list-windows -t firstmate -F "#W" | grep -qx fm-ops'
echo; echo "=== E. drain after retirement presents only the live mate"
drain; ck "drain did not present retired ops" '! grep -Eq "secondmate ops liveness" "$BASE/d.out" && grep -q "secondmate ops-ui liveness" "$BASE/d.out"'
echo; echo "RESULT: $([ $bad = 0 ] && echo all checks passed || echo CHECKS FAILED)"; exit $bad
