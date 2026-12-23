# no-git-guard

Keep a Linux machine free of `.git` repository metadata even when AI tools create it without ever running `git`. Three layers: a blocking command shim, a filesystem guard daemon with bounded, reversible quarantine, and a timer-driven verifier that checks every control is still switched on.

Author: Craig Harris. Built to run the author's own Linux workstation, where Git is not used and file history is kept by other means.

Yes, this is a guard against Git, published on GitHub. The irony is noted and the boundary is kept. The repository at `https://github.com/chrpeq/no-git-guard` is a discovery mirror, maintained through the hosting website's upload page and never by a Git client on the author's machine. The companion page `https://rpeq.com.au/ai-system/no-git-guard` carries the downloadable archive that the mirror copies. The published default guarded name is `.git`, exactly what a visitor's machine needs. The author's machine cannot hold a `.git` even as a test fixture, so every recorded test run there used the substitute name `GUARD_NAME=.vcs-sentinel`; the programs treat the two names identically.

## The problem

On the author's machine Git is prohibited outright: no command, no `.git` directory, no Git-backed checkpoint or undo feature in any tool. Written instructions to AI agents were explicit, and they were not enough, because the tools create repository metadata internally:

- An AI coding extension, opened with the filesystem root as its workspace, created an empty `/.git` through an internal repository-initialisation path.
- A terminal coding agent most likely created an empty `.git` inside a project folder. It appeared 85 ms after one of the agent's internal tool calls began and no shell command created it. That attribution is a high-confidence inference; the audit configuration of the time did not record the creating process.
- A coding agent's memory feature embeds a Git library (gix) and never calls the `git` command. It regenerated its repository after every quarantine, and because quarantine was unbounded the copies accumulated to 54.79 GB over 11 days. One setting (`features.memories = false`) ended it; suppressing the output never did.

Controls also disappeared without anyone noticing. Three were lost silently: an audit rule set was deleted, a tool-side init guard was wiped by an extension update, and a checkpointing key was overwritten by a config rewrite. Nothing noticed until a backup broke.

So the design treats every control as something that will be lost, and checks for that.

## What is different

Common approaches are command-centric or blunt: a `git` wrapper that refuses to run, `chattr +i` on directories, an AppArmor or SELinux denial, a pre-commit style hook. This project differs in three ways, each traced to one of the incidents above:

1. **The command shim is deterrence and an audit trail, not containment.** Git linked into a binary (gix, libgit2) never calls the command. The shim blocks and logs casual and scripted use. The filesystem guard does the containment.
2. **Containment is bounded and reversible.** An empty `.git` is removed. Anything else is renamed beside its source, so it stops acting as a repository at once without losing its contents. Only the newest three quarantines are kept per directory. Older ones are moved to a trash directory, never deleted, and an alert fires when the trash grows past a limit. The same regenerating source can no longer fill a disk without anyone seeing it.
3. **Controls are verified in effective state.** The verifier parses each tool's settings file (TOML, or JSON with comments) and compares the effective value. Grepping for a key would pass a commented-out line or a key with the wrong value. It also checks the units and the shim, and exits 1 naming the control that reverted.

Trade-offs, stated plainly: the guard acts after the fact, with up to one scan interval of latency for a directory that appeared mid-cycle. It needs root to police other users' trees. The shim's block is total, so tools that shell out to `git` for legitimate work break (see Limitations).

## How it works

```
  git ...            ->  bin/git (shim)       exit 126 + journal line; only `git --version` / `git version` answered
  tool writes .git   ->  bin/no-git-guard     scan every 60 s, inotify between scans, 3 s loop for deep generators
                                              empty -> removed   non-empty/link -> <name>-forbidden-<stamp>-<ns>-<pid>-<rand>
                                              > 3 per parent -> oldest moved to trash_dir (+ manifest.tsv)
  every 6 h + boot   ->  bin/no-git-verify    settings parsed for effective values, units active, shim blocking
                                              exit 1 + alert naming each REVERTED control
```

