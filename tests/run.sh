#!/usr/bin/env bash
# tests/run.sh — reproducible test harness for no-git-guard. Output is TAP.
#
# Usage: tests/run.sh [--preflight-only]
# Environment:
#   GUARD_NAME     guarded entry name used by every fixture (default from the config: .git)
#   NGG_CONFIG     config holding [harness] protected_hosts/protected_units (see tests/lib.sh)
#   NGG_TEST_ROOT  existing empty directory for fixtures (default: a new mktemp directory)
#
# Everything the harness creates lives under the fixture root: a guard instance with a generated
# config watching only that root, copies of the examples for the verifier cases, and a temporary
# install prefix. The protection check runs first, before the fixture root is even created.
#
# Exit status: 0 all tests passed, 1 a test failed, 2 setup or configuration error,
# 3 refused by the protection check. --preflight-only runs the protection check and exits.
#
# Every repository script is run as `bash <script>` and the shim from a copy with the execute bit
# set, so the harness works from an archive that did not keep file modes. Shell options: `set -u`
# and `pipefail` (a failed journalctl or find inside a pipeline must not read as "0 lines"); no
# `set -e`, because each check reports its own result and the run must continue to the summary.

set -u -o pipefail

# shellcheck source=tests/lib.sh
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/lib.sh"
repo="$ngg_repo"

preflight_only=0
case "${1-}" in
  --preflight-only) preflight_only=1 ;;
  "") ;;
  *) printf 'usage: tests/run.sh [--preflight-only]\n' >&2; exit 2 ;;
esac

ngg_protection_check
protection=$?
(( protection == 0 )) || exit "$protection"
if (( preflight_only )); then
  printf 'preflight: may proceed with guarded name %s\n' "$NGG_NAME"
  exit 0
fi

for cmd in python3 find inotifywait timeout logger realpath setsid awk du pgrep sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || { printf 'missing required command: %s\n' "$cmd" >&2; exit 2; }
done
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' \
  || { printf 'python3 3.11 or later is required (tomllib)\n' >&2; exit 2; }

root="$(ngg_fixture_root)" || exit 2
N="$NGG_NAME"
export GUARD_NAME="$N"
S=3   # guard scan interval in this harness, seconds
D=1   # deep-scan interval, seconds

tests=0 failed=0
ok() { tests=$((tests + 1)); printf 'ok %d - %s\n' "$tests" "$1"; }
not_ok() { tests=$((tests + 1)); failed=$((failed + 1)); printf 'not ok %d - %s\n#   %s\n' "$tests" "$1" "${2:-}"; }
skip() { tests=$((tests + 1)); printf 'ok %d - %s # SKIP %s\n' "$tests" "$1" "$2"; }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else not_ok "$desc" "command failed: $*"; fi; }
gone() { [[ ! -e "$1" && ! -L "$1" ]]; }
present() { [[ -e "$1" || -L "$1" ]]; }
count() { find "$1" -mindepth 1 -maxdepth 1 -name "$2" 2>/dev/null | wc -l; }
log_has() { grep -qF -- "$1" "$root/guard.log" 2>/dev/null; }
log_count() { grep -cF -- "$1" "$root/guard.log" 2>/dev/null; }

# Move a prepared non-empty directory into place, so the guard never sees it half-written.
place_full() { # dest marker
  local stage="$root/stage/$RANDOM$RANDOM"
  mkdir -p "$stage" && printf '%s' "$2" > "$stage/HEAD" && mv -T "$stage" "$1"
}

printf '# fixture root %s, guarded name %s\n' "$root" "$N"

# --- 1. protection check (subprocesses run --preflight-only, so they write nothing) ----------
mkdir -p "$root/protect/empty"
printf '[guard]\nscan_roots = ["%s"]\n[harness]\nprotected_hosts = ["%s"]\n' "$root/protect" "$(uname -n)" > "$root/protect/host.toml"
out="$(GUARD_NAME=.git NGG_CONFIG="$root/protect/host.toml" NGG_TEST_ROOT="$root/protect/empty" bash "$repo/tests/run.sh" --preflight-only 2>&1)"; rc=$?
if (( rc == 3 )) && [[ "$out" == *"REFUSED"*"protected host pattern"* ]] && [[ -z "$(ls -A "$root/protect/empty")" ]]; then
  ok "GUARD_NAME=.git on a protected host is refused (exit 3) and the fixture root stays empty"
else
  not_ok "GUARD_NAME=.git on a protected host is refused" "rc=$rc out=$out"
fi
out="$(env -u GUARD_NAME NGG_CONFIG="$root/protect/host.toml" bash "$repo/tests/run.sh" --preflight-only 2>&1)"; rc=$?
if (( rc == 3 )); then ok "unset GUARD_NAME resolves to .git and is refused on a protected host"; else not_ok "unset GUARD_NAME is refused on a protected host" "rc=$rc out=$out"; fi
out="$(GUARD_NAME=.vcs-sentinel NGG_CONFIG="$root/protect/host.toml" bash "$repo/tests/run.sh" --preflight-only 2>&1)"; rc=$?
if (( rc == 0 )); then ok "a substitute name passes the protection check on the same host"; else not_ok "substitute name passes" "rc=$rc out=$out"; fi

