#!/usr/bin/env bash
# tests/service-check.sh — install into a temporary prefix and run the guard as a transient systemd
# service: start-up scan in the journal, neutralisation, watchdog restart after kill -9 of the
# deep-scan loop, service-manager restart after kill -9 of the main process, verifier against the
# running unit, clean stop. Requires root and systemd. Output is TAP.
#
# Usage: tests/service-check.sh [--unit NAME]
#   --unit NAME   transient unit name (default no-git-guard-check-<pid>); ".service" is appended
# Environment: GUARD_NAME, NGG_CONFIG and NGG_TEST_ROOT as for tests/run.sh.
#
# The unit watches only directories under the fixture root. It runs with the shipped unit's
# [Service] settings except ExecStart (pointed at the fixture config), PrivateTmp (the fixture
# root may be under /tmp, which a private /tmp would hide) and SyslogIdentifier (set to the test
# unit's name so its lines stay apart from a live guard's). It is stopped on exit.
#
# Exit status: 0 all passed, 1 a check failed, 2 setup error, 3 refused by the protection check.
# Shell options as in tests/run.sh: `set -u` and `pipefail` (a failed journalctl must not read as
# "no lines"), no `set -e` because each check reports its own result.

set -u -o pipefail

# shellcheck source=tests/lib.sh
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/lib.sh"
repo="$ngg_repo"

unit="no-git-guard-check-$$"
while (( $# > 0 )); do
  case "$1" in
    --unit) (( $# >= 2 )) || { printf -- '--unit needs a name\n' >&2; exit 2; }; unit="$2"; shift 2 ;;
    *) printf 'usage: tests/service-check.sh [--unit NAME]\n' >&2; exit 2 ;;
  esac
done
[[ "$unit" =~ ^[A-Za-z0-9_.@-]+$ ]] || { printf 'invalid unit name: %s\n' "$unit" >&2; exit 2; }
unit="${unit%.service}.service"

ngg_protection_check
protection=$?
(( protection == 0 )) || exit "$protection"

(( EUID == 0 )) || { printf 'service check needs root (systemd-run system unit)\n' >&2; exit 2; }
for cmd in systemd-run systemctl journalctl python3 inotifywait; do
  command -v "$cmd" >/dev/null 2>&1 || { printf 'missing required command: %s\n' "$cmd" >&2; exit 2; }
done
if systemctl is-active --quiet "$unit" 2>/dev/null; then
  printf 'unit %s is already active; choose another --unit\n' "$unit" >&2
  exit 2
fi

root="$(ngg_fixture_root)" || exit 2
N="$NGG_NAME"
export GUARD_NAME="$N"
S=5
D=1

tests=0 failed=0
ok() { tests=$((tests + 1)); printf 'ok %d - %s\n' "$tests" "$1"; }
not_ok() { tests=$((tests + 1)); failed=$((failed + 1)); printf 'not ok %d - %s\n#   %s\n' "$tests" "$1" "${2:-}"; }
gone() { [[ ! -e "$1" && ! -L "$1" ]]; }
since="$(date '+%Y-%m-%d %H:%M:%S')"
journal() { journalctl -u "$unit" --since "$since" -o cat --no-pager 2>/dev/null; }
journal_has() { journal | grep -qF -- "$1"; }
journal_count() { journal | grep -cF -- "$1"; }
prop() { systemctl show -p "$1" --value "$unit" 2>/dev/null; }

printf '# fixture root %s, unit %s, guarded name %s\n' "$root" "$unit" "$N"

prefix="$root/prefix"
out="$(bash "$repo/install.sh" --prefix "$prefix/usr" --sysconfdir "$prefix/etc" --unitdir "$prefix/units" 2>&1)"; rc=$?
if (( rc == 0 )); then ok "install.sh into ${prefix}"; else not_ok "install.sh" "$out"; exit 1; fi

mkdir -p "$root/watch/proj" "$root/deep" "$root/stage"
cfg="$root/service.toml"
cat > "$cfg" <<EOF
[guard]
name = "$N"
scan_interval_seconds = $S
deep_scan_interval_seconds = $D
log_file = "$root/guard.log"
log_tag = "${unit%.service}"
alert_tag = "${unit%.service}-alert"
state_dir = "$root/state"
trash_dir = "$root/trash"
shallow_roots = []
scan_roots = ["$root/watch"]
deep_generator_roots = ["$root/deep"]

[harness]
protected_hosts = []
protected_units = []

[verify]
log_file = ""
alert_tag = "${unit%.service}-alert"

[[verify.unit]]
name = "$unit"
expect = "active"
EOF

# The shipped unit's [Service] settings become -p properties, minus the two named above.
props=()
while IFS= read -r line; do
  case "$line" in
    ExecStart=*|PrivateTmp=*|"#"*|"") ;;
    SyslogIdentifier=*) props+=(-p "SyslogIdentifier=${unit%.service}") ;;
    *=*) props+=(-p "$line") ;;
  esac
