#!/usr/bin/env python3
"""Configuration loader and settings checker for no-git-guard.

One TOML file configures all three components (guard, verifier, test
harness). The Bash programs call this module once at start-up and read its
output as tab-separated ``key<TAB>value`` records, so no configuration value
is ever evaluated as shell code.

Sub-commands (each takes the config path):

``guard``           resolved guard settings
``harness``         guarded name, protected hosts and protected units
``verify-plan``     verifier runtime checks (units, shim, absent entries)
``verify-settings`` effective-value check of every configured setting,
                    one ``STATUS<TAB>name<TAB>detail`` record each

Exit status: 0 on success, 2 with a one-line ``config error`` on stderr when
the file is missing, unreadable, not TOML, or fails validation. Unknown keys
are errors on purpose: a mistyped key silently ignored would be a control
that looks configured but is not. Every table is validated when the file is
loaded, including the ``[verify]`` rows the guard itself never uses, so the
guard refuses to start on a file the verifier could not run from, instead of
the error surfacing hours later when the timer fires.

The guarded entry name comes from the ``GUARD_NAME`` environment variable
when set and non-empty, otherwise ``guard.name``, otherwise ``.git``.
"""
from __future__ import annotations

import json
import os
import re
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import jsonc  # noqa: E402  (sibling module, shared unchanged with ai-ctx)

DEFAULT_NAME = ".git"
NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
DIR_NAME_RE = re.compile(r"^[A-Za-z0-9._+-]+$")
UNIT_RE = re.compile(r"^[A-Za-z0-9:_.@-]+\.(service|timer|path|socket|target|mount)$")


class ConfigError(Exception):
    """The configuration file cannot be used."""


@dataclass(frozen=True)
class Spec:
    kind: type | tuple[type, ...]
    default: Any
    required: bool = True  # only consulted when default is None


GUARD_KEYS: dict[str, Spec] = {
    "name": Spec(str, DEFAULT_NAME),
    "scan_interval_seconds": Spec(int, 60),
    "deep_scan_interval_seconds": Spec(int, 3),
    "watch_depth": Spec(int, 3),
    "max_quarantine_per_dir": Spec(int, 3),
    "escalation_threshold": Spec(int, 10),
    "escalation_cooldown_seconds": Spec(int, 3600),
    "trash_alert_bytes": Spec(int, 1 << 30),
    "log_file": Spec(str, "/var/log/no-git-guard.log"),
    "log_tag": Spec(str, "no-git-guard"),
    "alert_tag": Spec(str, "no-git-verify"),
    "state_dir": Spec(str, "/run/no-git-guard"),
    "trash_dir": Spec(str, "/var/lib/no-git-guard/trash"),
    "shallow_roots": Spec(list, ["/"]),
    "scan_roots": Spec(list, []),
    "strict_roots": Spec(list, []),
    "deep_generator_roots": Spec(list, []),
    "exempt_prefixes": Spec(list, []),
    "exclude_dirs": Spec(list, []),
}
HARNESS_KEYS: dict[str, Spec] = {
    "protected_hosts": Spec(list, []),
    "protected_units": Spec(list, []),
}
VERIFY_KEYS: dict[str, Spec] = {
    "log_file": Spec(str, ""),
    "alert_tag": Spec(str, "no-git-verify"),
    "shim": Spec(dict, None, required=False),
    "unit": Spec(list, []),
    "setting": Spec(list, []),
    "absent": Spec(list, []),
}
SHIM_KEYS: dict[str, Spec] = {
    "path": Spec(str, "/usr/local/bin/git"),
    "first_on_path": Spec(bool, True),
}
UNIT_KEYS: dict[str, Spec] = {
    "name": Spec(str, None),
    "expect": Spec(str, "active+enabled"),
    "required": Spec(bool, True),
}
SETTING_KEYS: dict[str, Spec] = {
    "name": Spec(str, None),
    "format": Spec(str, None),
    "path": Spec(str, None),
    "key": Spec(str, None),
    "expect": Spec((bool, int, float, str, list, dict), None, required=False),
    "contains": Spec((bool, int, float, str), None, required=False),
    "unverified_note": Spec(str, ""),
}
ABSENT_KEYS: dict[str, Spec] = {
    "label": Spec(str, None),
    "root": Spec(str, None),
    "max_depth": Spec(int, 2),
}
TOP_KEYS = {"guard", "harness", "verify"}


