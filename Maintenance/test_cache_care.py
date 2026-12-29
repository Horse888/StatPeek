"""Isolated macOS fixtures. Never use the user's actual cache directories."""

import hashlib
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cache_care as care


class MaintenanceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def test_packaging(self):
        base = Path(__file__).resolve().parent
        digest = hashlib.sha256((base / "cache_care.py").read_bytes()).hexdigest()
        self.assertIn(digest, (base.parent / "StatPeek/CacheCare.swift").read_text())
        self.assertNotIn("Contents/Library/LaunchAgents", (base.parent / "project.yml").read_text())
        self.assertNotIn("SMAppService", (base.parent / "StatPeek/CacheCare.swift").read_text())

    def test_apfs_keeps_names_and_separate_inodes(self):
        folder = self.root / "shots"
        folder.mkdir()
        a, b, c = (folder / (n + ".png") for n in "abc")
        data = b"\x89PNG\r\n\x1a\n" + os.urandom(300000)
        a.write_bytes(data)
        b.write_bytes(data)
        c.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        self.assertFalse(care.candidates(self.root))
        with (
            patch("time.time", return_value=time.time() + 90000),
            patch.object(care, "opened", return_value=set()),
        ):
            care.images(False, (self.root,))
            self.assertTrue(care.blocks(a)[0] and care.blocks(b)[0])
            care.images(True, (self.root,))
            self.assertNotEqual(care.blocks(a)[1], 0)
            self.assertEqual(care.blocks(a)[1], care.blocks(b)[1])
            self.assertEqual(a.read_bytes(), data)
            self.assertEqual(b.read_bytes(), data)
            self.assertNotEqual(c.read_bytes(), data)
            self.assertNotEqual(a.stat().st_ino, b.stat().st_ino)
            inode = b.stat().st_ino
            care.images(True, (self.root,))
            self.assertEqual(inode, b.stat().st_ino)

    def test_offline_mount_and_changed_volume_are_not_processed(self):
        self.assertNotIn(care.HOME / ".codex/generated_images", care.IMAGES)
        offline = self.root / "visualizations"
        offline.mkdir(mode=0o500)
        try:
            with patch.object(care, "opened") as handles, patch.object(care, "candidates") as scan:
                care.images(True, (offline,))
                handles.assert_not_called()
                scan.assert_not_called()
        finally:
            offline.chmod(0o700)
        with (
            patch.object(care, "opened", return_value=set()),
            patch.object(care, "image_root", side_effect=[(1, 2), (3, 2)]),
            patch.object(care, "replace") as replace,
        ):
            with self.assertRaises(ValueError):
                care.images(True, (offline,))
            replace.assert_not_called()

    def test_skip_nested_mounts_and_redirected_folders(self):
        import types

        inner = self.root / "mounted"
        inner.mkdir()
        (self.root / "link").symlink_to(inner)
        file = inner / "picture.png"
        file.write_bytes(b"\x89PNG\r\n\x1a\n" + bytes(300000))
        info = inner.lstat()
        original = Path.lstat

        def lstat(path):
            if path == inner:
                return types.SimpleNamespace(st_dev=info.st_dev + 1, st_mode=info.st_mode)
            return original(path)

        with patch.object(Path, "lstat", lstat), patch("time.time", return_value=time.time() + 90000):
            self.assertFalse(care.candidates(self.root))

    def test_trace_guards(self):
        root = self.root / "T"
        root.mkdir()
        trace = root / "instrumentsA12345.ktrace"
        trace.touch()
        report = root / "instrumentsA12345.trace"
        report.touch()
        with (
            patch.object(care, "tempdir", return_value=root),
            patch.object(care, "processes", return_value=set()),
            patch.object(care, "run", return_value="Apple Trace File"),
            patch.object(care, "opened", return_value={str(trace)}) as handles,
        ):
            care.traces(True)
            self.assertTrue(trace.exists())
            with patch("time.time", return_value=time.time() + 8 * care.DAY):
                care.traces(True)
                self.assertTrue(trace.exists())
                handles.return_value = set()
                care.traces(True)
                self.assertFalse(trace.exists())
                self.assertTrue(report.exists())

    def test_install_requires_identity_verified_newer_build_and_idle(self):
        for name in ("old", "new"):
            (self.root / name / "device" / "app" / "entry").mkdir(parents=True)
        for identity, build, valid, busy, expected in [
            (2, 2, True, False, 0),
            (1, 1, True, False, 0),
            (1, 2, False, False, 0),
            (1, 2, True, True, 0),
            (1, 2, True, False, 1),
        ]:

            def entry(path):
                if path.parts[-4] == "old":
                    return care.Entry(path, path, 1, 1, 1, 1)
                return care.Entry(path, path, identity, 1, build, 2)

            with patch.multiple(
                care,
                CACHE=self.root,
                entry=entry,
                processes=set,
                opened=set,
                verified=lambda app: valid,
                occupied=lambda paths, p: busy,
                tree=lambda *args: {"mock": (0, 0, 2)},
            ):
                care.caches(True)
                self.assertEqual((self.root / "old/device/app/entry").exists(), not expected)
                self.assertTrue((self.root / "new/device/app/entry").exists())

    def test_running_simulator_never_processed(self):
        with patch.object(care, "devices", return_value={"device": {"state": "Booted"}}):
            self.assertFalse(care.safe("device", self.root))


if __name__ == "__main__":
    unittest.main()
