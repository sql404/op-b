#!/usr/bin/env python3
"""Unit tests for scripts/update-pins.py (run with python3 -m unittest)."""
import importlib.util
import os
import pathlib
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


def load_updater():
    spec = importlib.util.spec_from_file_location("update_pins", ROOT / "scripts" / "update-pins.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


updater = load_updater()


class UpdatePinsTests(unittest.TestCase):
    def test_version_tuple(self):
        self.assertEqual(updater.version_tuple("1.14.0"), (1, 14, 0))
        self.assertEqual(updater.version_tuple("v2.6.4-beta"), (2, 6, 4))

    def test_env_value_and_sha256sums(self):
        text = "# comment\nOPENWRT_VERSION=25.12.6\nOPENWRT_FEED_BRANCH=openwrt-25.12\n"
        self.assertEqual(updater.env_value(text, "OPENWRT_VERSION"), "25.12.6")
        self.assertEqual(updater.env_value(text, "OPENWRT_FEED_BRANCH"), "openwrt-25.12")
        with self.assertRaises(RuntimeError):
            updater.env_value(text, "MISSING")
        sums = "a" * 64 + " *openwrt-sdk-25.12.6.tar.zst\n"
        sums += "b" * 64 + "  openwrt-imagebuilder-25.12.6.tar.zst\n"
        sums += "not-a-hash  ignored\n"
        parsed = updater.parse_sha256sums(sums)
        self.assertEqual(parsed["openwrt-sdk-25.12.6.tar.zst"], "a" * 64)
        self.assertEqual(parsed["openwrt-imagebuilder-25.12.6.tar.zst"], "b" * 64)
        self.assertEqual(len(parsed), 2)

    def test_env_enabled_flags(self):
        import unittest.mock
        with unittest.mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("UPDATE_TEST_FLAG", None)
            self.assertTrue(updater.env_enabled("UPDATE_TEST_FLAG", True))
            self.assertFalse(updater.env_enabled("UPDATE_TEST_FLAG", False))
            for value in ("1", "true", "YES", "on"):
                os.environ["UPDATE_TEST_FLAG"] = value
                self.assertTrue(updater.env_enabled("UPDATE_TEST_FLAG", False))
            for value in ("0", "false", "No", "off"):
                os.environ["UPDATE_TEST_FLAG"] = value
                self.assertFalse(updater.env_enabled("UPDATE_TEST_FLAG", True))
            os.environ["UPDATE_TEST_FLAG"] = "maybe"
            with self.assertRaises(RuntimeError):
                updater.env_enabled("UPDATE_TEST_FLAG", True)

    def test_openwrt_release_values_validation(self):
        profiles = {
            "version_number": "25.12.7",
            "target": "mediatek/filogic",
            "arch_packages": "aarch64_cortex-a53",
            "version_code": "r33311-981c978eff",
            "linux_kernel": {"version": "6.12.112", "vermagic": "a" * 32},
            "profiles": {"hiveton_h5000m": {}},
        }
        sums = "b" * 64 + " *openwrt-imagebuilder-25.12.7-mediatek-filogic.Linux-x86_64.tar.zst\n"
        sums += "c" * 64 + " *openwrt-sdk-25.12.7-mediatek-filogic_gcc-14.3.0_musl.Linux-x86_64.tar.zst\n"
        originals = (
            updater.http_get_json,
            updater.http_get_text,
            updater.branch_head,
            updater.github_tag_commit,
        )
        try:
            updater.http_get_json = lambda url: profiles
            updater.http_get_text = lambda url: sums
            updater.branch_head = lambda repo, branch: "d" * 40
            updater.github_tag_commit = lambda repo, tag: "e" * 40
            official, custom = updater.openwrt_release_values("25.12.7")
            self.assertEqual(official["OPENWRT_SOURCE_TAG"], "v25.12.7")
            self.assertEqual(official["OPENWRT_SOURCE_COMMIT"], "e" * 40)
            self.assertEqual(official["OPENWRT_KERNEL_ABI"], "a" * 32)
            self.assertEqual(custom["OPENWRT_FEED_BRANCH"], "openwrt-25.12")
            self.assertEqual(custom["SDK_SHA256"], "c" * 64)
            profiles["profiles"] = {}
            with self.assertRaises(RuntimeError):
                updater.openwrt_release_values("25.12.7")
        finally:
            (
                updater.http_get_json,
                updater.http_get_text,
                updater.branch_head,
                updater.github_tag_commit,
            ) = originals

    def test_asset_selection_and_digest_validation(self):
        release = {
            "tag_name": "v1.0.0",
            "assets": [
                {
                    "name": "EasyTier-v1.0.0-aarch64_cortex-a53-SNAPSHOT.zip",
                    "browser_download_url": "https://example.invalid/easytier.zip",
                    "digest": "sha256:" + "a" * 64,
                }
            ],
        }
        name, url, digest = updater.asset_by_pattern(
            release, r"^EasyTier-v.+-aarch64_cortex-a53-SNAPSHOT\.zip$"
        )
        self.assertEqual(name, release["assets"][0]["name"])
        self.assertEqual(digest, "a" * 64)
        with self.assertRaises(RuntimeError):
            updater.asset_by_pattern(release, r"^missing$")
        self.assertIsNone(updater.asset_by_pattern(release, r"^missing$", required=False))
        broken = {"tag_name": "v1", "assets": [{"name": "x", "browser_download_url": "u", "digest": ""}]}
        with self.assertRaises(RuntimeError):
            updater.asset_by_pattern(broken, r"^x$")
        broken["assets"][0]["digest"] = "sha256:not-a-sha"
        with self.assertRaises(RuntimeError):
            updater.asset_by_pattern(broken, r"^x$")

    def test_easytier_core_version_selection(self):
        release = {
            "tag_name": "v2.7.2",
            "assets": [
                {
                    "name": "easytier-linux-aarch64-v2.7.2.zip",
                    "browser_download_url": "https://example.invalid/easytier-core.zip",
                    "digest": "sha256:" + "f" * 64,
                }
            ],
        }
        self.assertEqual(updater.easytier_core_version(release), "2.7.2")
        with self.assertRaises(RuntimeError):
            updater.easytier_core_version({"tag_name": "v2.7.2", "assets": []})
        with self.assertRaises(RuntimeError):
            updater.easytier_core_version({"tag_name": "main", "assets": []})

    def test_plan_env_update_preserves_comments_and_appends(self):
        old = "# comment\nQMODEM_COMMIT=old\nOTHER=keep\n"
        new, changes = updater.plan_env_update(
            old, {"QMODEM_COMMIT": "new", "NEW_KEY": "value"}
        )
        self.assertIn("# comment\n", new)
        self.assertIn("QMODEM_COMMIT=new\n", new)
        self.assertIn("OTHER=keep\n", new)
        self.assertIn("NEW_KEY=value\n", new)
        self.assertIn(("QMODEM_COMMIT", "old", "new"), changes)
        self.assertIn(("NEW_KEY", "<unset>", "value"), changes)

    def test_plan_sing_box_update_and_validation(self):
        old = "PKG_VERSION:=1.0.0\nPKG_HASH:=" + "0" * 64 + "\n"
        new, changes = updater.plan_sing_box_update(old, "1.14.0", "1" * 64)
        self.assertIn("PKG_VERSION:=1.14.0", new)
        self.assertIn("PKG_HASH:=" + "1" * 64, new)
        self.assertEqual(len(changes), 2)
        with self.assertRaises(RuntimeError):
            updater.plan_sing_box_update("PKG_HASH:=" + "0" * 64, "1.0.0", "1" * 64)
        with self.assertRaises(RuntimeError):
            updater.plan_sing_box_update(old, "../../evil", "1" * 64)
        with self.assertRaises(RuntimeError):
            updater.plan_sing_box_update(old, "1.14.0", "bad")

    def test_apply_updates_rolls_back_on_error(self):
        with tempfile.TemporaryDirectory() as temp:
            first = os.path.join(temp, "first.env")
            old = "A=old\n"
            with open(first, "w", encoding="utf-8") as handle:
                handle.write(old)
            bad = os.path.join(temp, "missing-dir", "second.env")
            with self.assertRaises(OSError):
                updater.apply_updates([
                    (first, old, "A=new\n"),
                    (bad, "B=old\n", "B=new\n"),
                ])
            self.assertEqual(pathlib.Path(first).read_text(encoding="utf-8"), old)


if __name__ == "__main__":
    unittest.main()