def _kind_name(kind: type | tuple[type, ...]) -> str:
    kinds = kind if isinstance(kind, tuple) else (kind,)
    return " or ".join(k.__name__ for k in kinds)


def _check_table(table: Any, specs: dict[str, Spec], where: str) -> dict[str, Any]:
    if not isinstance(table, dict):
        raise ConfigError(f"[{where}] must be a table, got {type(table).__name__}")
    unknown = sorted(set(table) - set(specs))
    if unknown:
        raise ConfigError(f"[{where}] unknown key(s): {', '.join(unknown)}")
    out: dict[str, Any] = {}
    for key, spec in specs.items():
        if key not in table:
            if spec.default is None and spec.required:
                raise ConfigError(f"[{where}] missing required key '{key}'")
            out[key] = spec.default
            continue
        value = table[key]
        # bool is a subclass of int; an int key given `true` is a typo, not a number.
        if spec.kind is int and isinstance(value, bool):
            raise ConfigError(f"[{where}] '{key}' must be an integer, got bool")
        if not isinstance(value, spec.kind):
            raise ConfigError(f"[{where}] '{key}' must be {_kind_name(spec.kind)}, got {type(value).__name__}")
        out[key] = value
    return out


def _clean(value: str, what: str) -> str:
    if not value or any(ch in value for ch in "\t\n\r\0"):
        raise ConfigError(f"{what} must be non-empty and free of tabs and line breaks: {value!r}")
    return value


