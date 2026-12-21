#!/usr/bin/env bash
# Usage: drive.sh <group> <workdir> <candidate-root> <base-root>
# Drives the real firstmate CLI on local Git repos. No tmux/Herdr/Rex server: $W/bin/tmux only reports that the worker pane exists.
g=$1; W=$2; R=$3; OLD=$4
unset ${!HERDR_@} TMUX NO_MISTAKES_GATE
export PATH=$W/bin:$PATH TMUX_TMPDIR=$W/tmux GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
BAD=0
setup() { # name
  C=$W/$g-$1; export FM_HOME=$C/home; P=$C/project; T=$C/worker; M=$FM_HOME/state/t1.meta
  mkdir -p "$C"; "$R/bin/fm-lab-home.sh" create "$FM_HOME" >/dev/null
  git init -q -b main "$P"; git -C "$P" commit -q --allow-empty -m base
  git -C "$P" worktree add -q -b fm/t1 "$T"; mk A; A=$H
  printf 'window=firstmate:fm-t1\nharness=claude\nkind=ship\nmode=local-only\nbranch=fm/t1\nproject=%s\nworktree=%s\nspawn_gen=g1\n' "$P" "$T" > "$M"
  printf '## In flight\n- [ ] t1 - Task one (repo: project) (kind: ship) (since 2026-07-11)\n\n## Queued\n\n## Done\n' > "$FM_HOME/data/backlog.md"
  printf 'done [at=1790000000]: ready in branch fm/t1\n' > "$FM_HOME/state/t1.status"
  local gen; gen=$("$R/bin/fm-busy-event.sh" arm "$FM_HOME/state" t1)
  "$R/bin/fm-busy-event.sh" apply "$FM_HOME/state" t1 idle --gen "$gen" --source claude-hook --event stop
  run 0 "first done report is observed" "$R/bin/fm-crew-state.sh" t1
  grep -qx "local_done_head=$A" "$M" || { echo "!! A not pinned"; BAD=1; }
}
mk() { echo "$1" > "$T/$1.txt"; git -C "$T" add .; git -C "$T" commit -qm "$1"; H=$(git -C "$T" rev-parse HEAD); }
words() { printf 'Captain: approved, land %s\n' "$1" > "$C/words"; }
run() { # want-rc(0|N) label cmd...
  local w=$1 l=$2 o rc=0; shift 2; o=$("$@" 2>&1) || rc=$?
  o=$(printf '%s\n' "$o" | grep -Ev "^●|^$|^WARNING: watcher" ); printf '\n# %s\n$ %s\n%s\n[exit %s]' "$l" "$(printf %s "$*" | sed "s|$W|\$W|g; s|$R/||g")" "${o//$W/\$W}" "$rc"
  if { [ "$w" = 0 ] && [ $rc = 0 ]; } || { [ "$w" = N ] && [ $rc != 0 ]; }; then echo " as expected"; else echo " !! UNEXPECTED"; BAD=1; fi; OUT=$o; }
has() { case "$OUT" in *"$1"*) ;; *) echo "!! output lacks: $1"; BAD=1;; esac; }
check() { if eval "$2"; then echo "CHECK ok: $1"; else echo "!! CHECK FAILED: $1"; BAD=1; fi; }
main() { git -C "$P" rev-parse main; }
L=$R/bin/fm-merge-local.sh
appr() { echo "$L --approve-revision t1"; }
case $g in
base) setup x; mk B; words $H
  run N "BASE CODE: land corrected B" "$OLD/bin/fm-merge-local.sh" t1; has "differs from the recorded"
  run N "BASE CODE: no approval route" "$OLD/bin/fm-merge-local.sh" --approve-revision t1 $H "$C/words"; has "invalid local merge request"
  check "main unchanged" '[ $(main) != $A ] && [ $(main) != $H ]';;
