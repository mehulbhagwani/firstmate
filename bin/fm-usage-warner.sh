#!/usr/bin/env bash
# fm-usage-warner.sh - opt-in local usage-window threshold warner.
# Optional config/usage-warner-target binds one explicit provider/profile.
# Profile reads require quota-axi --profile-only and never discover other seats.
# A Pi Codex binding also requires matching accountId in its selected agent dir.
# No target retains the historical default Claude read.
# A target change resets threshold history; malformed targets never fall back.
#
# Usage:
#   fm-usage-warner.sh [check]
#   fm-usage-warner.sh arm
#   fm-usage-warner.sh disarm
#   fm-usage-warner.sh --help
#
# A THRESHOLD WARNER, NOT A USAGE VIEWER. quota-axi is the one quota
# reader this fleet depends on (bin/fm-quota-axi-lib.sh); this script never
# re-implements that read, and never renders a live percentage report. All it
# adds is: run that existing read, and speak once when a configured window
# reaches a configured percentage of itself consumed. docs/usage-warner.md
# owns the behaviour reference and its rationale; docs/configuration.md
# ("Local Claude usage warner") owns the config/usage-warner threshold
# schema. This header owns the mechanics below.
#
# `check` is the one read with two callers - the watcher, on its normal
# FM_CHECK_INTERVAL cadence once armed, and a human or another script running
# `fm-usage-warner.sh check` directly. Both hit this exact function, so this is
# one program with two callers, not two programs. No daemon, and no schedule of
# its own: the periodic half rides the watcher's existing check-shim cadence.
#
# Opt-in is load-bearing and enforced here: `check` returns silently before any
# read when config/usage-warner yields no valid directive, and `arm` refuses
# rather than registering a check that could never speak. An unconfigured home
# therefore gains no behaviour change, no new failure mode, and no new hard
# dependency.
#
# Default read: quota-axi --provider claude --json --full --no-credential-refresh.
# An explicit target adds --profile-only and sets exactly one profile directory.
# The capability probe and read share one fm_run_timed bound.
# `--no-credential-refresh` keeps every call strictly read-only; this script never passes `--allow-keychain-prompt` or any other
# credential-refreshing flag, and never installs, refreshes, or writes a
# credential. The snapshot is validated with fm_quota_json_valid and the
# default provider row uses FM_QUOTA_ROW_JQ's quota_row, the dispatch join.
# A profile-only response must contain exactly one fresh matching row.
# Per-window percentages come from that row's `windows[]` entries, which carry
# quota-axi's own window ids; each entry is filtered on the types this script
# needs, because fm_quota_json_valid constrains quotaSemantics rather than
# windows[]. A read that yields no usable window is reported, never assumed ok.
#
# Notifications are posted with `osascript display notification` under this
# script's own title - the same OS-level call bin/fm-supervise-daemon.sh's
# wedge_alarm_via_osascript makes, without sourcing or otherwise coupling to
# that daemon's away-mode-specific config and rate limiting. Notification
# Center is macOS-only, so `arm` refuses on any other platform rather than
# registering a check that can never speak.
#
# Edge-triggered with a de-dupe record (state/.usage-warner): a window that
# crosses a threshold notifies once, stays quiet while it remains at or above
# it, and re-arms the moment it next reads back below. A window missing from
# an otherwise good read is not a below reading, so its entry is kept. The
# record keys each entry on the "<window-id>:<percent>" directive, so tiered
# thresholds on one window each warn on their own crossing. A v1 record keyed
# on the bare window id is still read: its entry stands for every threshold
# of that window, so an upgrade never re-warns a window that was already
# reported. The record also
# remembers the last reported check line so a standing read failure is reported
# once until it changes - the same contract bin/fm-mail-check.sh and
# bin/fm-tool-update-check.sh already use, and whose arm/disarm/shim-write
# shape this script follows rather than inventing a third one.
#
# A configured window id the account does not return is silently never
# compared: this is a local convenience feature, not a critical monitor, so a
# stale or unavailable id is not treated as a misconfiguration to flag.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/usage-warner"
RECORD="$STATE/.usage-warner"
RECORD_SCHEMA=fm-usage-warner-v2
RECORD_SCHEMA_V1=fm-usage-warner-v1
CHECK_LOCK="$STATE/.usage-warner.lock"
CHECK_ID=usage-warner
CHECK_SHIM="$STATE/$CHECK_ID.check.sh"
CHECK_TRUST="$STATE/$CHECK_ID.check-trust"
REGISTER_BIN="$SCRIPT_DIR/fm-check-register.sh"
PROVIDER=claude
PROFILE=
BINDING=claude:default
TARGET="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/usage-warner-target"
MAX_LINE=1000

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