class Config:
    """A validated configuration with paths resolved against the file's folder.

    Every table and every ``[[verify.*]]`` row is checked here, so any
    sub-command exits 2 on any bad row. The parsed verifier rows are kept as
    ``shim``, ``units``, ``settings`` and ``absents``.
    """

    def __init__(self, path: str):
        self.path = Path(path)
        try:
            raw = self.path.read_bytes()
        except FileNotFoundError:
            raise ConfigError(f"{path}: file not found") from None
        except OSError as exc:
            raise ConfigError(f"{path}: {exc.strerror}") from None
        try:
            data = tomllib.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
            raise ConfigError(f"{path}: not valid TOML: {exc}") from None
        unknown = sorted(set(data) - TOP_KEYS)
        if unknown:
            raise ConfigError(f"unknown top-level table(s): {', '.join(unknown)}")
        self.base = self.path.resolve().parent
        self.guard = _check_table(data.get("guard", {}), GUARD_KEYS, "guard")
        self.harness = _check_table(data.get("harness", {}), HARNESS_KEYS, "harness")
        self.verify = _check_table(data.get("verify", {}), VERIFY_KEYS, "verify")
        self.name = self._guard_name()
        self.warnings: list[str] = []
        self._validate_guard()
        self._validate_root_overlap()
        self.shim, self.units, self.settings, self.absents = self._validate_verify()

    def _guard_name(self) -> str:
        name = os.environ.get("GUARD_NAME") or self.guard["name"]
        if not NAME_RE.match(name) or name in (".", ".."):
            raise ConfigError(f"guarded name must be one path component of [A-Za-z0-9._-]: {name!r}")
        return name

    def resolve(self, value: str, what: str) -> str:
        """Expand ``~`` and make a relative path absolute against the config folder."""
        value = _clean(value, what)
        expanded = Path(os.path.expanduser(value))
        if not expanded.is_absolute():
            expanded = self.base / expanded
        return os.path.realpath(expanded)

    def resolve_prefix(self, value: str) -> str:
        """Resolve an exemption prefix, keeping a trailing ``/`` or a partial last component."""
        value = _clean(value, "exempt prefix")
        if value.endswith("/"):
            return self.resolve(value, "exempt prefix").rstrip("/") + "/"
        head, tail = os.path.split(value)
        return os.path.join(self.resolve(head or ".", "exempt prefix"), tail)

    def _validate_guard(self) -> None:
        g = self.guard
        for key in ("scan_interval_seconds", "deep_scan_interval_seconds", "watch_depth", "max_quarantine_per_dir", "escalation_threshold"):
            if g[key] < 1:
                raise ConfigError(f"[guard] '{key}' must be at least 1")
        for key in ("escalation_cooldown_seconds", "trash_alert_bytes"):
            if g[key] < 0:
                raise ConfigError(f"[guard] '{key}' must not be negative")
        for key in ("log_tag", "alert_tag"):
            _clean(g[key], f"[guard] {key}")
        for key in ("shallow_roots", "scan_roots", "strict_roots", "deep_generator_roots", "exempt_prefixes", "exclude_dirs"):
            if not all(isinstance(item, str) for item in g[key]):
                raise ConfigError(f"[guard] '{key}' must be a list of strings")
        for item in g["exclude_dirs"]:
            if not DIR_NAME_RE.match(item):
                raise ConfigError(f"[guard] exclude_dirs entry is not a plain directory name: {item!r}")
        if not (g["shallow_roots"] or g["scan_roots"] or g["strict_roots"] or g["deep_generator_roots"]):
            raise ConfigError("[guard] configures no roots: set at least one of shallow_roots, scan_roots, strict_roots, deep_generator_roots")
        for key in ("protected_hosts", "protected_units"):
            if not all(isinstance(item, str) and item for item in self.harness[key]):
                raise ConfigError(f"[harness] '{key}' must be a list of non-empty strings")

    def _validate_root_overlap(self) -> None:
        """Reject a root listed twice; warn about a root nested inside another.

        The same tree listed twice is always a mistake and is an error. A root
        nested inside another full-scan root is covered by two detection paths:
        both see each event, one wins and the other logs ``ALREADY
        neutralised``. That is harmless, so it is a warning (in
        ``self.warnings``, logged by the guard at start), not an error: the
        template's ``/home`` and ``~`` nest for any user whose home is under
        ``/home``. A strict or deep root inside a directory that
        ``exclude_dirs`` prunes from its enclosing scan root is the intended
        layout and is not reported.
        """
        g = self.guard
        excluded = set(g["exclude_dirs"])
        full = [(kind, self.resolve(item, kind)) for kind in ("scan_roots", "strict_roots", "deep_generator_roots") for item in g[kind]]
        shallow = [("shallow_roots", self.resolve(item, "shallow_roots")) for item in g["shallow_roots"]]
        seen: dict[str, str] = {}
        for kind, path in full + shallow:
            if path in seen:
                raise ConfigError(f"[guard] {path} is listed in both {seen[path]} and {kind}; list each tree once")
            seen[path] = kind
        for kind, path in full + shallow:
            for outer_kind, outer in full:
                if path == outer or not path.startswith(outer.rstrip("/") + "/"):
                    continue
                relative = path[len(outer.rstrip("/")) + 1:].split("/")
                if outer_kind == "scan_roots" and any(part in excluded for part in relative):
                    continue  # pruned from the outer scan, so only this root covers it
                self.warnings.append(
                    f"{kind} entry {path} lies under {outer_kind} entry {outer}; that tree is watched twice and a "
                    "lost race is logged as ALREADY neutralised")

    def _validate_verify(self) -> tuple[dict[str, Any] | None, list[dict[str, Any]], list[dict[str, Any]], list[dict[str, Any]]]:
        v = self.verify
        if v["log_file"]:
            self.resolve(v["log_file"], "verify.log_file")
        _clean(v["alert_tag"], "verify.alert_tag")
        shim = None
        if v["shim"] is not None:
            shim = _check_table(v["shim"], SHIM_KEYS, "verify.shim")
            shim["path"] = self.resolve(shim["path"], "verify.shim.path")
        units = []
        for i, raw in enumerate(v["unit"], 1):
            unit = _check_table(raw, UNIT_KEYS, f"verify.unit #{i}")
            if not UNIT_RE.match(unit["name"]):
                raise ConfigError(f"[verify.unit #{i}] not a systemd unit name: {unit['name']!r}")
            if unit["expect"] not in ("active", "active+enabled"):
                raise ConfigError(f"[verify.unit #{i}] expect must be 'active' or 'active+enabled'")
            units.append(unit)
        settings = []
        for i, raw in enumerate(v["setting"], 1):
            setting = _check_table(raw, SETTING_KEYS, f"verify.setting #{i}")
            if setting["format"] not in FORMATS:
                raise ConfigError(f"[verify.setting #{i}] format must be toml, json or jsonc")
            if (setting["expect"] is None) == (setting["contains"] is None):
                raise ConfigError(f"[verify.setting #{i}] set exactly one of 'expect' or 'contains'")
            _clean(setting["name"], f"[verify.setting #{i}] name")
            _clean(setting["key"], f"[verify.setting #{i}] key")
            setting["path"] = self.resolve(setting["path"], f"[verify.setting #{i}] path")
            settings.append(setting)
        absents = []
        for i, raw in enumerate(v["absent"], 1):
            absent = _check_table(raw, ABSENT_KEYS, f"verify.absent #{i}")
            if absent["max_depth"] < 0:
                raise ConfigError(f"[verify.absent #{i}] max_depth must not be negative")
            _clean(absent["label"], f"[verify.absent #{i}] label")
            absent["root"] = self.resolve(absent["root"], f"[verify.absent #{i}] root")
            absents.append(absent)
        return shim, units, settings, absents

    def exclude_regex(self) -> str:
        """POSIX-ERE for ``find -regex`` that matches an excluded directory name.

        It is applied to directory paths with ``-prune``, which already keeps
        find out of the subtree, so the name itself is all it has to match.
        """
        names = "|".join(re.sub(r"([.+])", r"\\\1", n) for n in self.guard["exclude_dirs"])
        return f".*/({names})$"