# --- 2. configuration errors ------------------------------------------------------------------
mkdir -p "$root/cfgerr/sub"
guard_cfg_error() { # description config-file expected-text [env...]
  local desc="$1" cfg="$2" text="$3"; shift 3
  out="$(env "$@" timeout 10 bash "$repo/bin/no-git-guard" --config "$cfg" 2>&1)"; rc=$?
  if (( rc == 2 )) && [[ "$out" == *"$text"* ]]; then ok "$desc"; else not_ok "$desc" "rc=$rc out=$out"; fi
}
guard_cfg_error "guard: missing config -> exit 2 'file not found'" "$root/cfgerr/missing.toml" "file not found"
printf '[guard]\nscan_roots = ["%s"]\nscan_interval = 5\n' "$root/cfgerr" > "$root/cfgerr/typo.toml"
guard_cfg_error "guard: mistyped key -> exit 2 naming the key" "$root/cfgerr/typo.toml" "unknown key(s): scan_interval"
printf '[guard]\nshallow_roots = []\n' > "$root/cfgerr/noroots.toml"
guard_cfg_error "guard: no roots -> exit 2" "$root/cfgerr/noroots.toml" "configures no roots"
printf '[guard]\nscan_roots = ["%s"]\n' "$root/cfgerr" > "$root/cfgerr/valid.toml"
guard_cfg_error "guard: GUARD_NAME with a slash -> exit 2" "$root/cfgerr/valid.toml" "guarded name must be one path component" GUARD_NAME='a/b'
printf '[guard]\nscan_roots = ["%s", "%s/"]\n' "$root/cfgerr" "$root/cfgerr" > "$root/cfgerr/twice.toml"
guard_cfg_error "guard: the same root listed twice -> exit 2" "$root/cfgerr/twice.toml" "listed in both"
printf '[guard]\nscan_roots = ["%s"]\n[[verify.setting]]\nname = "x"\nformat = "yaml"\npath = "x"\nkey = "x"\nexpect = false\n' "$root/cfgerr" > "$root/cfgerr/badverify.toml"
guard_cfg_error "guard: an invalid [verify] row stops the guard too -> exit 2" "$root/cfgerr/badverify.toml" "format must be toml, json or jsonc"

# --- 3. guard daemon --------------------------------------------------------------------------
w="$root/ws"
mkdir -p "$root/stage" "$w/pre-full" "$w/proj" "$w/regen" "$w/vendor/repo" "$w/vendor/empty" "$w/node_modules/pkg" \
  "$w/pre-empty/$N" "$w/files/a" "$w/files/b" "$w/files/c" "$root/strict/node_modules/pkg" \
  "$root/top/sub/$N" "$root/top/$N" "$root/deep" "$root/outside/$N" "$root/link-target"
place_full "$w/pre-full/$N" pre-full
place_full "$w/vendor/repo/$N" vendor
mkdir -p "$w/vendor/empty/$N"
place_full "$w/node_modules/pkg/$N" excluded
place_full "$root/strict/node_modules/pkg/$N" strict
: > "$w/files/a/$N"
printf 'x' > "$w/files/b/$N"
printf 'keep' > "$root/link-target/data"
ln -s "$root/link-target" "$w/files/c/$N"

cat > "$root/guard.toml" <<EOF
[guard]
name = "$N"
scan_interval_seconds = $S
deep_scan_interval_seconds = $D
watch_depth = 3
max_quarantine_per_dir = 3
escalation_threshold = 5
escalation_cooldown_seconds = 3600
trash_alert_bytes = 1
log_file = "$root/guard.log"
log_tag = "ngg-harness"
alert_tag = "ngg-harness-alert"
state_dir = "$root/state"
trash_dir = "$root/trash"
shallow_roots = ["$root/top"]
scan_roots = ["$w"]
strict_roots = ["$root/strict"]
deep_generator_roots = ["$root/deep"]
exempt_prefixes = ["$w/vendor/"]
exclude_dirs = ["node_modules", ".cache"]

[harness]
protected_hosts = []
protected_units = []
EOF

# setsid gives the guard its own process group, so the harness can prove afterwards that nothing of
# it is left (pgrep -g) and can clean up the whole group if a test leaves something behind.
setsid bash "$repo/bin/no-git-guard" --config "$root/guard.toml" > "$root/guard.out" 2>&1 &
guard_pid=$!
guard_groups=("$guard_pid")
stop_guard() { # kills every process group this harness started
  local pgid
  for pgid in "${guard_groups[@]}"; do
    kill -TERM -- "-$pgid" 2>/dev/null
  done
  wait 2>/dev/null
  guard_groups=()
}
trap stop_guard EXIT

if ngg_wait_until 15 log_has "STARTUP-SCAN complete"; then
  ok "guard starts and logs STARTED and STARTUP-SCAN ($(grep -o 'STARTUP-SCAN complete in [0-9]*ms' "$root/guard.log"))"
else
  not_ok "guard starts and logs the startup scan" "$(cat "$root/guard.out" "$root/guard.log" 2>/dev/null)"