usage() {
  cat <<'EOF'
Usage:
  fm-usage-warner.sh [check]   read bound usage once and warn only on a new
                                threshold crossing (silent when unconfigured,
                                unchanged, or nothing crossed)
  fm-usage-warner.sh arm       write and register state/usage-warner.check.sh
  fm-usage-warner.sh disarm    remove the check shim, its trust binding, and
                                the de-dupe record
  fm-usage-warner.sh --help    print this help

Thresholds are read from config/usage-warner (local, gitignored), whose schema
is owned by docs/configuration.md ("Local Claude usage warner").
Banners are always silent; a sound:off line is accepted and changes nothing.
Optional config/usage-warner-target binds an explicit provider/profile.
Without it, the historical default Claude read is unchanged.
See docs/usage-warner.md for the behaviour reference and
docs/examples/usage-warner for a starting point.
EOF
}

die_usage() {
  printf 'fm-usage-warner: %s\n' "$1" >&2
  usage >&2
  exit 2
}

# The watcher's per check bound, read from this check's own environment because
# the watcher runs the check as a direct child. fm_run_timed counts a whole
# second before it alarms and allows a second of kill grace, so the read bound
# leaves that margin below it, and never exceeds 10 seconds for a single local
# call. A bound that leaves no room is reported as a read not measured.
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}
case "$CHECK_TIMEOUT" in
  ''|*[!0-9]*|0) CHECK_TIMEOUT=30 ;;
esac
READ_TIMEOUT_SECS=$((CHECK_TIMEOUT - 3))
[ "$READ_TIMEOUT_SECS" -le 10 ] || READ_TIMEOUT_SECS=10

# --- config -------------------------------------------------------------
# Prints "<window-id>\t<percent>" once per valid directive in config/usage-warner,
# or nothing at all when the file is absent, empty, or has no valid directive.
# That "nothing" is the opt-in gate every other action checks. A repeated
# directive is printed once.
config_thresholds() {
  local line id percent seen=""
  [ -f "$CONFIG" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    case "$line" in '#'*) continue ;; esac
    id=${line%:*}
    percent=${line##*:}
    [ "$id" != "$line" ] || continue
    [ -n "$id" ] || continue
    case "$percent" in ''|*[!0-9]*) continue ;; esac
    [ "$percent" -ge 1 ] && [ "$percent" -le 100 ] || continue
    ! id_in_list "$seen" "${id}:${percent}" || continue
    seen="${seen}${id}:${percent}
"
    printf '%s\t%s\n' "$id" "$percent"
  done < "$CONFIG"
}

# lookup_value <table> <key>: <table> is newline-separated "key<TAB>value" rows;
# prints the first matching value, or nothing when <key> is not present.
lookup_value() {
  printf '%s\n' "$1" | awk -F'\t' -v k="$2" '$1==k{print $2; exit}'
}

# id_in_list <newline-list> <id>: exact-line membership test.
id_in_list() {
  [ -n "$2" ] || return 1
  printf '%s\n' "$1" | grep -qxF -- "$2"
}