def emit(key: str, value: Any) -> None:
    print(f"{key}\t{value}")


def cmd_guard(cfg: Config) -> None:
    g = cfg.guard
    emit("name", cfg.name)
    for key in ("scan_interval_seconds", "deep_scan_interval_seconds", "watch_depth", "max_quarantine_per_dir",
                "escalation_threshold", "escalation_cooldown_seconds", "trash_alert_bytes", "log_tag", "alert_tag"):
        emit(key, g[key])
    emit("log_file", cfg.resolve(g["log_file"], "log_file") if g["log_file"] else "")
    emit("state_dir", cfg.resolve(g["state_dir"], "state_dir"))
    emit("trash_dir", cfg.resolve(g["trash_dir"], "trash_dir"))
    for list_key, record in (("shallow_roots", "shallow_root"), ("scan_roots", "scan_root"),
                             ("strict_roots", "strict_root"), ("deep_generator_roots", "deep_root")):
        for item in g[list_key]:
            emit(record, cfg.resolve(item, list_key))
    for item in g["exempt_prefixes"]:
        emit("exempt_prefix", cfg.resolve_prefix(item))
    if g["exclude_dirs"]:
        emit("exclude_regex", cfg.exclude_regex())
    for warning in cfg.warnings:
        emit("warning", warning)


def cmd_harness(cfg: Config) -> None:
    emit("name", cfg.name)
    for host in cfg.harness["protected_hosts"]:
        emit("protected_host", _clean(host, "protected host"))
    for unit in cfg.harness["protected_units"]:
        emit("protected_unit", _clean(unit, "protected unit"))