fi
check "STARTED line names the guarded entry" log_has "name=$N "
check "startup scan removes a pre-existing empty $N" gone "$w/pre-empty/$N"
q="$(find "$w/pre-full" -maxdepth 1 -name "$N-forbidden-*" -print -quit)"
if gone "$w/pre-full/$N" && [[ -n "$q" && "$(cat "$q/HEAD")" == pre-full ]]; then
  ok "startup scan renames a pre-existing non-empty $N to $N-forbidden-* with contents intact"
else
  not_ok "startup scan quarantines a non-empty $N" "q=$q"
fi
check "empty regular file named $N is removed" gone "$w/files/a/$N"
if gone "$w/files/b/$N" && (( $(count "$w/files/b" "$N-forbidden-*") == 1 )); then ok "non-empty regular file named $N is quarantined"; else not_ok "non-empty file quarantined"; fi
ql="$(find "$w/files/c" -maxdepth 1 -name "$N-forbidden-*" -print -quit)"
if gone "$w/files/c/$N" && [[ -L "$ql" && "$(cat "$root/link-target/data")" == keep ]]; then
  ok "symlink named $N is renamed as a link; its target is untouched"
else
  not_ok "symlink quarantined without following" "ql=$ql"
fi
check "shallow root: direct child $N removed" gone "$root/top/$N"
check "strict root polices inside an excluded directory name" gone "$root/strict/node_modules/pkg/$N"

mkdir "$w/proj/$N"
if ngg_wait_until $((S + 2)) gone "$w/proj/$N"; then ok "empty $N in an existing directory removed in ${NGG_WAITED_MS} ms (inotify)"; else not_ok "empty $N in existing dir removed" "waited ${NGG_WAITED_MS} ms"; fi

mkdir -p "$w/late/a/b"
mkdir "$w/late/a/b/$N"
if ngg_wait_until $((S + 2)) gone "$w/late/a/b/$N"; then
  ok "empty $N in a directory created mid-cycle removed in ${NGG_WAITED_MS} ms (scan interval ${S} s)"
else
  not_ok "empty $N removed within the scan interval" "waited ${NGG_WAITED_MS} ms"
fi

place_full "$w/proj/$N" proj
if ngg_wait_until $((S + 2)) gone "$w/proj/$N"; then
  q="$(find "$w/proj" -maxdepth 1 -name "$N-forbidden-*" -print -quit)"
  if [[ -n "$q" && "$(cat "$q/HEAD" 2>/dev/null)" == proj ]]; then
    ok "non-empty $N renamed to $(basename -- "$q" | cut -c1-$(( ${#N} + 10 )))* in ${NGG_WAITED_MS} ms, contents intact"
  else
    not_ok "non-empty $N renamed with contents intact" "q=$q"
  fi
else
  not_ok "non-empty $N neutralised" "waited ${NGG_WAITED_MS} ms"
fi

regen_ok=1
for i in 1 2 3 4 5 6 7 8; do
  place_full "$w/regen/$N" "regen-$i"
  ngg_wait_until $((S + 2)) gone "$w/regen/$N" || { regen_ok=0; break; }
done
quarantines_settled() { (( $(count "$w/regen" "$N-forbidden-*") <= 3 )); }
ngg_wait_until 3 quarantines_settled
kept="$(for d in "$w/regen/$N"-forbidden-*; do cat "$d/HEAD"; printf ' '; done)"
trashed="$(for d in "$root/trash/"*"-$N-forbidden-"*; do cat "$d/HEAD"; printf ' '; done)"
if (( regen_ok )) && (( $(count "$w/regen" "$N-forbidden-*") == 3 )) && [[ "$kept" == "regen-6 regen-7 regen-8 " ]]; then
  ok "eight regenerations leave 3 quarantines, the newest three ($kept)"
else
  not_ok "eight regenerations leave at most three quarantines" "regen_ok=$regen_ok kept=$kept"
fi
if [[ "$(tr ' ' '\n' <<< "$trashed" | sort | tr '\n' ' ')" == " regen-1 regen-2 regen-3 regen-4 regen-5 " ]] \
    && (( $(wc -l < "$root/trash/manifest.tsv") == 5 )) && (( $(log_count "PRUNED bounded-quarantine") == 5 )); then
  ok "the five pruned quarantines were moved to the trash intact, with 5 manifest rows"
else
  not_ok "pruned quarantines moved to trash" "trashed=$trashed manifest=$(wc -l < "$root/trash/manifest.tsv" 2>/dev/null)"
fi
c="$(log_count "ESCALATION: source '$w/regen'")"
if (( c == 1 )); then ok "back-pressure: one escalation for the regenerating source (threshold 5, cooldown 1 h)"; else not_ok "one escalation" "count=$c"; fi
c="$(log_count "TRASH over limit")"
if (( c == 1 )); then ok "trash growth past trash_alert_bytes raises one alert"; else not_ok "one trash alert" "count=$c"; fi