# Resolve only explicit, non-secret binding data. Never source config as code.
# Profile-only reads select exactly one credential file, bypassing discovery.
resolve_target() {
  local pi_dir account profile_account
  PROVIDER=claude PROFILE='' BINDING=claude:default
  [ -e "$TARGET" ] || [ -L "$TARGET" ] || return 0
  command -v jq >/dev/null 2>&1 || { printf 'jq is not installed\n'; return 1; }
  if [ ! -f "$TARGET" ] || [ -L "$TARGET" ] || ! jq -e '
    type == "object" and
    ((keys - ["provider", "profile", "pi_agent_dir"]) | length == 0) and
    (.provider == "codex" or .provider == "claude") and
    (.profile | type == "string" and startswith("/") and (test("[\u0000-\u001f]") | not)) and
    ((has("pi_agent_dir") | not) or
      (.provider == "codex" and (.pi_agent_dir | type == "string" and startswith("/") and (test("[\u0000-\u001f]") | not))))
    ' "$TARGET" >/dev/null 2>&1; then
    printf 'invalid usage-warner-target; no account was read\n'; return 1
  fi
  PROVIDER=$(jq -r .provider "$TARGET")
  PROFILE=$(jq -r .profile "$TARGET")
  BINDING=$(jq -cn --arg p "$PROVIDER" --arg d "$PROFILE" '{provider:$p,profile:$d}')
  pi_dir=$(jq -r '.pi_agent_dir // empty' "$TARGET")
  if [ -n "$pi_dir" ]; then
    account=$(jq -er '."openai-codex".accountId | select(type == "string" and length > 0)' "$pi_dir/auth.json" 2>/dev/null) || {
      printf 'cannot verify the selected Pi account identity\n'; return 1;
    }
    profile_account=$(jq -er '.tokens.account_id | select(type == "string" and length > 0)' "$PROFILE/auth.json" 2>/dev/null) || {
      printf 'cannot verify the bound Codex profile identity\n'; return 1;
    }
    [ "$account" = "$profile_account" ] || {
      printf 'Pi account differs from the bound Codex profile; no account was read\n'; return 1;
    }
    BINDING=$(jq -cn --arg p "$PROVIDER" --arg d "$PROFILE" --arg a "$pi_dir" --arg i "$account" \
      '{provider:$p,profile:$d,pi_agent_dir:$a,account:$i}')
  fi
}

# --- the one read ---------------------------------------------------------
# On success (exit 0), prints "<window-id>\t<percentUsed>" once per window
# quota-axi returns for the selected account. On failure (exit 1),
# prints one plain-text reason instead - the caller is always invoked through
# command substitution, which runs this function in a subshell, so a side
# channel global would never make it back to the caller; the captured stdout
# is the only channel that does. quota_row is the exact join
# bin/fm-quota-axi-lib.sh's dispatch consumers already use to pick a provider's
# row, so this never invents a second selection rule; an empty lane resolves to
# the default account on a schema-6 snapshot, matching schema 5's single row
# per provider. Explicit targets instead read only the named profile and accept
# its sole provider row. No account switch or default fallback is performed.
usage_warner_read() {
  local json rc=0 rows
  local -a command_args=()
  resolve_target || return 1
  command -v quota-axi >/dev/null 2>&1 || {
    printf 'quota-axi is not installed\n'
    return 1
  }
  command -v jq >/dev/null 2>&1 || {
    printf 'jq is not installed\n'
    return 1
  }
  if [ "$READ_TIMEOUT_SECS" -lt 1 ]; then
    printf 'quota-axi read not measured: FM_CHECK_TIMEOUT of %ss leaves no room for a read\n' "$CHECK_TIMEOUT"
    return 1
  fi
  if [ -n "$PROFILE" ]; then
    # Capability probe and read share ONE timeout, including child processes.
    # shellcheck disable=SC2016 # Variables belong to the bounded child shell.
    command_args=(bash -c '
      help=$(quota-axi --help) || exit 76
      case "$help" in *--profile-only*) ;; *) exit 76 ;; esac
      exec "$@"
      ' _ env)
    case "$PROVIDER" in
      codex) command_args+=("CODEX_HOME=$PROFILE") ;;
      claude) command_args+=("CLAUDE_CONFIG_DIR=$PROFILE") ;;
    esac
    command_args+=(quota-axi --provider "$PROVIDER" --profile-only --json --full --no-credential-refresh)
  else
    command_args=(quota-axi --provider "$PROVIDER" --json --full --no-credential-refresh)
  fi
  json=$(fm_run_timed "$READ_TIMEOUT_SECS" "${command_args[@]}" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 124 ]; then
    printf 'quota-axi read did not finish within the %ss budget\n' "$READ_TIMEOUT_SECS"
    return 1
  elif [ "$rc" -eq 76 ]; then
    printf 'quota-axi lacks verified --profile-only support; no account was read\n'
    return 1
  elif [ "$rc" -ne 0 ] || [ -z "$json" ]; then
    printf 'quota-axi read failed\n'
    return 1
  fi
  if ! printf '%s\n' "$json" | fm_quota_json_valid; then
    printf 'quota-axi returned an unexpected response shape\n'
    return 1
  fi
  if [ -n "$PROFILE" ] && ! printf '%s\n' "$json" | jq -e --arg p "$PROVIDER" '
    [.providers[] | select(.provider == $p)] | length == 1 and
      (.[0].state.status == "fresh" and .[0].state.stale == false)
    ' >/dev/null 2>&1; then
    printf 'bound profile did not return one fresh provider row\n'; return 1
  fi
  rows=$(printf '%s\n' "$json" | jq -r --arg provider "$PROVIDER" --arg lane '' --arg profile "$PROFILE" "$FM_QUOTA_ROW_JQ"'
    (if $profile != "" then [.providers[] | select(.provider == $provider)][0]
     else quota_row(.; $provider; $lane) end) as $row
    | if ($row // null) == null then empty else
        ($row.windows // [])[]
        | select((.percentUsed | type) == "number")
        | select((.id | type) == "string")
        | "\(.id)\t\(.percentUsed)"
      end
  ' 2>/dev/null)
  if [ -z "$rows" ]; then
    printf 'quota-axi returned no usable %s windows\n' "$PROVIDER"
    return 1
  fi
  printf '%s\n' "$rows"
}

# --- notification ---------------------------------------------------------
# Post a macOS Notification Center banner. `display notification` is OS-level,
# independent of any terminal pane. The summary is passed as an argv item
# (never interpolated into the AppleScript source) so its text can never break
# the script, matching bin/fm-supervise-daemon.sh's own osascript notifier.
# The banner never carries a `sound name` clause: macOS treats any clause, even
# an empty `sound name ""`, as a sounding notification, and omitting it is the
# silent form. sound:off in config/usage-warner therefore needs no extra
# argument here; the default delivery already omits the clause.
usage_warner_notify() {  # <summary>
  local summary=$1 title='Firstmate: Claude usage'
  [ "$PROVIDER" != codex ] || title='Firstmate: Codex usage'
  command -v osascript >/dev/null 2>&1 || {
    printf 'fm-usage-warner: osascript not found; cannot post a notification\n' >&2
    return 1
  }
  osascript -e 'on run argv' \
    -e 'display notification (item 1 of argv) with title (item 2 of argv)' \
    -e 'end run' "$summary" "$title" >/dev/null 2>&1
}

# --- de-dupe record -------------------------------------------------------
RECORD_REPORTED=
RECORD_NOTIFIED=

# record_read <thresholds>: <thresholds> is config_thresholds' output, used to
# expand a v1 record's bare window ids into every configured directive for
# that window, so RECORD_NOTIFIED always holds "<window-id>:<percent>" keys.
record_read() {
  local thresholds=$1 line in_notified=0 notified="" v1=0 id threshold saved_binding=claude:default
  RECORD_REPORTED=
  RECORD_NOTIFIED=
  [ -f "$RECORD" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$RECORD_SCHEMA") continue ;;
      "$RECORD_SCHEMA_V1") v1=1 ;;
      binding=*) saved_binding=${line#binding=} ;;
      reported=*) RECORD_REPORTED=${line#reported=} ;;
      notified-begin) in_notified=1 ;;
      notified-end) in_notified=0 ;;
      *)
        if [ "$in_notified" -eq 1 ]; then
          notified="${notified}${line}