def cmd_verify_plan(cfg: Config) -> None:
    v = cfg.verify
    emit("name", cfg.name)
    emit("log_file", cfg.resolve(v["log_file"], "verify.log_file") if v["log_file"] else "")
    emit("alert_tag", v["alert_tag"])
    if cfg.shim is not None:
        emit("shim", f"{cfg.shim['path']}\t{int(cfg.shim['first_on_path'])}")
    for unit in cfg.units:
        emit("unit", f"{unit['name']}\t{unit['expect']}\t{int(unit['required'])}")
    for absent in cfg.absents:
        emit("absent", f"{absent['label']}\t{absent['root']}\t{absent['max_depth']}")


MISSING = object()
FORMATS = ("toml", "json", "jsonc")


def parse_settings_text(text: str, fmt: str) -> Any:
    """Parse a settings file. ``json`` is strict; ``jsonc`` allows comments and trailing commas."""
    if fmt == "toml":
        return tomllib.loads(text)
    if fmt == "json":
        return json.loads(text)
    return jsonc.loads(text)


def lookup(data: Any, dotted: str) -> Any:
    """Return the value at ``dotted``.

    Editors such as VS Code store literal dotted keys (``"git.enabled"``) while
    TOML and most agent settings nest them, so a literal top-level key wins
    before nested traversal.
    """
    if isinstance(data, dict) and dotted in data:
        return data[dotted]
    cur = data
    for part in dotted.split("."):
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            return MISSING
    return cur


def same(a: Any, b: Any) -> bool:
    """Type-strict equality: ``false`` never equals ``0`` and ``1`` never equals ``true``."""
    return json.dumps(a, sort_keys=True) == json.dumps(b, sort_keys=True)


def check_setting(setting: dict[str, Any]) -> tuple[str, str]:
    """Check one validated ``[[verify.setting]]`` row (``path`` already resolved)."""
    path = setting["path"]
    try:
        raw = Path(path).read_text(encoding="utf-8-sig")
    except FileNotFoundError:
        return "ABSENT", f"file absent: {path}"
    except (OSError, UnicodeDecodeError) as exc:
        return "REVERTED", f"UNREADABLE {path} ({exc.__class__.__name__}) — treat as reverted until confirmed"
    try:
        data = parse_settings_text(raw, setting["format"])
    except (tomllib.TOMLDecodeError, json.JSONDecodeError, jsonc.JsoncError):
        return "REVERTED", f"UNPARSEABLE {path} — treat as reverted until confirmed"
    got = lookup(data, setting["key"])
    if got is MISSING:
        return "REVERTED", f"key '{setting['key']}' MISSING from {path} (silent revert signature)"
    shown = json.dumps(got)
    if setting["contains"] is not None:
        item = setting["contains"]
        if isinstance(got, list) and any(same(x, item) for x in got):
            return "OK", f"'{setting['key']}' contains {json.dumps(item)}"
        return "REVERTED", f"'{setting['key']}' does not contain {json.dumps(item)} — REVERTED"
    if same(got, setting["expect"]):
        if setting["unverified_note"]:
            return "UNVERIFIED", f"= {shown} ({setting['unverified_note']})"
        return "OK", f"= {shown}"
    return "REVERTED", f"= {shown}, expected {json.dumps(setting['expect'])} — REVERTED"


def cmd_verify_settings(cfg: Config) -> None:
    for setting in cfg.settings:
        status, detail = check_setting(setting)
        emit(status, f"{setting['name']}\t{detail}")


COMMANDS = {
    "guard": cmd_guard,
    "harness": cmd_harness,
    "verify-plan": cmd_verify_plan,
    "verify-settings": cmd_verify_settings,
}


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in COMMANDS:
        print(f"usage: ngg_config.py {{{','.join(COMMANDS)}}} CONFIG", file=sys.stderr)
        return 2
    try:
        cfg = Config(argv[2])
        COMMANDS[argv[1]](cfg)
    except ConfigError as exc:
        print(f"no-git-guard: config error: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