- `bin/no-git-guard` (Bash) is the daemon. Each cycle runs a full pruned `find` over the scan roots, then arms `inotifywait` on every directory up to `watch_depth` for one scan interval. Rebuilding the watch set every cycle is what bounds the latency for directories created mid-cycle. A background loop scans configured deep-generator roots every `deep_scan_interval_seconds`, for tools that write repositories below the watch depth. A watchdog in the main loop restarts that loop if it dies, because `Restart=always` only covers the main process. Per-source back-pressure throttles alerts, never neutralisation: every occurrence is neutralised, and a regenerating source produces one escalation per cooldown. Each cycle is held to one scan interval: if `inotifywait` exits early (a directory vanished between `find` and the watch set-up, or an inotify limit was reached) its message is logged once and the guard waits out the remainder rather than rescanning at once. On `SIGTERM`, `SIGINT` or `SIGHUP` the guard stops the deep loop, the watchers and their `inotifywait` processes, then dies of the same signal, so `kill <pid>` from a shell is as clean as `systemctl stop`. A lost race between two detection paths is logged as `ALREADY neutralised`, not as a failure.
- `bin/no-git-verify` (Bash) checks each control and reports `OK`, `REVERTED`, `UNVERIFIED` (value right, effect unproven) or `ABSENT` (tool not installed). It checks a shim's text for a delegation path before it runs the shim at all, so a replaced shim that hands off to Git is reported without being executed; that check is a text heuristic (a path ending in `bin/git`, `exec … git`, `command git`, `git "$@"`), printed by `--print-delegation-pattern`, and the test harness reads it from there. The shim is then probed under `timeout` with the word `no-git-verify-probe`; a shim that hangs is `REVERTED`, and the probe word in the journal keeps the verifier's own calls out of a count of blocked calls.
- `bin/git` is the shim, in POSIX `sh` because it runs on every attempted Git call. It reads no configuration on purpose: a control that a file edit can switch off is the kind this project exists to stop losing. It logs the subcommand word only, never the full arguments, because those can carry credentials in URLs.
- `lib/ngg_config.py` loads and validates the one TOML config and passes values to the Bash programs as tab-separated records, so no configuration value is evaluated as shell code. Unknown keys are errors, because a mistyped key that is silently ignored is a control that looks configured but is not. Every table is validated at load, including the `[verify]` rows the guard never uses, so the guard refuses to start (exit 2) on a file the verifier could not run from. A root listed twice is rejected. A root nested inside another full-scan root is accepted with a `CONFIG WARNING` line at start, because that tree is then covered by two detection paths and the second one to act logs `ALREADY neutralised`; a strict or deep root inside an `exclude_dirs` name of its scan root is the intended layout and is not reported.
- `lib/jsonc.py` is a self-contained JSON-with-comments reader, shared unchanged (same file hash) with the author's `ai-ctx` project at `https://github.com/chrpeq/ai-ctx`.

## Install and run

Requirements: Linux with a native filesystem, Bash 5, Python 3.11 or later (`tomllib` is in the standard library from 3.11; on 3.10 or older `lib/ngg_config.py` stops at `import tomllib` with `ModuleNotFoundError`, and the Bash programs exit 2), inotify-tools (`inotifywait`), GNU findutils and coreutils (`timeout`, `sha256sum`, `realpath`, `du`, `stat`), procps (`pgrep`), util-linux (`logger`), and systemd for the units. The tests also need `setsid` (util-linux) and `awk`. The guard checks for its commands at start and exits 2 naming the first one missing. Root is needed to install into system locations and to police other users' trees. No package-manager dependency and no lockfile: Python uses the standard library only.

Get the code as an archive from the companion page, or as the archive download of the GitHub repository. Nothing in the install needs a Git client. Files uploaded through the hosting website's web page may arrive without the execute bit, so run the scripts through the interpreter rather than relying on the mode (the installer sets mode 0755 on everything it installs, so the installed programs are unaffected). From the unpacked folder:

```sh
sudo bash install.sh                    # /usr/local/lib/no-git-guard, /usr/local/bin/git, /etc/no-git-guard/, /etc/systemd/system/
sudoedit /etc/no-git-guard/no-git-guard.toml
sudo systemctl daemon-reload
sudo systemctl enable --now no-git-guard.service no-git-verify.timer
sudo /usr/local/sbin/no-git-verify      # exit 0 when every configured control is in force
journalctl -u no-git-guard.service      # STARTED and STARTUP-SCAN lines, then every action
journalctl -t no-git-command --since today -o cat | grep -vc 'subcommand=no-git-verify-probe'   # blocked git calls today, without the verifier's own probes
```

`bash install.sh --prefix DIR --sysconfdir DIR --unitdir DIR` installs anywhere. It never overwrites an existing config, it refuses to replace a `bin/git` that is not this shim unless given `--replace-shim`, and it does not run `systemctl` itself. `/usr/local/bin` must come before `/usr/bin` on `PATH` for the shim to take effect. That is the default on Debian-family systems.

