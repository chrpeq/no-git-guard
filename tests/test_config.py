"""Unit tests for lib/ngg_config.py and lib/jsonc.py (python3 -m unittest discover -s tests)."""
from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "lib"))
import jsonc  # noqa: E402
import ngg_config  # noqa: E402


def write_config(folder: str, text: str) -> str:
    path = os.path.join(folder, "c.toml")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    return path


class JsoncTests(unittest.TestCase):
    def test_comments_and_trailing_commas(self):
        text = '{\n // "a": 1,\n "a": 2, /* "a": 3 */\n "b": [1, 2,],\n}'
        self.assertEqual(jsonc.loads(text), {"a": 2, "b": [1, 2]})

    def test_comment_markers_inside_strings_are_kept(self):
        self.assertEqual(jsonc.loads('{"u": "http://x/*y*/", "c": "a, }"}'), {"u": "http://x/*y*/", "c": "a, }"})

    def test_unterminated_block_comment_is_an_error(self):
        with self.assertRaises(jsonc.JsoncError):
            jsonc.loads('{"a": 1 /* open')


class LookupTests(unittest.TestCase):
    def test_literal_dotted_key_wins(self):
        data = {"git.enabled": False, "git": {"enabled": True}}
        self.assertIs(ngg_config.lookup(data, "git.enabled"), False)

    def test_nested_traversal_and_missing(self):
        data = {"features": {"memories": False}}
        self.assertIs(ngg_config.lookup(data, "features.memories"), False)
        self.assertIs(ngg_config.lookup(data, "features.other"), ngg_config.MISSING)

    def test_type_strict_equality(self):
        self.assertFalse(ngg_config.same(0, False))
        self.assertFalse(ngg_config.same(1, True))
        self.assertTrue(ngg_config.same({"b": 1, "a": [True]}, {"a": [True], "b": 1}))


class ConfigTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def test_defaults_and_relative_paths(self):
        cfg = ngg_config.Config(write_config(self.dir, '[guard]\nscan_roots = ["ws"]\nexempt_prefixes = ["ws/vendor/", "ws/omz-"]\n'))
        base = os.path.realpath(self.dir)
        self.assertEqual(cfg.guard["scan_interval_seconds"], 60)
        self.assertEqual(cfg.resolve("ws", "x"), os.path.join(base, "ws"))
        self.assertEqual(cfg.resolve_prefix("ws/vendor/"), os.path.join(base, "ws", "vendor") + "/")
        self.assertEqual(cfg.resolve_prefix("ws/omz-"), os.path.join(base, "ws", "omz-"))

    def test_guard_name_environment_override(self):
        path = write_config(self.dir, '[guard]\nname = ".git"\nscan_roots = ["."]\n')
        with mock.patch.dict(os.environ, {"GUARD_NAME": ".vcs-sentinel"}):
            self.assertEqual(ngg_config.Config(path).name, ".vcs-sentinel")
        with mock.patch.dict(os.environ, {"GUARD_NAME": ""}):
            self.assertEqual(ngg_config.Config(path).name, ".git")

    def test_rejections(self):
        cases = {
            '[guard]\nscan_roots = ["."]\nscan_intervl_seconds = 5\n': "unknown key",
            '[guard]\nscan_roots = ["."]\nscan_interval_seconds = true\n': "must be an integer",
            '[guard]\nscan_roots = ["."]\nexclude_dirs = ["a/b"]\n': "not a plain directory name",
            '[guard]\nscan_roots = ["."]\nname = "../x"\n': "one path component",
            '[guard]\nshallow_roots = []\n': "configures no roots",
            '[guard]\nscan_roots = ["."]\n[extra]\n': "unknown top-level",
        }
        for text, message in cases.items():
            with self.subTest(message=message), mock.patch.dict(os.environ, {"GUARD_NAME": ""}):
                with self.assertRaisesRegex(ngg_config.ConfigError, message):
                    ngg_config.Config(write_config(self.dir, text))

    def test_exclude_regex_escapes_dots(self):
        cfg = ngg_config.Config(write_config(self.dir, '[guard]\nscan_roots = ["."]\nexclude_dirs = [".next", "node_modules"]\n'))
        self.assertEqual(cfg.exclude_regex(), r".*/(\.next|node_modules)$")

    def test_type_errors_name_both_types(self):
        with self.assertRaisesRegex(ngg_config.ConfigError, r"'watch_depth' must be int, got str"):
            ngg_config.Config(write_config(self.dir, '[guard]\nscan_roots = ["."]\nwatch_depth = "3"\n'))
        with self.assertRaisesRegex(ngg_config.ConfigError, r"\[verify\] 'shim' must be dict, got str"):
            ngg_config.Config(write_config(self.dir, '[guard]\nscan_roots = ["."]\n[verify]\nshim = "x"\n'))
        with self.assertRaisesRegex(ngg_config.ConfigError, r"\[verify.unit #1\] must be a table, got str"):
            ngg_config.Config(write_config(self.dir, '[guard]\nscan_roots = ["."]\n[verify]\nunit = ["x"]\n'))

    def test_verify_rows_are_validated_at_load(self):
        # Every [verify] row is checked when the file loads, so the guard sub-command fails too.
        cases = {
            '[[verify.setting]]\nname = "x"\nformat = "json"\npath = "s.json"\nkey = "k"\n': "exactly one",
            '[[verify.setting]]\nname = "x"\nformat = "yaml"\npath = "s.json"\nkey = "k"\nexpect = 1\n': "format must be",
            '[[verify.setting]]\nformat = "json"\npath = "s.json"\nkey = "k"\nexpect = 1\n': "missing required key 'name'",
            '[[verify.unit]]\nname = "not a unit"\n': "not a systemd unit name",
            '[[verify.unit]]\nname = "a.service"\nexpect = "running"\n': "expect must be",
            '[[verify.absent]]\nlabel = "x"\nroot = "."\nmax_depth = -1\n': "max_depth must not be negative",
            '[verify.shim]\npath = "../bin/git"\nfirst_on_path = "yes"\n': "'first_on_path' must be bool, got str",
        }
        for rows, message in cases.items():
            with self.subTest(message=message), mock.patch.dict(os.environ, {"GUARD_NAME": ""}):
                with self.assertRaisesRegex(ngg_config.ConfigError, message):
                    ngg_config.Config(write_config(self.dir, '[guard]\nscan_roots = ["."]\n' + rows))

    def test_valid_verify_rows_are_kept_resolved(self):
        text = ('[guard]\nscan_roots = ["."]\n[verify.shim]\npath = "bin/git"\n'
                '[[verify.unit]]\nname = "a.service"\n[[verify.absent]]\nlabel = "l"\nroot = "sub"\n'
                '[[verify.setting]]\nname = "s"\nformat = "toml"\npath = "s.toml"\nkey = "k"\nexpect = false\n')
        cfg = ngg_config.Config(write_config(self.dir, text))
        base = os.path.realpath(self.dir)
        self.assertEqual(cfg.shim["path"], os.path.join(base, "bin", "git"))
        self.assertEqual(cfg.units[0]["expect"], "active+enabled")
        self.assertEqual(cfg.absents[0]["root"], os.path.join(base, "sub"))
        self.assertEqual(cfg.settings[0]["path"], os.path.join(base, "s.toml"))

    def test_duplicate_roots_are_rejected(self):
        os.makedirs(os.path.join(self.dir, "ws"))
        for roots in ('scan_roots = ["ws"]\nshallow_roots = ["ws"]\n', 'scan_roots = ["ws", "./ws/"]\n'):
            with self.subTest(roots=roots), mock.patch.dict(os.environ, {"GUARD_NAME": ""}):
                with self.assertRaisesRegex(ngg_config.ConfigError, "listed in both"):
                    ngg_config.Config(write_config(self.dir, "[guard]\n" + roots))

    def test_nested_roots_warn(self):
        os.makedirs(os.path.join(self.dir, "ws", "sub"))
        os.makedirs(os.path.join(self.dir, "ws", ".codex", "memories"))
        cases = {
            'scan_roots = ["ws", "ws/sub"]\n': "scan_roots entry .* lies under scan_roots entry",
            'scan_roots = ["ws"]\ndeep_generator_roots = ["ws/sub"]\n': "deep_generator_roots entry .* lies under",
            'scan_roots = ["ws"]\nstrict_roots = ["ws/.codex/memories"]\n': "strict_roots entry .* lies under",
            'scan_roots = ["ws"]\nshallow_roots = ["ws/sub"]\n': "shallow_roots entry .* lies under",
        }
        for roots, message in cases.items():
            with self.subTest(roots=roots), mock.patch.dict(os.environ, {"GUARD_NAME": ""}):
                cfg = ngg_config.Config(write_config(self.dir, "[guard]\n" + roots))
                self.assertEqual(len(cfg.warnings), 1)
                self.assertRegex(cfg.warnings[0], message)
        # A strict or deep root inside an excluded directory of a scan root is the intended layout.
        with mock.patch.dict(os.environ, {"GUARD_NAME": ""}):
            cfg = ngg_config.Config(write_config(
                self.dir, '[guard]\nscan_roots = ["ws"]\nstrict_roots = ["ws/.codex/memories"]\nexclude_dirs = [".codex"]\n'))
            self.assertEqual(cfg.warnings, [])

    def test_template_loads_for_any_home(self):
        # A home outside every root, and one under the template's /home root (which nests ~ in it:
        # a warning, not an error, so tests and the guard still run for such a user).
        template = os.path.join(os.path.dirname(__file__), "..", "etc", "no-git-guard.toml")
        for home, warnings in ((os.path.join(self.dir, "home"), 0), (os.path.join("/home", "example"), 1)):
            with self.subTest(home=home), mock.patch.dict(os.environ, {"GUARD_NAME": "", "HOME": home}):
                self.assertEqual(len(ngg_config.Config(template).warnings), warnings)

    def test_json_is_strict_and_jsonc_is_lenient(self):
        text = '{"a": 1, /* c */}'
        self.assertEqual(ngg_config.parse_settings_text(text, "jsonc"), {"a": 1})
        with self.assertRaises(ValueError):  # json.JSONDecodeError
            ngg_config.parse_settings_text(text, "json")
        path = os.path.join(self.dir, "s.json")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        setting = {"path": path, "format": "json", "key": "a", "expect": 1, "contains": None, "unverified_note": ""}
        self.assertEqual(ngg_config.check_setting(setting)[0], "REVERTED")
        setting["format"] = "jsonc"
        self.assertEqual(ngg_config.check_setting(setting), ("OK", "= 1"))


if __name__ == "__main__":
    unittest.main()
