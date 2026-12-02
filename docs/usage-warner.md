# Local usage threshold warner

`bin/fm-usage-warner.sh` is an opt-in, macOS-only threshold warner for usage windows.
It reads default Claude usage unless the operator binds an explicit credential profile.
It is a warner, not a viewer: it never renders a live usage report, and it speaks only once when a configured window reaches a configured percentage of itself consumed.

The read itself is not new.
[`quota-axi`](configuration.md) is the quota reader this fleet depends on; the warner uses its window data without reimplementing that read.
Default Claude reads use `bin/fm-quota-axi-lib.sh`'s provider-row join.
Explicit profile reads use `--profile-only` and require one fresh provider row.
Every call passes `--no-credential-refresh`, so the read is strictly read-only; the script never passes `--allow-keychain-prompt` or any other credential-refreshing flag.

## Opt-in is load-bearing

An unconfigured home sees no behaviour change: `check` stays completely silent, and `arm` refuses outright rather than registering a check that would never have anything to warn about.
Nothing here makes `quota-axi` a dependency of anything beyond this one feature.

## Configuring thresholds (config/usage-warner)

Thresholds live in `config/usage-warner`, local and gitignored; its threshold and sound-preference schema is owned by [`configuration.md`](configuration.md#local-claude-usage-warner-configusage-warner).
`<window-id>` reuses `quota-axi`'s own `--json` `id` vocabulary - `five_hour`, `seven_day`, `model:<name>`, and so on - rather than inventing a second one.
A configured window id the account does not return is silently never compared: this is a local convenience feature, not a critical monitor, so a stale or unavailable id is not treated as a misconfiguration to flag.

Use the bound provider's actual window IDs.
Claude uses `five_hour` and `seven_day`; another provider can use different IDs or return only one window.
A missing window is not proof of available quota.
See [`docs/examples/usage-warner`](examples/usage-warner) for a starting point to copy into a local `config/usage-warner`.

## Binding a Pi seat

The [explicit target schema](configuration.md#explicit-profile-target) owns profile and Pi identity binding.
A Pi `openai-codex` launch can bind its selected agent directory to an existing Codex home with the same account identity.
This never reads every entry in `QUOTA_AXI_CODEX_HOMES`, changes a pin, refreshes a credential or switches accounts.
The target must describe the verified launch, not a guessed seat.
Arming checks that binding before it writes the polling shim.
Each later check verifies the account identities again and refuses a mismatch.
Use the provider's actual IDs for both warning tiers.
If a window is absent, that window has no live coverage even when controlled threshold tests pass.

## Behaviour: one read, two callers, edge-triggered

`check` is the one read with two callers - a human or another script running `fm-usage-warner.sh check` directly (on demand), and the watcher polling the registered shim on its normal `FM_CHECK_INTERVAL` cadence once armed (periodic).
Both hit the identical function, so this is one program with two callers, not two programs, and there is no daemon and no schedule of its own.
When the two overlap, they are serialized on `state/.usage-warner.lock`, and a check that finds that lock held exits quietly, so one crossing still warns once.

A window that crosses a configured threshold notifies once, stays quiet while it remains at or above that threshold, and re-arms the moment it next reads back below threshold (an account-level window's own reset does exactly this).
Each directive is tracked on its own, so tiered thresholds on one window such as `five_hour:80` and `five_hour:95` each warn on their own crossing.
Multiple windows crossing in the same read are batched into one notification rather than one per window.
A standing read failure (`quota-axi` missing, `jq` missing, a malformed response, or a read that does not finish inside its bound) is reported once until it changes, the same contract `bin/fm-mail-check.sh` and `bin/fm-tool-update-check.sh` already use for their own standing checks.
The read bound is 10 seconds, or `FM_CHECK_TIMEOUT` minus 3 seconds when that is lower, so the watcher never kills the check first; when that leaves under 1 second the read is skipped and reported as not measured.

## Notification path

Warnings reach macOS through Notification Center (`osascript display notification`), the same OS-level path firstmate's own away-mode wedge alarm resolves to on this platform ([`bin/fm-supervise-daemon.sh`](../bin/fm-supervise-daemon.sh)'s `wedge_alarm_via_osascript`), so the home keeps one alert mechanism rather than two.
This script does not source or call into that daemon: production only execs the daemon, and the daemon's own library-mode guard defaults its notifier seam to "discard" whenever it is sourced instead, specifically so a second sourcing consumer can never fire a real notification through it.
The away-mode config schema and max-defer rate limiting are also specific to buffered escalations, not to this feature's own edge-triggered de-dupe.
So this script posts the identical OS call under its own title instead, which is the reusable part of "the same alerting path" without reaching into daemon-internal, away-mode-specific state.
Notification Center is macOS-only, so `arm` refuses on any other platform.

## Relationship to the quota process-event source

[`bin/fm-procevent-quota.sh`](../bin/fm-procevent-quota.sh) reads the same `quota-axi` snapshot, so the two are worth telling apart.
That source arms a blocking poll that fires at most once, wakes firstmate with a durable `check:` event, compares a tracked provider's aggregate `effectivePercentRemaining`, and must be re-armed by hand for any further monitoring.
This warner is the standing half of that problem: it compares each named window separately and re-arms itself every time a window reads back below its threshold.
A crossing raises a macOS notification and, once armed, also reaches firstmate as one `check:` wake per crossing, because the armed shim's report line is what the watcher turns into that wake.
Naming the window is the point, because the session and weekly windows exhaust at very different times, so an aggregate figure does not say which one is about to run out.
Neither replaces the other, and arming both is reasonable: this one warns per window on every crossing while a window is still closing, and the other fires once on a provider-wide aggregate until it is re-armed by hand.

## Arming

Arm once per home with `bin/fm-usage-warner.sh arm` and remove it with `bin/fm-usage-warner.sh disarm`; what each writes or removes, and when `arm` refuses, is owned by [`configuration.md`](configuration.md#local-claude-usage-warner-configusage-warner).

## What this never does

Install, refresh, or write any credential; read or render a live usage report; or make `quota-axi` a dependency of anything beyond this one opt-in feature.
Account or seat switching is explicitly out of scope.
The reader uses either the historical default Claude lane or one explicit profile, never a fallback account.

It also does not stop or pace anything: crossing a threshold posts a warning and nothing else, so dispatch, running work, and merge behaviour are all unchanged.
Its coverage is exactly what `quota-axi` can see locally.
A plan or organisation spend cap that `quota-axi` does not report is therefore not covered by any threshold configured here, and surfaces only as an error in a harness pane; a silent warner means no configured window crossed, never that no cap is close.