To act on one event by hand: read `journalctl -u no-git-guard.service` for the path and time, match the time against the tools that were running, and disable the responsible feature at its source. Source-disablement is the real fix. Quarantine is containment for generators that have no off-switch. Inspect a quarantine without Git before you empty the trash.

## Configuration

One file, `/etc/no-git-guard/no-git-guard.toml` (template: [`etc/no-git-guard.toml`](etc/no-git-guard.toml)), configures all three programs. Relative paths resolve against the file's folder. `~` is the home directory of the user running the program, which is root under the shipped units. The guarded entry name comes from the environment variable `GUARD_NAME` if set, else `guard.name`, else **`.git`, the published default**. The shim reads nothing. Every key is listed below with its default; a key not listed is rejected.

**Table-1 Command-line options and environment variables**

| Where | Name | Default | Meaning |
|---|---|---|---|
| `no-git-guard`, `no-git-verify` | `--config FILE` | `$NO_GIT_GUARD_CONFIG`, else `/etc/no-git-guard/no-git-guard.toml` | the one configuration file; the shipped units pass the installed path |
| `no-git-guard` | `--once` | off | one full scan of every root, including deep-generator roots, then exit 0 |
| `tests/run.sh` | `--preflight-only` | off | run only the `.git` protection check and exit |
| `tests/service-check.sh` | `--unit NAME` | required | name of the transient systemd unit the check creates and removes |
| environment, all programs | `GUARD_NAME` | unset (falls back to `guard.name`) | guarded entry name; one path component of `[A-Za-z0-9._-]` |
| environment, both test scripts | `NGG_CONFIG` | unset (the installed config, else the template) | config whose `[harness]` tables drive the protection check |
| environment, both test scripts | `NGG_TEST_ROOT` | unset (a fresh temporary directory) | fixture root; it must exist and be empty, and it is left in place for inspection |

**Table-2 `[guard]` keys**