done < <(sed -n '/^\[Service\]/,/^\[/{/^\[/d;p}' "$prefix/units/no-git-guard.service")

stop_unit() {
  systemctl stop "$unit" 2>/dev/null
  systemctl reset-failed "$unit" 2>/dev/null
}
trap stop_unit EXIT

out="$(systemd-run --unit "$unit" --description "no-git-guard service check" "${props[@]}" \
  "$prefix/usr/sbin/no-git-guard" --config "$cfg" 2>&1)"; rc=$?
if (( rc == 0 )); then ok "systemd-run starts ${unit} with $(( ${#props[@]} / 2 )) shipped properties ($(printf '%s ' "${props[@]}" | sed 's/-p //g'))"; else not_ok "systemd-run" "$out"; exit 1; fi

if ngg_wait_until 15 journal_has "STARTUP-SCAN complete"; then
  ok "journalctl -u ${unit} shows the startup scan line: $(journal | grep -m1 -o 'STARTUP-SCAN complete.*')"
else
  not_ok "journal shows the startup scan line" "$(journal | tail -5)"
fi

mkdir "$root/watch/proj/$N"
if ngg_wait_until $((S + 2)) gone "$root/watch/proj/$N" && ngg_wait_until 3 journal_has "REMOVED empty forbidden directory: $root/watch/proj/$N"; then
  ok "the service neutralises an empty ${N} and logs it to the journal"
else
  not_ok "service neutralises ${N}"
fi

deep_pid="$(cat "$root/state/deep-scan.pid" 2>/dev/null)"
cgroup="$(prop ControlGroup)"
if [[ -n "$deep_pid" && -n "$cgroup" ]] && grep -qF "$cgroup" "/proc/$deep_pid/cgroup" 2>/dev/null; then
  kill -9 "$deep_pid"
  if ngg_wait_until $((S + 5)) journal_has "WATCHDOG: deep_scan_loop (pid ${deep_pid}) died"; then
    ok "kill -9 of the deep-scan loop (pid ${deep_pid}) -> watchdog restart line in the journal after ${NGG_WAITED_MS} ms"
  else
    not_ok "watchdog restart line" "$(journal | tail -5)"
  fi
  mkdir -p "$root/deep/a/b/c/d/e/f" "$root/stage/x"
  printf 'x' > "$root/stage/x/HEAD"
  mv -T "$root/stage/x" "$root/deep/a/b/c/d/e/f/$N"
  if ngg_wait_until $((D + 3)) gone "$root/deep/a/b/c/d/e/f/$N"; then ok "deep scanning works after the watchdog restart"; else not_ok "deep scanning after restart"; fi
else
  not_ok "deep-scan loop pid found inside the unit's cgroup" "pid=${deep_pid} cgroup=${cgroup}"
fi

main_pid="$(prop MainPID)"
restarts_before="$(prop NRestarts)"
kill -9 "$main_pid" 2>/dev/null
restarted() { local p; p="$(prop MainPID)"; [[ "$p" != "0" && "$p" != "$main_pid" && "$(prop NRestarts)" -gt "$restarts_before" ]]; }
rescanned() { (( $(journal_count "STARTUP-SCAN complete") >= 2 )); }
if ngg_wait_until 15 restarted && ngg_wait_until 15 rescanned; then
  ok "kill -9 of the main process (pid ${main_pid}) -> systemd restarts it (NRestarts $(prop NRestarts), new pid $(prop MainPID)) and it rescans"
else
  not_ok "service-manager restart" "MainPID=$(prop MainPID) NRestarts=$(prop NRestarts)"
fi

out="$("$prefix/usr/sbin/no-git-verify" --config "$cfg" 2>&1)"; rc=$?
if (( rc == 0 )) && grep -q "OK .*${unit}" <<< "$out"; then ok "installed verifier: unit in force -> exit 0"; else not_ok "verifier while running" "rc=$rc $out"; fi

systemctl stop "$unit"; rc=$?
state="$(systemctl is-active "$unit" 2>/dev/null)"
if (( rc == 0 )) && [[ "$state" != "active" ]]; then ok "systemctl stop ${unit} -> ${state:-inactive}"; else not_ok "unit stops" "rc=$rc state=$state"; fi
left="$(pgrep -f -- "--config $cfg" || true)"
if [[ -z "$left" ]]; then ok "no guard process is left after the stop"; else not_ok "no processes left" "$left"; fi

out="$("$prefix/usr/sbin/no-git-verify" --config "$cfg" 2>&1)"; rc=$?
if (( rc == 1 )) && grep -q "REVERTED .*${unit}" <<< "$out"; then ok "installed verifier: stopped unit -> exit 1 naming ${unit}"; else not_ok "verifier after stop" "rc=$rc $out"; fi

printf '1..%d\n# %d passed, %d failed; fixtures kept in %s\n' "$tests" "$((tests - failed))" "$failed" "$root"
(( failed == 0 ))
