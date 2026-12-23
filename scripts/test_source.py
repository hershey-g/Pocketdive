# SPDX-License-Identifier: GPL-3.0-only
import hashlib
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import source


class SourceTests(unittest.TestCase):
    def test_private_paths_and_links(self):
        for name in (
            "Web/.env.local",
            "Mac/key.p12",
            "Web/.vercel/project.json",
            "App.xcodeproj/xcuserdata/user",
            "driver.PKG",
            "Pairhop.app/Info.plist",
            "Host/host",
            "dist/output",
            "tests/session.har",
            "../out",
            "/tmp/file",
        ):
            with self.subTest(name=name), self.assertRaises(ValueError):
                source.check_entry(name, 0o100644, b"")
        for mode in (0o120000, 0o160000):
            with self.assertRaises(ValueError):
                source.check_entry("link", mode, b"destination")

    def test_synthetic_secrets_never_appear_in_errors(self):
        token = b"z" * 43
        for prefix in (
            b"#pocket=",
            b"#join=",
            b"%23join%3D",
            b"R1:" + b"127.0.0.1:darwin:",
            b"TURN_HOST_HASHES=",
            b'"TURN_KEY_API_TOKEN": "',
            b"POCKETDIVE_TURN_ACCESS=",
            b"-----BEGIN " + b"PRIVATE KEY-----",
            b"/Users/" + b"tester/",
        ):
            with self.subTest(prefix=prefix), self.assertRaises(ValueError) as error:
                source.check_entry("file", 0o100644, prefix + token)
            self.assertNotIn(token.decode(), str(error.exception))
        source.check_entry("example", 0o100644, b"GET /#join=<placeholder>")

    def test_license_and_metadata_must_agree(self):
        files = {
            name: (source.ROOT / name).read_bytes()
            for name in (
                "LICENSE",
                "Web/public/license.txt",
                "ThirdParty.txt",
                "Web/public/third-party.txt",
                "Web/package.json",
                "Web/package-lock.json",
            )
        }
        source.check_license(files)
        for name in files:
            with self.subTest(name=name), self.assertRaises((ValueError, KeyError)):
                source.check_license({**files, name: b"" if name.endswith(".txt") else b"{}"})

    def test_web_stage_only_serves_matching_source(self):
        files = {
            "Web/index.html": b"app",
            "Web/public/license.txt": b"terms",
            "SECURITY.md": b"contact",
            "Mac/build.sh": b"build script",
        }
        modes = {name: 0o100644 for name in files}
        modes["Mac/build.sh"] = 0o100755
        with tempfile.TemporaryDirectory() as folder:
            stage = Path(folder) / "stage"
            source.stage_web(stage, files, modes)
            self.assertEqual([p.name for p in stage.iterdir()], ["Web"])
            self.assertEqual((stage / "Web/index.html").read_bytes(), b"app")
            public = stage / "Web/public/source"
            self.assertEqual((public / "security.txt").read_bytes(), b"contact")
            archive = public / "Pairhop-source.zip"
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            self.assertEqual((public / "SHA256SUMS.txt").read_text(), f"{digest}  {archive.name}\n")
            with zipfile.ZipFile(archive) as zipped:
                self.assertEqual(sorted(zipped.namelist()), sorted("Pairhop/" + n for n in files))
                for name, data in files.items():
                    self.assertEqual(zipped.read("Pairhop/" + name), data)
            with self.assertRaises(FileExistsError):
                source.stage_web(stage, files, modes)

    def test_only_committed_files_and_modes_survive(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)

            def git(*args):
                return subprocess.check_output(["git", *args], cwd=root)

            git("init", "-q")
            (root / "run.sh").write_bytes(b"original")
            git("add", "--chmod=+x", "run.sh")
            tree = git("write-tree").decode().strip()
            # ls-tree accepts a tree object. No author identity or hooks needed.
            (root / "run.sh").write_bytes(b"edited")
            (root / ".env").write_bytes(b"local")
            with patch.object(source, "ROOT", root), patch.object(source, "check_license"):
                files, modes = source.snapshot(tree)
            one, two = root / "one.zip", root / "two.zip"
            for path in (one, two):
                source.write_zip(path, files, modes)
            self.assertEqual(one.read_bytes(), two.read_bytes())
            with self.assertRaises(FileExistsError):
                source.write_zip(one, files, modes)
            with zipfile.ZipFile(one) as archive:
                self.assertEqual(archive.comment, b"")
                self.assertEqual(archive.namelist(), ["Pairhop/run.sh"])
                self.assertEqual(archive.read("Pairhop/run.sh"), b"original")
                self.assertEqual(archive.infolist()[0].external_attr >> 16, 0o100755)