"
        fi
        ;;
    esac
  done < "$RECORD"
  if [ "$saved_binding" != "$BINDING" ]; then
    RECORD_REPORTED='' RECORD_NOTIFIED=''
    return 0
  fi
  notified=${notified%$'\n'}
  if [ "$v1" -eq 1 ]; then
    while IFS=$'\t' read -r id threshold; do
      [ -n "$id" ] || continue
      if id_in_list "$notified" "$id"; then
        RECORD_NOTIFIED="${RECORD_NOTIFIED}${id}:${threshold}
"
      fi
    done <<< "$thresholds"
    notified=${RECORD_NOTIFIED%$'\n'}
  fi
  RECORD_NOTIFIED=$notified
  return 0
}

record_write() {  # <reported-line> <notified-newline-list>
  local reported=$1 notified=$2 tmp
  mkdir -p "$STATE" 2>/dev/null || return 1
  tmp=$(mktemp "$STATE/.fm-usage-warner.XXXXXX" 2>/dev/null) || return 1
  chmod 0600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  {
    printf '%s\n' "$RECORD_SCHEMA"
    printf 'binding=%s\n' "$BINDING"
    printf 'reported=%s\n' "$reported"
    printf 'notified-begin\n'
    [ -z "$notified" ] || printf '%s\n' "$notified"
    printf 'notified-end\n'
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$RECORD" || { rm -f -- "$tmp"; return 1; }
  return 0
}

# --- check ------------------------------------------------------------------
# Overlapping checks (the watcher's cadence and an on-demand run) are
# serialized on state/.usage-warner.lock so both cannot read the same record
# and warn for one crossing. A check that finds the lock held exits quietly:
# the holder is already doing this read.
action_check() {
  local thresholds
  thresholds=$(config_thresholds)
  [ -n "$thresholds" ] || return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_try_acquire "$CHECK_LOCK" || return 0
  check_locked "$thresholds"
  fm_lock_release "$CHECK_LOCK"
  return 0
}

check_locked() {
  local thresholds=$1 windows_out status_line="" read_out read_rc=0

  # Resolve in this process too: usage_warner_read runs in a subshell, and the
  # parent owns binding-scoped de-duplication and persistence.
  resolve_target >/dev/null || true
  record_read "$thresholds"

  read_out=$(usage_warner_read)
  read_rc=$?
  if [ "$read_rc" -ne 0 ]; then
    status_line="usage-warner: $read_out"
    if [ "$status_line" != "$RECORD_REPORTED" ]; then
      fm_cap_line_var "$status_line" "$MAX_LINE"
      printf '%s\n' "$FM_LINE_CAP_LINE"
    fi
    record_write "$status_line" "$RECORD_NOTIFIED"
    return 0
  fi
  windows_out=$read_out

  local id threshold pct notified_new="" crossed=""
  while IFS=$'\t' read -r id threshold; do
    [ -n "$id" ] || continue
    pct=$(lookup_value "$windows_out" "$id")
    if [ -z "$pct" ]; then
      if id_in_list "$RECORD_NOTIFIED" "${id}:${threshold}"; then
        notified_new="${notified_new}${id}:${threshold}
"
      fi
      continue
    fi
    if awk -v p="$pct" -v t="$threshold" 'BEGIN{exit !(p+0>=t+0)}'; then
      notified_new="${notified_new}${id}:${threshold}
"
      if ! id_in_list "$RECORD_NOTIFIED" "${id}:${threshold}"; then
        crossed="${crossed}${id} at ${pct}% (>=${threshold}%); "
      fi
    fi
  done <<< "$thresholds"
  notified_new=${notified_new%$'\n'}

  status_line=""
  if [ -n "$crossed" ]; then
    crossed=${crossed%; }
    status_line="usage-warner: $crossed"
    fm_cap_line_var "$status_line" "$MAX_LINE"
    printf '%s\n' "$FM_LINE_CAP_LINE"
    usage_warner_notify "$crossed" || true
  fi
  record_write "$status_line" "$notified_new"
  return 0
}

# --- arm / disarm -----------------------------------------------------------
# The home is embedded already resolved, because the watcher runs the shim from
# its own working directory and a relative spelling would send the check to a
# different home, or to none at all.
shim_content() {
  local home=$1
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    '# Auto-generated by fm-usage-warner.sh - usage threshold poll shim.' \
    '# The watcher validates these bytes, then dispatches the trusted check script.' \
    "export FM_HOME=$(printf '%q' "$home")" \
    "exec $(printf '%q' "$SCRIPT_DIR/fm-usage-warner.sh") check"
}

# Write the shim the way this repo writes its other trusted check shims
# (bin/fm-mail-check.sh, bin/fm-tool-update-check.sh): guards run before
# anything is written, so a symlink at the shim path is refused instead of
# followed, and the bytes arrive by rename so the watcher never reads a
# half-written shim and rejects it as unauthenticated.
SHIM_WRITE_TMP=

shim_write() {
  local want=$1 device tmp
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 1
  device=$(fm_pr_file_device "$STATE") || return 1
  [ -n "$device" ] || return 1
  fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" || return 1
  if [ -e "$CHECK_SHIM" ] && [ "$(fm_pr_file_mode "$CHECK_SHIM")" = 700 ] \
    && [ "$(cat "$CHECK_SHIM" 2>/dev/null)" = "$want" ]; then
    return 0
  fi
  tmp=$(umask 077; mktemp "$STATE/.fm-usage-warner-check.XXXXXX" 2>/dev/null) || return 1
  SHIM_WRITE_TMP=$tmp
  if ! printf '%s\n' "$want" > "$tmp" \
    || ! chmod 0700 "$tmp" \
    || ! fm_pr_private_file_valid "$tmp" 700 "$device"; then
    rm -f -- "$tmp"
    SHIM_WRITE_TMP=
    return 1
  fi
  if ! fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" \
    || ! mv -f -- "$tmp" "$CHECK_SHIM"; then
    rm -f -- "$tmp"
    SHIM_WRITE_TMP=
    return 1
  fi
  SHIM_WRITE_TMP=
  fm_pr_private_file_valid "$CHECK_SHIM" 700 "$device"
}

shim_backup() {
  local device tmp
  device=$(fm_pr_file_device "$STATE") || return 1
  [ -n "$device" ] || return 1
  tmp=$(umask 077; mktemp "$STATE/.fm-usage-warner-check.XXXXXX" 2>/dev/null) || return 1
  if ! cat "$CHECK_SHIM" > "$tmp" 2>/dev/null \
    || ! chmod 0700 "$tmp" \
    || ! fm_pr_private_file_valid "$tmp" 700 "$device"; then
    rm -f -- "$tmp"
    return 1
  fi
  printf '%s\n' "$tmp"
}

ARM_BACKUP=

# An unregistered shim is not inert: the watcher rejects it on every cycle and
# wakes firstmate about unauthenticated state checks. So a failed or
# interrupted arm never leaves the home holding a shim without a matching trust
# binding: an already-bound shim is put back, otherwise the shim goes.
arm_rollback() {
  [ -z "$SHIM_WRITE_TMP" ] || rm -f -- "$SHIM_WRITE_TMP"
  SHIM_WRITE_TMP=
  if [ -n "$ARM_BACKUP" ]; then
    mv -f -- "$ARM_BACKUP" "$CHECK_SHIM" 2>/dev/null || rm -f -- "$ARM_BACKUP"
    ARM_BACKUP=
    if fm_custom_check_registered "$STATE" "$CHECK_ID"; then
      return 0
    fi
  fi
  rm -f -- "$CHECK_SHIM"
}

# shellcheck disable=SC2329  # Registered by action_arm's signal trap.
arm_interrupted() {
  arm_rollback
  printf 'fm-usage-warner: arming was interrupted, so state/%s.check.sh is not armed\n' "$CHECK_ID" >&2
  exit 1
}

action_arm() {
  if [ "$(uname)" != Darwin ]; then
    printf 'fm-usage-warner: Notification Center is only available on macOS; nothing to arm on %s\n' "$(uname)" >&2
    return 1
  fi
  if [ -z "$(config_thresholds)" ]; then
    printf 'fm-usage-warner: no threshold configured at %s\n' "$CONFIG" >&2
    return 1
  fi
  resolve_target >&2 || return 1
  mkdir -p "$STATE" || return 1
  local home want
  case "$FM_HOME" in
    /*) home=$FM_HOME ;;
    *)
      home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || {
        printf 'fm-usage-warner: cannot resolve FM_HOME %s\n' "$FM_HOME" >&2
        return 1
      }
      ;;
  esac
  want=$(shim_content "$home")
  ARM_BACKUP=
  if [ -f "$CHECK_SHIM" ] && [ ! -L "$CHECK_SHIM" ]; then
    ARM_BACKUP=$(shim_backup) || {
      printf 'fm-usage-warner: could not save the existing %s\n' "$CHECK_SHIM" >&2
      return 1
    }
  fi
  # The shim exists unbound from the rename until the register returns, so a
  # signal in that window rolls back the same way a failure does.
  trap arm_interrupted HUP INT TERM
  if ! shim_write "$want"; then
    trap - HUP INT TERM
    arm_rollback
    printf 'fm-usage-warner: could not write %s\n' "$CHECK_SHIM" >&2
    return 1
  fi
  if ! FM_HOME="$home" "$REGISTER_BIN" "$CHECK_ID" >/dev/null; then
    trap - HUP INT TERM
    arm_rollback
    printf 'fm-usage-warner: could not register %s\n' "$CHECK_SHIM" >&2
    return 1
  fi
  trap - HUP INT TERM
  [ -z "$ARM_BACKUP" ] || rm -f -- "$ARM_BACKUP"
  ARM_BACKUP=
  printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
  return 0
}

action_disarm() {
  rm -f -- "$CHECK_SHIM" "$CHECK_TRUST" "$RECORD"
  printf 'disarmed: state/%s.check.sh\n' "$CHECK_ID"
  return 0
}

case "${1:-check}" in
  check) action_check ;;
  arm) action_arm ;;
  disarm) action_disarm ;;
  -h|--help) usage ;;
  *) die_usage "unknown action: $1" ;;
esac