mkdir -p "$root/deep/a/b/c/d/e/f"
place_full "$root/deep/a/b/c/d/e/f/$N" deep
if ngg_wait_until $((D + 2)) gone "$root/deep/a/b/c/d/e/f/$N"; then ok "deep generator: $N at depth 7 neutralised in ${NGG_WAITED_MS} ms (deep interval ${D} s)"; else not_ok "deep generator neutralised" "waited ${NGG_WAITED_MS} ms"; fi

old_pid="$(cat "$root/state/deep-scan.pid" 2>/dev/null)"
if [[ -n "$old_pid" ]] && kill -9 "$old_pid" 2>/dev/null; then
  if ngg_wait_until $((S + 3)) log_has "WATCHDOG: deep_scan_loop (pid $old_pid) died"; then
    ok "watchdog: kill -9 of the deep-scan loop is logged and the loop restarted in ${NGG_WAITED_MS} ms"
  else
    not_ok "watchdog restart line" "waited ${NGG_WAITED_MS} ms"
  fi
  new_pid_ready() { local p; p="$(cat "$root/state/deep-scan.pid" 2>/dev/null)"; [[ -n "$p" && "$p" != "$old_pid" ]] && kill -0 "$p" 2>/dev/null; }
  check "a new deep-scan loop is running" ngg_wait_until 2 new_pid_ready
  place_full "$root/deep/a/b/c/d/e/f/$N" deep-2
  if ngg_wait_until $((D + 2)) gone "$root/deep/a/b/c/d/e/f/$N"; then ok "deep scanning resumes after the restart"; else not_ok "deep scanning resumes"; fi
else
  not_ok "watchdog: deep-scan loop pid available" "pid=$old_pid"
fi

sleep $((S + 1))
if present "$w/vendor/repo/$N" && [[ "$(cat "$w/vendor/repo/$N/HEAD")" == vendor ]] && present "$w/vendor/empty/$N" \
    && ! log_has "$w/vendor/"; then
  ok "exempt prefix untouched across several scans (empty and non-empty $N)"
else
  not_ok "exempt prefix untouched"
fi
check "excluded directory in a standard root is not policed" present "$w/node_modules/pkg/$N"
check "shallow root: $N below the direct child level is not touched" present "$root/top/sub/$N"
check "a $N outside every configured root is not touched" present "$root/outside/$N"
outside="$(grep -E 'REMOVED|QUARANTINED|PRUNED' "$root/guard.log" | grep -vF "$root/" || true)"
if [[ -z "$outside" ]]; then ok "every action in the log is under the fixture root"; else not_ok "actions confined to the fixture root" "$outside"; fi
failed_lines="$(grep -F 'FAILED' "$root/guard.log" || true)"
if [[ -z "$failed_lines" ]]; then ok "no FAILED line in the whole run (a lost race is logged as ALREADY neutralised, never as a failure)"; else not_ok "no FAILED line" "$failed_lines"; fi

# SIGTERM to the main process alone (not the group): the guard must take its deep-scan loop,
# watchers and inotifywait down with it and die of the signal (wait status 143).
helpers_before="$(pgrep -g "$guard_pid" | grep -vcx "$guard_pid")"
kill -TERM "$guard_pid"
wait "$guard_pid" 2>/dev/null; guard_rc=$?
group_empty() { [[ -z "$(pgrep -g "$guard_pid" 2>/dev/null)" ]]; }
if (( guard_rc == 143 && helpers_before >= 2 )) && ngg_wait_until 3 group_empty && log_has "STOPPED by SIGTERM"; then
  ok "SIGTERM to the main process stops it (status 143) and its $helpers_before helper processes within ${NGG_WAITED_MS} ms"
else
  not_ok "SIGTERM to the main process stops every helper" "rc=$guard_rc helpers_before=$helpers_before left=$(pgrep -g "$guard_pid" -a 2>/dev/null | tr '\n' '|')"
fi
stop_guard

# An inotifywait that exits at once (a vanished directory, or an inotify limit) must not turn the
# guard into a continuous rescan: one cycle per scan interval, and the error logged.
fake="$root/fakebin"
mkdir -p "$fake" "$root/early/ws"
cat > "$fake/inotifywait" <<'EOF'
#!/bin/sh
# Fixture: an inotifywait that fails at once, as it does when a listed directory is gone or an
# inotify limit is reached. Records each invocation.
printf '%s\n' "$$" >> "$FAKE_INOTIFY_LOG"
printf "Couldn't watch %s: No such file or directory\n" "$1" >&2
exit 1
EOF
chmod 755 "$fake/inotifywait"
printf '[guard]\nscan_roots = ["%s"]\nshallow_roots = []\nscan_interval_seconds = 2\nlog_file = "%s"\nlog_tag = "ngg-harness"\nstate_dir = "%s"\ntrash_dir = "%s"\n' \
  "$root/early/ws" "$root/early/guard.log" "$root/early/state" "$root/early/trash" > "$root/early/guard.toml"
