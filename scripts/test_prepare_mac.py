# SPDX-License-Identifier: GPL-3.0-only
import hashlib
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import prepare_mac


class MacDistributionTests(unittest.TestCase):
    signer = "Developer ID Application: Example (" + "X" * 10 + ")"

    def test_cannot_use_adhoc_or_development_signing(self):
        for name in ("", "-", "Apple Development: Example"):
            with patch.dict(os.environ, {"POCKETDIVE_SIGNER": name}), self.assertRaises(ValueError):
                prepare_mac.signing_config()

    def test_signature_requires_every_property(self):
        fields = [
            "Authority=" + self.signer,
            "TeamIdentifier=" + "X" * 10,
            "Timestamp=test",
            "CodeDirectory v=20500 flags=0x10000(runtime)",
        ]
        prepare_mac.check_signature("\n".join(fields), self.signer)
        for i in range(len(fields)):
            with self.assertRaises(ValueError):
                prepare_mac.check_signature("\n".join(fields[:i] + fields[i + 1 :]), self.signer)

    @patch("prepare_mac.run")
    @patch("prepare_mac.subprocess.check_output")
    def test_rejected_or_pending_submission_stops_before_staple(self, submit, run):
        for result in [b'{"status":"Invalid"}', b'{"status":"In Progress"}', b"{}"]:
            submit.return_value = result
            with self.assertRaises(ValueError):
                prepare_mac.notarize("test.zip", "test.app", "profile")
            run.assert_not_called()
        submit.return_value = b'{"status":"Accepted"}'
        prepare_mac.notarize("test.zip", "test.app", "profile")
        run.assert_called_once_with("xcrun", "stapler", "staple", "test.app")
        self.assertIn("--keychain-profile", submit.call_args.args[0])

    def test_signed_site_keeps_the_public_source_and_security_links(self):
        files = {
            "Web/index.html": b"site",
            "Web/public/license.txt": b"terms",
            "SECURITY.md": b"contact",
            "Mac/build.sh": b"build",
        }
        modes = {name: 0o100644 for name in files}
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            archive = root / "Pairhop-0.0.0-source.zip"
            prepare_mac.source.write_zip(archive, files, modes)
            downloads = prepare_mac.stage_signed_web(root / "stage", files, modes, archive)
            self.assertEqual(downloads, root / "stage/Web/downloads")
            public = downloads.parent / "public/source"
            self.assertEqual((public / "security.txt").read_bytes(), files["SECURITY.md"])
            self.assertEqual((public / "Pairhop-source.zip").read_bytes(), archive.read_bytes())
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            self.assertEqual((public / "SHA256SUMS.txt").read_text(), f"{digest}  Pairhop-source.zip\n")
            archive.write_bytes(b"different source")
            with self.assertRaisesRegex(ValueError, "Public source differs"):
                prepare_mac.stage_signed_web(root / "other", files, modes, archive)

    @patch("prepare_mac.run")
    def test_assess_download(self, run):
        prepare_mac.assess("test.app")
        self.assertEqual(
            [c.args[0] for c in run.call_args_list], ["xcrun", "spctl", "syspolicy_check"]
        )
