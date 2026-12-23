# shellcheck shell=bash
# Shared by tests/run.sh and tests/service-check.sh. Sourcing this file writes nothing.
#
# The protection check runs before a test creates anything. A run whose guarded name resolves to
# ".git" is refused on a protected host — one whose hostname matches [harness] protected_hosts or
# on which a [harness] protected_units unit is active — so a forgotten GUARD_NAME override cannot
# create .git fixtures on a machine that prohibits them.

ngg_repo="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd)"
NGG_NAME=""

# The config that holds the protected-host list: $NGG_CONFIG, else the installed config, else the
# repository template.
ngg_protection_config() {
  if [[ -n "${NGG_CONFIG:-}" ]]; then
    printf '%s' "$NGG_CONFIG"
  elif [[ -r /etc/no-git-guard/no-git-guard.toml ]]; then
    printf '%s' /etc/no-git-guard/no-git-guard.toml
  else
    printf '%s' "${ngg_repo}/etc/no-git-guard.toml"
  fi
}

# Returns 0 when the run may proceed, 3 when it is refused, 2 on a configuration error.
# Sets NGG_NAME to the resolved guarded name.
ngg_protection_check() {
  local cfg records key value host pattern unit
  local -a hosts=() units=()
  cfg="$(ngg_protection_config)"
  records="$(python3 -B "${ngg_repo}/lib/ngg_config.py" harness "$cfg")" || return 2
  while IFS=$'\t' read -r key value; do
    case "$key" in
      name) NGG_NAME="$value" ;;
      protected_host) hosts+=("$value") ;;
      protected_unit) units+=("$value") ;;
    esac
  done <<< "$records"
  [[ -n "$NGG_NAME" ]] || return 2
  [[ "$NGG_NAME" == ".git" ]] || return 0

  host="$(uname -n)"
  for pattern in "${hosts[@]}"; do
    # shellcheck disable=SC2053  # the pattern is a deliberate glob
    if [[ "${host,,}" == ${pattern,,} ]]; then
      printf 'REFUSED: guarded name is .git and host %s matches protected host pattern %s (%s). Set GUARD_NAME to a substitute such as .vcs-sentinel.\n' "$host" "$pattern" "$cfg" >&2
      return 3
    fi
  done
  if command -v systemctl >/dev/null 2>&1; then
    for unit in "${units[@]}"; do
      if systemctl is-active --quiet "$unit" 2>/dev/null; then
        printf 'REFUSED: guarded name is .git and protected unit %s is active on this host (%s). Set GUARD_NAME to a substitute such as .vcs-sentinel.\n' "$unit" "$cfg" >&2
        return 3
      fi
    done
  fi
  return 0
}

# Prepare an empty fixture root: $NGG_TEST_ROOT if set (it must exist and be empty), else a new
# temporary directory. Prints the absolute path.
ngg_fixture_root() {
  local root
  if [[ -n "${NGG_TEST_ROOT:-}" ]]; then
    root="$(readlink -f -- "$NGG_TEST_ROOT")" || return 2
    [[ -d "$root" ]] || { printf 'fixture root is not a directory: %s\n' "$NGG_TEST_ROOT" >&2; return 2; }
    if [[ -n "$(find "$root" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
      printf 'fixture root is not empty: %s\n' "$root" >&2
      return 2
    fi
  else
    root="$(mktemp -d "${TMPDIR:-/tmp}/no-git-guard-test.XXXXXX")" || return 2
  fi
  case "$root" in
    *\"*|*\\*) printf 'fixture root must not contain quotes or backslashes: %s\n' "$root" >&2; return 2 ;;
  esac
  printf '%s' "$root"
}

# Poll until the command succeeds or the timeout (seconds, decimal allowed) passes.
# Sets NGG_WAITED_MS to the elapsed time.
# shellcheck disable=SC2034  # NGG_WAITED_MS is read by the sourcing scripts
ngg_wait_until() {
  local limit_ms start now
  limit_ms="$(awk -v s="$1" 'BEGIN { printf "%d", s * 1000 }')"
  shift
  start="$(date '+%s%3N')"
  while true; do
    if "$@"; then
      NGG_WAITED_MS=$(( $(date '+%s%3N') - start ))
      return 0
    fi
    now="$(date '+%s%3N')"
    if (( now - start >= limit_ms )); then
      NGG_WAITED_MS=$(( now - start ))
      return 1
    fi
    sleep 0.05
  done
}