: > "$root/early/inotify.calls"
FAKE_INOTIFY_LOG="$root/early/inotify.calls" PATH="$fake:$PATH" setsid bash "$repo/bin/no-git-guard" --config "$root/early/guard.toml" > "$root/early/guard.out" 2>&1 &
early_pid=$!
guard_groups+=("$early_pid")
sleep 5
calls="$(wc -l < "$root/early/inotify.calls")"
if (( calls >= 2 && calls <= 4 )) && grep -q "WATCH $root/early/ws: inotifywait stopped early: Couldn't watch" "$root/early/guard.log"; then
  ok "an inotifywait that exits at once gives $calls cycles in 5 s (interval 2 s), with its error logged, not a busy loop"
else
  not_ok "early inotifywait exit does not busy-loop" "calls=$calls log=$(tail -3 "$root/early/guard.log" 2>/dev/null | tr '\n' '|')"
fi
kill -TERM -- "-$early_pid" 2>/dev/null; wait "$early_pid" 2>/dev/null
guard_groups=()

# One --once run for three properties. (a) A lost race: a fake mv completes the rename and then
# reports failure, as the second of two detection paths sees when the first has already moved the
# entry; the guard must log ALREADY neutralised, not FAILED. (b) A damaged per-parent counter reads
# as 0, and state files are keyed by a hash of the parent path. (c) A nested root starts with a
# CONFIG WARNING in the log, not an error.
real_mv="$(command -v mv)"
mkdir -p "$root/race/fakebin" "$root/race/ws/a" "$root/race/ws/b/$N" "$root/race/ws/c" "$root/race/state"
place_full "$root/race/ws/a/$N" race
# shellcheck disable=SC2016  # the fixture text is literal
printf '#!/bin/sh\n# Fixture: the rename succeeds, then the caller is told it failed.\n"%s" "$@"\nexit 1\n' "$real_mv" > "$root/race/fakebin/mv"
chmod 755 "$root/race/fakebin/mv"
race_key="$(printf '%s' "$(realpath -m "$root/race/ws/b")" | sha256sum | cut -c1-32)"
printf 'not-a-number' > "$root/race/state/count_$race_key"
printf '[guard]\nscan_roots = ["%s", "%s"]\nshallow_roots = []\nlog_file = "%s"\nlog_tag = "ngg-harness"\nstate_dir = "%s"\ntrash_dir = "%s"\n' \
  "$root/race/ws" "$root/race/ws/c" "$root/race/guard.log" "$root/race/state" "$root/race/trash" > "$root/race/guard.toml"
out="$(PATH="$root/race/fakebin:$PATH" timeout 30 bash "$repo/bin/no-git-guard" --config "$root/race/guard.toml" --once 2>&1)"; rc=$?
race_a="$(realpath -m "$root/race/ws/a")/$N"
if (( rc == 0 )) && gone "$root/race/ws/a/$N" && grep -qF "ALREADY neutralised by another pass: $race_a" "$root/race/guard.log" \
    && ! grep -qF FAILED "$root/race/guard.log"; then
  ok "a rename lost to another detection path is logged as ALREADY neutralised, not FAILED"
else
  not_ok "lost race logged as ALREADY neutralised" "rc=$rc $(tr '\n' '|' < "$root/race/guard.log" 2>/dev/null) $out"
fi
if (( rc == 0 )) && gone "$root/race/ws/b/$N" && [[ "$(cat "$root/race/state/count_$race_key" 2>/dev/null)" == 1 && -z "$out" ]]; then
  ok "a damaged counter file reads as 0 (now 1, no shell error), in a state file keyed by the parent path's hash"
else
  not_ok "damaged counter handled" "rc=$rc count=$(cat "$root/race/state/count_$race_key" 2>/dev/null) out=$out"
fi
if grep -qF "CONFIG WARNING: scan_roots entry $(realpath -m "$root/race/ws/c") lies under scan_roots entry" "$root/race/guard.log"; then
  ok "a nested root is accepted with a CONFIG WARNING in the log"
else
  not_ok "nested root warning" "$(tr '\n' '|' < "$root/race/guard.log" 2>/dev/null)"
fi