| Key | Default | Meaning |
|---|---|---|
| `name` | `".git"` | guarded entry name (one path component) |
| `scan_interval_seconds` | `60` | full scan cadence; also the worst-case latency for a directory created mid-cycle |
| `deep_scan_interval_seconds` | `3` | cadence of the deep-generator loop |
| `watch_depth` | `3` | inotify watch depth below each scan and strict root |
| `max_quarantine_per_dir` | `3` | quarantines kept per parent directory |
| `escalation_threshold` | `10` | neutralisations of one parent before an escalation |
| `escalation_cooldown_seconds` | `3600` | minimum gap between escalations or trash alerts |
| `trash_dir` | `"/var/lib/no-git-guard/trash"` | where pruned quarantines are moved, with `manifest.tsv` (time, source, destination; paths shell-quoted with `printf %q`) |
| `trash_alert_bytes` | `1073741824` | alert when the trash exceeds this size; `0` disables |
| `log_file` | `"/var/log/no-git-guard.log"` | plain-text log beside the journal; `""` = journal only |
| `log_tag`, `alert_tag` | `"no-git-guard"`, `"no-git-verify"` | journal tags for actions (outside systemd; under the shipped unit, action lines go to the unit's journal stream with `SyslogIdentifier=no-git-guard`) and for alerts |
| `state_dir` | `"/run/no-git-guard"` | back-pressure counters and the deep-loop pid |
| `shallow_roots` | `["/"]` | checked at direct-child depth only (`/` covers `/.git`) |
| `scan_roots` | `[]` | scanned in full, pruning `exclude_dirs` (template: `/home`, `/srv`, `~`) |
| `strict_roots` | `[]` | scanned in full without pruning, for stores inside an excluded name |
| `deep_generator_roots` | `[]` | scanned every `deep_scan_interval_seconds` |
| `exempt_prefixes` | `[]` | real repositories a tool needs (template: Cargo git checkouts, oh-my-zsh) |
| `exclude_dirs` | `[]` | directory names pruned from scan roots (template: dependency, build, cache trees) |

A root listed twice is rejected with exit 2. A scan, strict, deep or shallow root inside another scan, strict or deep root starts with a `CONFIG WARNING` line in the log, because that tree is watched twice (for a user whose home is under `/home`, the template's `~` is such a case). A strict or deep root inside an `exclude_dirs` name of its scan root, as the template's `~/.codex/memories` sits inside the excluded `.codex` under `~`, is the intended layout and gives no warning.

**Table-3 `[harness]` and `[verify]` keys**

| Key | Default | Meaning |
|---|---|---|
| `harness.protected_hosts` | `[]` | hostname patterns on which the tests refuse the name `.git` |
| `harness.protected_units` | `[]` (template: `no-git-guard.service`) | the tests also refuse `.git` while one of these units is active |
| `verify.log_file` | `""` (template: `/var/log/no-git-verify.log`) | report appended on every run |
| `verify.alert_tag` | `"no-git-verify"` | journal tag for the failure alert |
| `verify.shim` | none | `path` (default `/usr/local/bin/git`) and `first_on_path` (default `true`) |
| `[[verify.unit]]` | none | `name`, `expect` (`active` or `active+enabled`), `required` (default `true`; `false` reports UNVERIFIED) |
| `[[verify.setting]]` | none | `name`, `format` (`toml`; `json`, strict; `jsonc`, comments and trailing commas allowed), `path`, `key` (dotted), exactly one of `expect` (type-strict) or `contains` (list membership), optional `unverified_note` |
| `[[verify.absent]]` | none | `label`, `root`, `max_depth`: no live guarded entry may exist there |

A dotted `key` first matches a literal top-level key, as VS Code stores `"git.enabled"`, and then nested tables, as TOML and most agent settings do. A settings file that does not exist is `ABSENT` and does not fail the run. One that exists but cannot be parsed, or lacks the key, is `REVERTED`, because that is what a silent revert looks like.

## Example

```sh
bash bin/no-git-verify --config examples/sample.toml
```

This checks the sample settings under [`examples/settings/`](examples/settings/) and the shim in `bin/`, reads nothing outside the repository and writes no log. The shim must be executable for its check to pass; if the archive dropped the execute bit, run `chmod 755 bin/git` first, or the verifier reports it `REVERTED`, which is the correct verdict for a shim that cannot run. Recorded on 2026-12-24 it printed ten `OK` lines, one `ABSENT` line (the not-installed tool) and the summary `10 in force · 0 REVERTED · 0 unverified · 1 absent`, exit 0. The VS Code sample holds a commented-out `"git.enabled": true` and a string containing `//`, and the parser ignores both. Copy `examples/`, change `"git.enabled": false` to `true`, and the same command exits 1 with the summary `9 in force · 1 REVERTED` after:

```
✗ REVERTED   VS Code git.enabled                = true, expected false — REVERTED
```

The shim can be tried from the checkout without installing it: `sh bin/git --version` and `sh bin/git version` print `git version 2.47.2` and exit 0; `sh bin/git status`, or any other form, prints `BLOCKED: …` and exits 126.

## Tests

```sh
GUARD_NAME=.vcs-sentinel bash tests/run.sh            # harness: guard, verifier, shim, installer, unit tests (TAP)
sudo GUARD_NAME=.vcs-sentinel bash tests/service-check.sh --unit no-git-guard-check   # systemd service check
```

Both scripts build every fixture under a fresh temporary root (or `NGG_TEST_ROOT`, which must be empty). They run a guard instance with a generated config that watches only that root, and they leave the fixtures in place for inspection. The fixtures are named after the guarded name, which defaults to `.git`. On a machine that prohibits `.git`, run the tests with a substitute such as `GUARD_NAME=.vcs-sentinel`. The behaviour is identical for any name. As a backstop, both scripts refuse to run with the name `.git`, before they create anything, when the hostname matches `[harness] protected_hosts` or a `[harness] protected_units` unit is active. The config is taken from `NGG_CONFIG`, else the installed config, else the template. `tests/run.sh --preflight-only` runs just that check.

`tests/run.sh` covers: protection refusal, configuration errors (including a root listed twice and an invalid `[verify]` row stopping the guard), removal of an empty entry within the scan interval, rename of a non-empty entry to `<name>-forbidden-*` with contents intact, files and symlinks, eight regenerations leaving three quarantines with the other five in the trash, one escalation, the trash alert, exempt prefixes, excluded directories, shallow, strict and deep roots, the watchdog after `kill -9` of the deep loop, no `FAILED` line in the whole run, a rename lost to another detection path logged as `ALREADY neutralised`, a damaged alert counter read as 0, a nested root accepted with a warning, `SIGTERM` to the main process alone taking every helper down, an `inotifywait` that exits at once producing one cycle per interval rather than a busy loop, effective-value verification including commented decoys and type-strict comparison, two delegating shims that are detected without being executed, a hanging shim cut off by the probe timeout, the shim's two probes and its block-and-log behaviour, installation (including a prefix containing `&` and `|`) and `systemd-analyze verify` of the rendered units, and the Python unit tests. The scripts are invoked as `bash <script>` and the shim from a copy with mode 0755, so the harness runs from an archive that kept no file modes. `tests/service-check.sh` installs into a temporary prefix and runs the guard as a transient systemd unit. It checks the startup scan line in the journal, the watchdog restart after `kill -9` of the deep loop, the service manager's restart after `kill -9` of the main process, and the verifier against the running and the stopped unit.

## Recorded test results

Recorded on 2026-12-24 (07:17 to 07:21 AEST) from fresh copies of the release package, with `GUARD_NAME=.vcs-sentinel`. Environment: Debian 13.2, Linux 6.12.57, Bash 5.2.37, Python 3.13.5, inotify-tools 4.23.9.0, systemd 257, ShellCheck 0.10.0. The test host prohibits `.git`, so the protection check refused the default name there, as designed. No `.git` entry existed anywhere under the test roots afterwards, and the package files were byte-identical before and after the runs.

- `tests/run.sh`: 76 tests, 76 passed, 0 failed, exit 0, in 24 s, with a 3 s scan interval. Among them: configuration errors exit 2, including an invalid `[verify]` row given to the guard; an empty entry in a directory created mid-cycle was removed within the scan interval plus 2 s; a non-empty entry was quarantined with its contents intact; eight regenerations left exactly 3 quarantines (numbers 6, 7 and 8), with 5 moved to the trash and 5 manifest rows; the exempt prefix was untouched; no `FAILED` line in the run; `SIGTERM` to the main process alone stopped it (status 143) and all its helper processes (7 at that moment); an `inotifywait` that failed at once gave 3 cycles in 5 s at a 2 s interval instead of a busy loop; the verifier exited 0 on the sample and 1 naming `VS Code git.enabled` after one flip; two delegating shims were detected without being executed and a hanging shim was cut off by the probe timeout; the shim answered its 2 probes with exit 0 and refused 10 other forms with exit 126 and 10 journal lines; the rendered units passed `systemd-analyze verify`; ShellCheck 0.10.0 reported nothing; the 17 Python unit tests passed. The same 76 tests also passed from a copy with every execute bit removed.
- `tests/service-check.sh`: 11 checks, 11 passed, exit 0, in 10 s, as a transient system unit with a 5 s scan interval: `STARTUP-SCAN complete in 3ms` present under `journalctl -u`; watchdog restart line 4947 ms after `kill -9` of the deep loop; after `kill -9` of the main process, systemd restarted it (`NRestarts` 1); verifier exit 0 while the unit ran and exit 1 naming the unit after `systemctl stop`; no process and no unit left behind.
- Verifier standalone on `examples/sample.toml`: `10 in force · 0 REVERTED · 0 unverified · 1 absent`, exit 0; with `"git.enabled": true` in a copy: `9 in force · 1 REVERTED`, exit 1.
- Protection check: in the harness, `GUARD_NAME=.git` and an unset `GUARD_NAME` were refused with exit 3 by a matching `protected_hosts` entry before anything was created, and the empty fixture root given to the refused run was still empty afterwards. The refusal by an active `protected_units` unit, and by `tests/service-check.sh`, was last run on 2026-11-13 with the same result; that code has not changed since.

The test scripts measure and print the latency of each neutralisation, but those millisecond figures vary between runs and are not quoted here.

## Known limitations

- **Latency.** An entry in a directory that already existed is usually caught by inotify within a second. One in a directory created after the current cycle began, or created while the full scan runs (no watcher is armed during the scan, so on a large tree that window is the whole scan time), is caught by the next full scan, up to `scan_interval_seconds` later. The tests measure both cases.
- **Watch depth and limits.** inotify covers `watch_depth` levels. Deeper generators need `deep_generator_roots`. Large trees can exhaust `fs.inotify.max_user_watches`; `inotifywait` then exits at once, the guard logs its message once per cycle (`WATCH <root>: inotifywait stopped early: …`) and waits out the rest of the interval, so coverage falls back to the periodic scan for that root until the limit is raised.
- **The shim blocks only the command.** Git linked into a binary is invisible to it, which is why the guard exists. The block is total, so tools that shell out to `git` break: for example a patch-apply command built on `git apply`, or a test suite that creates fixture repositories. The author accepted this as the price of a simple boundary. The two version probes are answered with a synthetic string so that a desktop client that checks for Git before starting will open. No other form is allowed.
- **Native Linux filesystems only.** Do not point the guard at a foreign filesystem such as an NTFS volume. On the author's machine, a guard rename on NTFS at boot was cut short by an unclean shutdown and left the volume dirty and unmountable.
- **The trash must be emptied by a person.** Nothing is deleted automatically. A move into a trash directory on another filesystem is a copy. `PrivateTmp=true` in the shipped unit hides the real `/tmp` from the guard.
- **The verifier checks only what is configured.** Settings paths are per user, resolved for the user who runs it (root under the timer). Whether the Gemini checkpointing key has any effect is not proven, and the template marks it `UNVERIFIED`. Settings keys change as tools are updated, and the table needs maintaining.
- **Paths with a line break in their name** are missed by the inotify path, which reports one path per line. The periodic scan, which is NUL-delimited, still catches them.
- **Timing-based tests** use a 3 s scan interval and bounds of the interval plus 2 to 3 s. They passed in every recorded run, but a heavily loaded machine could still make one of them flaky.
- **The service check does not test `PrivateTmp`.** `tests/service-check.sh` applies every shipped `[Service]` setting to its transient unit except `PrivateTmp=true`, because its fixture root is under `/tmp`. The shipped unit does set it.
- **The Gemini settings path is an inference.** `~/.gemini/settings.json` in the template is the tool's default location as the author understands it, not a path verified on an installed tool, and the check is marked `UNVERIFIED` for that reason.
- The live deployment on the author's machine runs the pre-extraction version of these scripts, with machine paths in the code rather than a config file. The defects fixed in this extraction (hard deletion when pruning, prune order by mtime, a stale unit documentation path, the shim being executed before its delegation check, string-unaware comment stripping, a substring deny check, unconditional log appends, lost journal attribution, a scan race on deep roots and a hand-duplicated root list) are still present there. This repository is the generalised extraction, and it is tested as described above.
- **File modes on the mirror are not relied on.** The GitHub mirror is fed through the hosting website's upload page, which may store scripts without the execute bit. The install and test commands above therefore invoke every script through `bash` (the shim through `sh`), the installer sets the modes of everything it installs, and the full test suite passes from a copy with every execute bit removed.
- **Only the `.vcs-sentinel` name has been exercised on the author's machine.** The published default `.git` has been exercised there only as far as the protection refusal. The code has no name-specific branch, so the behaviour is expected to be identical, but the author has not run the full suite with `.git`.

## Maintenance status

Maintained as the author uses it. Issues are read; no release cadence or support commitment is promised. There is no hosted CI: tests run locally and their recorded results are published above. The repository is maintained without Git. The author's machine runs this guard, so the archive is published on the companion page first and then copied to the GitHub mirror through the hosting website's upload page.

## Authorship and AI role

Specified, designed and directed by Craig Harris, who also took the owner decisions recorded during the work: to accept the shim's collateral breakage, to approve the version-probe answer for a desktop client, to keep NTFS out of scope, and to route alerts to the journal. The code was implemented largely by AI coding agents under his review, behind phase gates that each needed his explicit go:

- OpenAI Codex (GPT-5.6) completed the first enforcement task and its initial remediation of the machine.
- Anthropic Claude Fable 5 framed and implemented the redesign: the 60 s cadence, the deep-generator loop, bounded quarantine, back-pressure, exemptions, the watchdog and the effective-state verifier. A fresh-context Claude reviewer ran two review rounds, and the two blocking findings were fixed.
- Claude Opus 4.8 ran the live verification and the close review.
- Claude Opus 5.5 prepared this public extraction: the configuration layer, the trash route that replaced deletion in pruning, the fixed unit documentation paths, the delegation check that now runs before the shim is executed, the installer and the test harness. Claude Fable 5.1 finished this README against the recorded results.

## Licence

MIT. See [LICENSE](LICENSE). No third-party code is bundled, so there are no third-party notices. The runtime dependencies are system packages with their own licences, not shipped here: Bash (GPL-3.0), Python (PSF), inotify-tools (GPL-2.0), GNU coreutils and findutils (GPL-3.0), util-linux, systemd (LGPL-2.1).

The companion page `https://rpeq.com.au/ai-system/no-git-guard` carries the downloadable archive of this repository.
