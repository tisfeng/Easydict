"""Tests for Sparkle appcast Ed25519 verification, beta promotion, and historical immutability."""
from __future__ import annotations
import base64
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from helpers import appcast_document, appcast_item_xml, build_signed_zip, cached_ed25519_keypair  # noqa: E402
from release_pkg import git_appcast, promote  # noqa: E402
from release_pkg.core import ReleaseError  # noqa: E402

class ReleaseAppcastTests(unittest.TestCase):
    def test_only_latest_beta_can_be_promoted_and_replay_is_unchanged(self):
        with tempfile.TemporaryDirectory() as td:
            feed = Path(td) / "feed.xml"
            feed.write_text(appcast_document(appcast_item_xml("2.30.0", "76", "beta", "100", "sig"),
                                             appcast_item_xml("2.29.0", "75", "", "88", "old"),
                                             appcast_item_xml("2.28.0", "74", "beta", "77", "older")))
            self.assertEqual(git_appcast.find_previous_beta(feed, "2.30.0", "76", "beta"), "")
            with self.assertRaises(ReleaseError):
                promote.stable_feed(feed, "2.29.0")
            self.assertEqual(promote.stable_feed(feed, "2.30.0"), "76")
            stable = feed.read_bytes()
            self.assertEqual(stable.count(b"<sparkle:channel>beta</sparkle:channel>"), 1)
            promote.stable_feed(feed, "2.30.0")
            self.assertEqual(feed.read_bytes(), stable)

    def test_ed25519_verification_beta_promotion_and_tamper_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            archive = root / "Easydict.zip"
            sig_b64, pub_b64 = build_signed_zip(archive, "2.22.0", "64", "13.0")
            notes_file = root / "2.22.0.md"
            notes_file.write_text(
                "<!-- release-notes:en:start -->\n# ✨ feat: test\n\n* Change by @tisfeng in [#1](https://github.com/tisfeng/Easydict/pull/1)\n<!-- release-notes:en:end -->\n\n---\n\n"
                "<!-- release-notes:zh:start -->\n# ✨ 新功能：测试\n\n* 变更，由 @tisfeng 贡献于 [#1](https://github.com/tisfeng/Easydict/pull/1)\n<!-- release-notes:zh:end -->\n",
                encoding="utf-8",
            )
            orig = root / "orig.xml"
            orig.write_text(appcast_document(appcast_item_xml("2.21.0", "63", "beta", "10", "old"), appcast_item_xml("2.20.0", "62", "", "10", "old2")), encoding="utf-8")
            cand = root / "cand.xml"
            cand.write_text(appcast_document(appcast_item_xml("2.22.0", "64", "beta", str(archive.stat().st_size), sig_b64), appcast_item_xml("2.21.0", "63", "beta", "10", "old"), appcast_item_xml("2.20.0", "62", "", "10", "old2")), encoding="utf-8")
            git_appcast.set_release_notes_link(cand, "2.22.0", "64", "https://github.com/tisfeng/Easydict/releases/tag/2.22.0", notes_file)
            prev = git_appcast.find_previous_beta(cand, "2.22.0", "64", "beta")
            self.assertEqual(prev, "2.21.0")
            git_appcast.promote_previous_beta(cand, "2.22.0", "64", prev)
            kwargs = dict(
                original=orig, appcast=cand, archive=archive, version="2.22.0", build="64", channel="beta",
                release_notes_url="https://github.com/tisfeng/Easydict/releases/tag/2.22.0", notes_file=notes_file,
                download_url="https://github.com/tisfeng/Easydict/releases/download/2.22.0/Easydict.zip",
                expected_public_key=pub_b64, previous_beta_version="2.21.0",
            )
            git_appcast.validate_appcast(**kwargs)
            # Reject wrong public key, forged sig, and unexpected modification to old item
            with self.assertRaises(ReleaseError):
                git_appcast.validate_appcast(**{**kwargs, "expected_public_key": base64.b64encode(b"x" * 32).decode("ascii")})
            bad = root / "bad.xml"
            bad.write_text(cand.read_text(encoding="utf-8").replace(sig_b64, base64.b64encode(b"\x00" * 64).decode("ascii")), encoding="utf-8")
            with self.assertRaises(ReleaseError):
                git_appcast.validate_appcast(**{**kwargs, "appcast": bad})
            bad2 = root / "bad2.xml"
            bad2.write_text(cand.read_text(encoding="utf-8").replace(">62<", ">99<"), encoding="utf-8")
            with self.assertRaises(ReleaseError):
                git_appcast.validate_appcast(**{**kwargs, "appcast": bad2})
            # Real Ed25519 rejects tampered archive
            archive.write_bytes(archive.read_bytes() + b"tamper")
            with self.assertRaises(ReleaseError):
                git_appcast.verify_ed25519_signature(archive, sig_b64, pub_b64)
            _ = cached_ed25519_keypair()
if __name__ == "__main__":
    unittest.main()