# --- 4. verifier ------------------------------------------------------------------------------
vcase() { # name -> prints the case folder holding a fresh copy of examples/, bin/ (mode 755) and lib/
  local d="$root/verify/$1"
  mkdir -p "$d"
  cp -r "$repo/examples" "$d/examples"
  cp -r "$repo/bin" "$d/bin" && chmod 755 "$d/bin"/*
  cp -r "$repo/lib" "$d/lib"
  printf '%s' "$d"
}
run_verify() { # case-dir [env...] -> sets vout, vrc
  local d="$1"; shift
  vout="$(env "$@" bash "$repo/bin/no-git-verify" --config "$d/examples/sample.toml" 2>&1)"; vrc=$?
}
expect_verify() { # description case-dir expected-rc required-text [env...]
  local desc="$1" d="$2" want="$3" text="$4"; shift 4
  run_verify "$d" "$@"
  if (( vrc == want )) && grep -qE -- "$text" <<< "$vout"; then ok "$desc"; else not_ok "$desc" "rc=$vrc want=$want; $(tr '\n' '|' <<< "$vout")"; fi
}
edit() { python3 - "$@" <<'PY'
import sys
path, old, new = sys.argv[1:4]
with open(path, encoding="utf-8") as handle:
    text = handle.read()
if old not in text:
    raise SystemExit(f"edit: {old!r} not in {path}")
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text.replace(old, new, 1))
PY
}

d="$(vcase base)"
expect_verify "verifier: sample config -> exit 0, 0 REVERTED" "$d" 0 '0 REVERTED'
check "verifier: a settings file that does not exist is ABSENT and does not fail" grep -q 'ABSENT .*Not-installed tool' <<< "$vout"

d="$(vcase flip)"; edit "$d/examples/settings/vscode-settings.json" '"git.enabled": false' '"git.enabled": true'
expect_verify "verifier: flipping git.enabled -> exit 1 naming the reverted control" "$d" 1 '✗ REVERTED +VS Code git.enabled +.*expected false'

d="$(vcase decoy)"; edit "$d/examples/settings/vscode-settings.json" '"chat.checkpoints.enabled": false,' $'"chat.checkpoints.enabled": false, /* "chat.checkpoints.enabled": true, */\n  "nested": { "a": [1, 2,], },'
expect_verify "verifier: commented-out decoys, comment text in strings and trailing commas are ignored" "$d" 0 '0 REVERTED'

d="$(vcase missing)"; edit "$d/examples/settings/vscode-settings.json" '"chat.checkpoints.enabled": false,' ''
expect_verify "verifier: a removed key -> exit 1 MISSING" "$d" 1 "VS Code chat checkpoints +key 'chat.checkpoints.enabled' MISSING"

d="$(vcase toml)"; edit "$d/examples/settings/codex-config.toml" 'memories = false' 'memories = true'
expect_verify "verifier: TOML value flipped -> exit 1 naming it" "$d" 1 '✗ REVERTED +Codex memories'

d="$(vcase contains)"; edit "$d/examples/settings/claude-settings.json" '"Bash(git:*)", ' ''
expect_verify "verifier: deny entry removed from a list -> exit 1" "$d" 1 "REVERTED +Claude Code Bash git deny +.*does not contain"

d="$(vcase parse)"; edit "$d/examples/settings/gemini-settings.json" '"enabled": false' '"enabled": false,,'
expect_verify "verifier: unparseable settings file -> exit 1 UNPARSEABLE" "$d" 1 'Gemini checkpointing +UNPARSEABLE'

d="$(vcase typed)"; edit "$d/examples/settings/gemini-settings.json" '"enabled": false' '"enabled": 0'
expect_verify "verifier: 0 is not false (type-strict comparison)" "$d" 1 'Gemini checkpointing += 0, expected false'

d="$(vcase onpath)"; edit "$d/examples/sample.toml" 'first_on_path = false' 'first_on_path = true'
expect_verify "verifier: shim not first on PATH -> exit 1" "$d" 1 'REVERTED +git shim first on PATH' PATH=/usr/bin:/bin
expect_verify "verifier: shim first on PATH -> exit 0" "$d" 0 'OK +git shim first on PATH' PATH="$d/bin:/usr/bin:/bin"

d="$(vcase deleg)"
# shellcheck disable=SC2016  # the fixture text is literal
printf '#!/bin/sh\n# Fixture: a shim that would hand off, e.g. exec /usr/bin/git "$@". Never executed.\n: > "$0.ran"\nexit 126\n' > "$d/fake-git"
chmod 755 "$d/fake-git"
edit "$d/examples/sample.toml" 'path = "../bin/git"' 'path = "../fake-git"'
expect_verify "verifier: a delegating shim -> exit 1 no-delegation" "$d" 1 'REVERTED +git shim no-delegation'
check "verifier: the delegating shim was not executed" gone "$d/fake-git.ran"
d="$(vcase deleg2)"
cat > "$d/fake-git" <<'EOF'
#!/bin/sh
: > "$0.ran"
/opt/git/bin/git "$@"
EOF
chmod 755 "$d/fake-git"
edit "$d/examples/sample.toml" 'path = "../bin/git"' 'path = "../fake-git"'
expect_verify "verifier: a shim calling a Git binary by path without exec is also detected, not executed" "$d" 1 'REVERTED +git shim no-delegation'
check "verifier: that shim was not executed either" gone "$d/fake-git.ran"

d="$(vcase hang)"
printf '#!/bin/sh\n# Fixture: a replaced shim that waits, as a prompt or pager would.\nsleep 60\nexit 126\n' > "$d/hang-git"
chmod 755 "$d/hang-git"
edit "$d/examples/sample.toml" 'path = "../bin/git"' 'path = "../hang-git"'
edit "$d/bin/no-git-verify" 'readonly shim_probe_timeout=10' 'readonly shim_probe_timeout=1'   # the case's own copy
vout="$(timeout 30 bash "$d/bin/no-git-verify" --config "$d/examples/sample.toml" 2>&1)"; vrc=$?
if (( vrc == 1 )) && grep -qE 'REVERTED +git shim blocks +.*hung for 1 s' <<< "$vout"; then
  ok "verifier: a shim that hangs is cut off by the probe timeout and reported REVERTED (hung)"
else
  not_ok "verifier: hanging shim is bounded" "rc=$vrc; $(tr '\n' '|' <<< "$vout")"
fi

d="$(vcase unit)"
printf '\n[[verify.unit]]\nname = "ngg-harness-absent-%s.service"\nexpect = "active"\n' "$RANDOM" >> "$d/examples/sample.toml"
expect_verify "verifier: required unit not active -> exit 1 naming it" "$d" 1 'REVERTED +ngg-harness-absent-[0-9]+\.service'
edit "$d/examples/sample.toml" 'expect = "active"' $'expect = "active"\nrequired = false'
expect_verify "verifier: optional unit not active -> UNVERIFIED, exit 0" "$d" 0 'UNVERIFIED +ngg-harness-absent'

d="$(vcase absent)"; mkdir -p "$d/examples/settings/$N"
expect_verify "verifier: live $N under an absent-check root -> exit 1" "$d" 1 'REVERTED +No guarded entry in examples'

d="$(vcase logfile)"; edit "$d/examples/sample.toml" $'[verify]\nlog_file = ""' $'[verify]\nlog_file = "verify.log"'
run_verify "$d"
if (( vrc == 0 )) && grep -q '10 in force' "$d/examples/verify.log"; then ok "verifier: report appended to the configured log file"; else not_ok "verifier log file" "rc=$vrc"; fi

out="$(bash "$repo/bin/no-git-verify" --config "$root/verify/none.toml" 2>&1)"; rc=$?
if (( rc == 2 )) && [[ "$out" == *"config error"*"file not found"* ]]; then ok "verifier: missing config -> exit 2"; else not_ok "verifier: missing config" "rc=$rc out=$out"; fi
d="$(vcase badkey)"; printf '\n[[verify.setting]]\nname = "x"\nformat = "yaml"\npath = "x"\nkey = "x"\nexpect = false\n' >> "$d/examples/sample.toml"
run_verify "$d"
if (( vrc == 2 )) && [[ "$vout" == *"format must be toml, json or jsonc"* ]]; then ok "verifier: invalid setting row -> exit 2"; else not_ok "verifier: invalid setting row" "rc=$vrc out=$vout"; fi

# --- 5. command shim (run from a copy with the execute bit, so an archive without modes works) --
mkdir -p "$root/shim"
cp "$repo/bin/git" "$root/shim/git" && chmod 755 "$root/shim/git"
shim="$root/shim/git"
for probe in --version version; do
  out="$("$shim" "$probe" 2>&1)"; rc=$?
  if (( rc == 0 )) && [[ "$out" == "git version "* ]]; then ok "shim: '$probe' answers the synthetic version (exit 0)"; else not_ok "shim: '$probe'" "rc=$rc out=$out"; fi
done
shim_cwd="$root/shim-cwd-$RANDOM$RANDOM"
mkdir -p "$shim_cwd"
since="$(date '+%Y-%m-%d %H:%M:%S')"
blocked=0 cases=0
for argv in "" "status" "log -1" "--version extra" "version --build-options" "-C . status" "--help" "rev-parse --is-inside-work-tree" "VERSION" "--Version"; do
  cases=$((cases + 1))
  # shellcheck disable=SC2086  # word splitting builds the argument vector
  err="$(cd "$shim_cwd" && "$shim" $argv 2>&1 >/dev/null)"; rc=$?
  if (( rc == 126 )) && [[ "$err" == BLOCKED:* ]]; then blocked=$((blocked + 1)); else printf '#   shim argv [%s] rc=%s\n' "$argv" "$rc"; fi
done
if (( blocked == cases )); then ok "shim: all $cases non-probe argument forms exit 126 with BLOCKED on stderr"; else not_ok "shim blocks every non-probe form" "$blocked/$cases"; fi
if command -v journalctl >/dev/null 2>&1 && journalctl -n 0 >/dev/null 2>&1; then
  journal_lines() { journalctl -t no-git-command --since "$since" -o cat 2>/dev/null | grep -cF "cwd=$shim_cwd"; }
  logged_all() { (( $(journal_lines) >= cases )); }
  if ngg_wait_until 10 logged_all; then ok "shim: every blocked call is logged to the journal ($(journal_lines) lines, tag no-git-command)"; else not_ok "shim logs every blocked call" "found $(journal_lines) of $cases"; fi
else
  skip "shim: blocked calls are logged to the journal" "journal not readable"
fi
pattern="$(bash "$repo/bin/no-git-verify" --print-delegation-pattern)"
if [[ -n "$pattern" ]] && ! grep -qE -- "$pattern" "$repo/bin/git"; then
  ok "shim: the shim text holds no delegation path (the verifier's own pattern, via --print-delegation-pattern)"
else
  not_ok "shim: no delegation path" "pattern=$pattern"
fi

# --- 6. install and units ---------------------------------------------------------------------
inst="$root/install"
out="$(bash "$repo/install.sh" --prefix "$inst/usr" --sysconfdir "$inst/etc" --unitdir "$inst/units" 2>&1)"; rc=$?
expected=(usr/lib/no-git-guard/bin/no-git-guard usr/lib/no-git-guard/bin/no-git-verify usr/lib/no-git-guard/lib/ngg_config.py
  usr/lib/no-git-guard/lib/jsonc.py usr/sbin/no-git-guard usr/sbin/no-git-verify usr/bin/git usr/share/doc/no-git-guard/README.md
  etc/no-git-guard/no-git-guard.toml units/no-git-guard.service units/no-git-verify.service units/no-git-verify.timer)
missing=""
for f in "${expected[@]}"; do [[ -e "$inst/$f" ]] || missing+=" $f"; done
if (( rc == 0 )) && [[ -z "$missing" ]]; then ok "install.sh into a temporary prefix installs all ${#expected[@]} files"; else not_ok "install.sh" "rc=$rc missing=$missing $out"; fi
units=("$inst/units/no-git-guard.service" "$inst/units/no-git-verify.service" "$inst/units/no-git-verify.timer")
if [[ -f "${units[0]}" && -f "${units[1]}" && -f "${units[2]}" ]] && ! grep -q '@' "${units[@]}"; then
  ok "three units rendered with no unresolved placeholders"
else
  not_ok "units rendered"
fi
docs_ok=0
(( $(cat "${units[@]}" 2>/dev/null | grep -c '^Documentation=file:') == 3 )) && docs_ok=1
while IFS= read -r line; do
  [[ -e "${line#Documentation=file:}" ]] || { docs_ok=0; printf '#   missing %s\n' "$line"; }
done < <(grep -h '^Documentation=file:' "${units[@]}" 2>/dev/null)
if (( docs_ok )); then ok "every Documentation= path in the rendered units exists"; else not_ok "Documentation= paths exist"; fi
if command -v systemd-analyze >/dev/null 2>&1; then
  out="$(systemd-analyze verify "${units[@]}" 2>&1)"; rc=$?
  if (( rc == 0 )); then ok "systemd-analyze verify accepts the rendered units"; else not_ok "systemd-analyze verify" "$out"; fi
else
  skip "systemd-analyze verify accepts the rendered units" "systemd-analyze not installed"
fi
mkdir -p "$root/once/ws/x/$N"
printf '[guard]\nscan_roots = ["%s"]\nshallow_roots = []\nlog_file = ""\nlog_tag = "ngg-harness"\nstate_dir = "%s"\ntrash_dir = "%s"\n' \
  "$root/once/ws" "$root/once/state" "$root/once/trash" > "$root/once/guard.toml"
out="$("$inst/usr/sbin/no-git-guard" --config "$root/once/guard.toml" --once 2>&1)"; rc=$?
if (( rc == 0 )) && gone "$root/once/ws/x/$N"; then ok "installed guard (via sbin link) runs a --once scan"; else not_ok "installed guard --once" "rc=$rc $out"; fi
mkdir -p "$root/install2/usr/bin"
printf '#!/bin/sh\necho "a different git"\n' > "$root/install2/usr/bin/git"
before="$(sha256sum < "$root/install2/usr/bin/git")"
out="$(bash "$repo/install.sh" --prefix "$root/install2/usr" --sysconfdir "$root/install2/etc" --unitdir "$root/install2/units" 2>&1)"; rc=$?
if (( rc == 2 )) && [[ "$before" == "$(sha256sum < "$root/install2/usr/bin/git")" ]]; then ok "install.sh refuses to replace a different existing bin/git"; else not_ok "install.sh shim refusal" "rc=$rc $out"; fi
odd="$root/odd & dir|x"
out="$(bash "$repo/install.sh" --prefix "$odd/usr" --sysconfdir "$odd/etc" --unitdir "$odd/units" 2>&1)"; rc=$?
if (( rc == 0 )) && grep -qF "ExecStart=$odd/usr/lib/no-git-guard/bin/no-git-guard --config $odd/etc/no-git-guard/no-git-guard.toml" "$odd/units/no-git-guard.service"; then
  ok "install.sh renders a prefix containing '&' and '|' literally into the units"
else
  not_ok "install.sh with '&' and '|' in the prefix" "rc=$rc $(grep ExecStart "$odd/units/no-git-guard.service" 2>/dev/null) $out"
fi

# --- 7. static checks and module unit tests ---------------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
  out="$(cd "$repo" && shellcheck -x bin/no-git-guard bin/no-git-verify bin/git install.sh tests/lib.sh tests/run.sh tests/service-check.sh 2>&1)"; rc=$?
  if (( rc == 0 )); then ok "shellcheck $(shellcheck --version | sed -n 's/^version: //p'): no findings in 7 scripts"; else not_ok "shellcheck" "$(tr '\n' '|' <<< "$out")"; fi
else
  skip "shellcheck reports no findings" "shellcheck not installed"
fi
out="$(cd "$repo" && python3 -B -m unittest discover -s tests -p 'test_*.py' 2>&1)"; rc=$?
ran="$(grep -oE 'Ran [0-9]+ tests?' <<< "$out")"
if (( rc == 0 )); then ok "python unit tests: $ran, OK"; else not_ok "python unit tests" "$(tr '\n' '|' <<< "$out")"; fi

printf '1..%d\n# %d passed, %d failed; fixtures kept in %s\n' "$tests" "$((tests - failed))" "$failed" "$root"
(( failed == 0 ))