life) setup x; b0=$(main); mk B; B=$H; words $B
  run N "land B before approval" $L t1; has "differs from the recorded"
  run 0 "readiness is withheld at B" "$R/bin/fm-crew-state.sh" t1; has "state: blocked"
  check "observing done did not approve B" '! grep -q local_revision_approval "$M"'
  run 0 "approve B" $(appr) $B "$C/words"
  check "approval alone did not land" '[ $(main) = $b0 ]'
  run 0 "readiness after approval" "$R/bin/fm-crew-state.sh" t1; has "state: done"
  mk C; Cc=$H
  run N "land unapproved C" $L t1; has "differs from the recorded"
  run N "reuse B words for C" $(appr) $Cc "$C/words"; has "must contain the full commit ID"
  words $Cc; run 0 "approve C" $(appr) $Cc "$C/words"
  run 0 "land C" $L t1
  check "main is exactly C" '[ $(main) = $Cc ]'
  check "C file is in project checkout, tree clean" '[ -f "$P/C.txt" ] && [ -z "$(git -C "$P" status --porcelain)" ]'
  check "original pin still A, once" '[ "$(grep ^local_done_head= "$M")" = "local_done_head=$A" ]'
  echo "-- stored records"; grep -E '^local_' "$M";;
hold) setup x; mk B; b0=$(main); words $H
  run 0 "captain holds task" "$R/bin/fm-captain-hold.sh" hold t1 --reason "check revision"
  run 0 "approve B while held" $(appr) $H "$C/words"
  run N "land while held" $L t1; has "still held for the captain"
  check "main unchanged" '[ $(main) = $b0 ]'
  run 0 "release hold" "$R/bin/fm-captain-hold.sh" answer t1 --decision-file "$C/words" --release
  run 0 "land B" $L t1; check "main is B" '[ $(main) = $H ]';;
refuse) setup x; mk B; B=$H; b0=$(main); words $B; cp "$M" "$C/m0"
  run N "abbreviated ID" $(appr) ${B:0:12} "$C/words"
  run N "symbolic ref" $(appr) fm/t1 "$C/words"
  run N "missing approval file" $(appr) $B "$C/none"
  printf 'land it\n' > "$C/vague"; run N "words without the ID" $(appr) $B "$C/vague"
  echo x > "$T/junk"; run N "dirty worker" $(appr) $B "$C/words"; has "uncommitted"; rm "$T/junk"
  echo away > "$FM_HOME/state/.afk"; run N "captain away" $(appr) $B "$C/words"; has attended; rm "$FM_HOME/state/.afk"
  git -C "$T" commit -q --amend -m "B again"; git -C "$T" reset -q --hard $A; git -C "$T" commit -q --amend -m "A rewritten"; H=$(git -C "$T" rev-parse HEAD); words $H
  run N "rewritten history" $(appr) $H "$C/words"; has "not a strict descendant"
  git -C "$P" replace --graft $H $A; run N "rewritten history disguised by git replace" $(appr) $H "$C/words"; has "not a strict descendant"
  check "metadata byte-identical, main unchanged" 'cmp -s "$C/m0" "$M" && [ $(main) = $b0 ]';;
tamper) setup x; mk B; B=$H; b0=$(main); words $B; run 0 "approve B" $(appr) $B "$C/words"; cp "$M" "$C/m1"
  sed "s/\"previous\":\"$A\"/\"previous\":\"$b0\"/" "$C/m1" > "$M"; run N "land with edited previous head" $L t1; has malformed
  git -C "$T" reset -q --hard $A; echo 'local_revision_approval=' >> "$M"; run N "broken row must not fall back to A" $L t1; has malformed
  cp "$C/m1" "$M"; run N "A is superseded by approved B" $L t1; has differs
  check "main unchanged" '[ $(main) = $b0 ]'
  git -C "$T" reset -q --hard $B; run 0 "intact record lands B" $L t1; check "main is B" '[ $(main) = $B ]'
  mk D; words $H; run N "approve after landing" $(appr) $H "$C/words"; has "already landed";;
race) setup x; mk B; words $H; ok=0
  for i in 1 2 3 4 5 6; do $(appr) $H "$C/words" > "$C/o$i" 2>&1 & p[$i]=$!; done
  for i in 1 2 3 4 5 6; do if wait ${p[$i]}; then ok=$((ok+1)); fi; done
  echo; echo "# six simultaneous approvals of B: $ok succeeded"; grep -hE "refused|recorded local" "$C"/o? | sed "s#$W#\$W#g"
  check "one succeeded" '[ $ok = 1 ]'; check "one row" '[ $(grep -c ^local_revision_approval= "$M") = 1 ]'
  run 0 "land B" $L t1; check "main is B" '[ $(main) = $H ]';;
esac
[ $BAD = 0 ] && echo "GROUP $g: PASS" || { echo "GROUP $g: FAIL"; exit 1; }
