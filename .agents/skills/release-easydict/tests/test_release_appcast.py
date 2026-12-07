#!/usr/bin/env python3
"""In-process behavior and real Ed25519 signature tests for Sparkle appcast transitions."""

from __future__ import annotations

import html
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
from release_pkg import appcast  # noqa: E402
from release_pkg.core import ReleaseError  # noqa: E402


class ReleaseAppcastTests(unittest.TestCase):
    def _make_pair(self, tmp: Path, *, channel: str = "beta", prev_channel: str = "beta", min_sys: str = "13.0") -> tuple[Path, Path, Path, Path, str]:
        zip_path = tmp / "Easydict.zip"
        sig_b64, pub_b64 = helpers.build_signed_zip(zip_path, version="2.22.0", build="64", min_sys=min_sys)
        notes_file = tmp / "2.22.0.md"
        notes_file.write_text("## What's Changed\n\n* Added [item](https://example.com) and https://example.org/docs.\n", encoding="utf-8")
        orig = tmp / "orig.xml"
        cand = tmp / "cand.xml"
        orig.write_text(
            helpers.appcast_document(
                helpers.appcast_item_xml("2.21.0", "63", prev_channel, "10", "prevsig"),
                helpers.appcast_item_xml("2.20.0", "62", "", "10", "oldersig"),
            ),
            encoding="utf-8",
        )
        cand.write_text(
            helpers.appcast_document(
                helpers.appcast_item_xml("2.22.0", "64", channel, str(zip_path.stat().st_size), sig_b64),
                helpers.appcast_item_xml("2.21.0", "63", prev_channel, "10", "prevsig"),
                helpers.appcast_item_xml("2.20.0", "62", "", "10", "oldersig"),
            ),
            encoding="utf-8",
        )
        return orig, cand, zip_path, notes_file, pub_b64

    def test_previous_beta_promotion_and_idempotency(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            orig, cand, zip_path, notes_file, pub_b64 = self._make_pair(tmp)
            appcast.set_release_notes_link(cand, "2.22.0", "64", "https://github.com/tisfeng/Easydict/releases/tag/2.22.0", notes_file, SCRIPTS_DIR)
            prev = appcast.find_previous_beta(cand, "2.22.0", "64", "beta")
            self.assertEqual(prev, "2.21.0")
            appcast.promote_previous_beta(cand, "2.22.0", "64", prev)
            appcast.promote_previous_beta(cand, "2.22.0", "64", prev)
            appcast.validate_appcast(
                original=orig, appcast=cand, archive=zip_path, version="2.22.0", build="64", channel="beta",
                release_notes_url="https://github.com/tisfeng/Easydict/releases/tag/2.22.0",
                notes_file=notes_file, download_url="https://github.com/tisfeng/Easydict/releases/download/2.22.0/Easydict.zip",
                expected_public_key=pub_b64, previous_beta_version="2.21.0", script_dir=SCRIPTS_DIR,
            )
            self.assertEqual(appcast.find_previous_beta(cand, "2.22.0", "64", "stable"), "")

    def test_rejects_old_item_mutation_and_description_drift(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            orig, cand, zip_path, notes_file, pub_b64 = self._make_pair(tmp, prev_channel="")
            appcast.set_release_notes_link(cand, "2.22.0", "64", "https://github.com/tisfeng/Easydict/releases/tag/2.22.0", notes_file, SCRIPTS_DIR)
            common_kw = dict(
                original=orig, appcast=cand, archive=zip_path, version="2.22.0", build="64", channel="beta",
                release_notes_url="https://github.com/tisfeng/Easydict/releases/tag/2.22.0",
                notes_file=notes_file, download_url="https://github.com/tisfeng/Easydict/releases/download/2.22.0/Easydict.zip",
                expected_public_key=pub_b64, script_dir=SCRIPTS_DIR,
            )
            mutated = cand.read_text(encoding="utf-8").replace("oldersig", "tampered")
            cand.write_text(mutated, encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "unexpected change to old appcast item"):
                appcast.validate_appcast(**common_kw)
            cand.write_text(mutated.replace("tampered", "oldersig"), encoding="utf-8")
            notes_file.write_text("## What's Changed\n\n* Drifted line\n", encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "release notes description"):
                appcast.validate_appcast(**common_kw)

    def test_set_description_and_html_preservation(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            _, cand, _, notes_file, _ = self._make_pair(tmp)
            notes_file.write_text("## Notes\n\n- ![shot](https://img.example/a.png)\n- `https://raw.example` and https://plain.example/x\n", encoding="utf-8")
            appcast.set_release_notes_description(cand, "2.22.0", "64", notes_file, SCRIPTS_DIR)
            desc = ET.parse(cand).getroot().find("./channel/item/description")
            assert desc is not None and desc.text is not None
            unescaped = html.unescape(desc.text)
            self.assertIn('<img alt="shot" src="https://img.example/a.png"', unescaped)
            self.assertIn("<code>https://raw.example</code>", unescaped)
            self.assertIn('<a href="https://plain.example/x">https://plain.example/x</a>', unescaped)

    def test_real_ed25519_forged_sig_tampered_zip_key_and_min_sys_checks(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            orig, cand, zip_path, notes_file, pub_b64 = self._make_pair(tmp, min_sys="14.0")
            appcast.set_release_notes_link(cand, "2.22.0", "64", "https://github.com/tisfeng/Easydict/releases/tag/2.22.0", notes_file, SCRIPTS_DIR)
            appcast.promote_previous_beta(cand, "2.22.0", "64", "2.21.0")
            common_kw = dict(
                original=orig, appcast=cand, archive=zip_path, version="2.22.0", build="64", channel="beta",
                release_notes_url="https://github.com/tisfeng/Easydict/releases/tag/2.22.0",
                notes_file=notes_file, download_url="https://github.com/tisfeng/Easydict/releases/download/2.22.0/Easydict.zip",
                expected_public_key=pub_b64, previous_beta_version="2.21.0", script_dir=SCRIPTS_DIR,
            )
            with self.assertRaisesRegex(ReleaseError, "minimum system version"):
                appcast.validate_appcast(**common_kw)
            cand.write_text(cand.read_text(encoding="utf-8").replace(">13.0<", ">14.0<", 1), encoding="utf-8")
            appcast.validate_appcast(**common_kw)
            with self.assertRaisesRegex(ReleaseError, "Sparkle public key"):
                appcast.validate_appcast(**{**common_kw, "expected_public_key": "AAAA"})
            orig_xml = cand.read_text(encoding="utf-8")
            marker = 'sparkle:edSignature="'
            idx = orig_xml.index(marker) + len(marker)
            cand_forged = tmp / "forged.xml"
            cand_forged.write_text(orig_xml[:idx] + ("B" if orig_xml[idx] != "B" else "C") + orig_xml[idx + 1 :], encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "signature verification failed"):
                appcast.validate_appcast(**{**common_kw, "appcast": cand_forged})
            with zip_path.open("ab") as fh:
                fh.write(b"\x00")
            cand.write_text(orig_xml.replace(f'length="{zip_path.stat().st_size - 1}"', f'length="{zip_path.stat().st_size}"'), encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "signature verification failed"):
                appcast.validate_appcast(**common_kw)

    def test_bilingual_descriptions_xml_lang_and_validation(self) -> None:
        bilingual_md = (
            "<!-- release-notes:en:start -->\n"
            "# ✨ feat: bilingual update\n\n"
            "## What's Changed\n\n"
            "* Added bilingual notes by @alice in [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n"
            "<!-- release-notes:en:end -->\n\n---\n\n"
            "<!-- release-notes:zh:start -->\n"
            "# ✨ 新功能：双语更新\n\n"
            "## 更新内容\n\n"
            "* 新增双语更新日志，由 @alice 贡献于 [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n"
            "<!-- release-notes:zh:end -->\n"
        )
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            orig, cand, zip_path, notes_file, pub_b64 = self._make_pair(tmp)
            notes_file.write_text(bilingual_md, encoding="utf-8")
            appcast.set_release_notes_link(cand, "2.22.0", "64", "https://github.com/tisfeng/Easydict/releases/tag/2.22.0", notes_file, SCRIPTS_DIR)
            appcast.promote_previous_beta(cand, "2.22.0", "64", "2.21.0")
            xml_text = cand.read_text(encoding="utf-8")
            self.assertIn('<description xml:lang="en">', xml_text)
            self.assertIn('<description xml:lang="zh-Hans">', xml_text)
            self.assertIn('<description xml:lang="zh-Hant">', xml_text)
            self.assertNotIn("ns0:", xml_text)
            if shutil.which("xmllint"):
                res = subprocess.run(["xmllint", "--noout", str(cand)], capture_output=True, text=True, check=False)
                self.assertEqual(res.returncode, 0, res.stderr)

            common_kw = dict(
                original=orig, appcast=cand, archive=zip_path, version="2.22.0", build="64", channel="beta",
                release_notes_url="https://github.com/tisfeng/Easydict/releases/tag/2.22.0",
                notes_file=notes_file, download_url="https://github.com/tisfeng/Easydict/releases/download/2.22.0/Easydict.zip",
                expected_public_key=pub_b64, previous_beta_version="2.21.0", script_dir=SCRIPTS_DIR,
            )
            appcast.validate_appcast(**common_kw)

            # Reject missing zh-Hant, wrong xml:lang order, unqualified description in multi-node item, and zh-Hant HTML drift
            cand_missing_hant = tmp / "missing-hant.xml"
            cand_missing_hant.write_text(
                xml_text.replace('<description xml:lang="zh-Hant">', '<!-- removed -->').replace(
                    xml_text.split('<description xml:lang="zh-Hant">')[1].split("</description>")[0] + "</description>",
                    "",
                    1,
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ReleaseError, "release notes description"):
                appcast.validate_appcast(**{**common_kw, "appcast": cand_missing_hant})

            cand_unqualified = tmp / "unqualified.xml"
            cand_unqualified.write_text(xml_text.replace('<description xml:lang="en">', "<description>", 1), encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "explicit xml:lang"):
                appcast.validate_appcast(**{**common_kw, "appcast": cand_unqualified})

            cand_reordered = tmp / "reordered.xml"
            cand_reordered.write_text(
                xml_text.replace('<description xml:lang="en">', '<description xml:lang="TMP_EN">', 1)
                .replace('<description xml:lang="zh-Hans">', '<description xml:lang="en">', 1)
                .replace('<description xml:lang="TMP_EN">', '<description xml:lang="zh-Hans">', 1),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ReleaseError, "release notes description"):
                appcast.validate_appcast(**{**common_kw, "appcast": cand_reordered})

            cand_drifted_hant = tmp / "drifted-hant.xml"
            parts = xml_text.split('<description xml:lang="zh-Hant">')
            cand_drifted_hant.write_text(
                parts[0] + '<description xml:lang="zh-Hant">' + parts[1].replace("双语更新", "篡改内容", 1),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ReleaseError, "release notes description"):
                appcast.validate_appcast(**{**common_kw, "appcast": cand_drifted_hant})


if __name__ == "__main__":
    unittest.main()
