#!/usr/bin/env python3
"""Behavior tests for Easydict Sparkle appcast transitions."""

from __future__ import annotations

import base64
import hashlib
import html
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "release-appcast.py"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def find_rawin_openssl() -> str:
    configured = os.environ.get("OPENSSL_BIN", "").strip()
    candidates = (
        [configured]
        if configured
        else [
            "/opt/homebrew/bin/openssl",
            "/opt/homebrew/opt/openssl@3/bin/openssl",
            shutil.which("openssl") or "",
        ]
    )
    for candidate in candidates:
        if not candidate:
            continue
        try:
            probe = subprocess.run(
                [candidate, "pkeyutl", "-help"],
                check=False,
                capture_output=True,
                text=True,
            )
        except OSError:
            continue
        if "-rawin" in f"{probe.stdout}\n{probe.stderr}":
            return candidate
    raise RuntimeError("OpenSSL with Ed25519 pkeyutl -rawin support is required for tests")


OPENSSL_BIN = find_rawin_openssl()


def generate_ed25519_keypair(directory: Path) -> tuple[Path, str]:
    private_key = directory / "ed25519-priv.pem"
    public_der = directory / "ed25519-pub.der"
    subprocess.run(
        [OPENSSL_BIN, "genpkey", "-algorithm", "ED25519", "-out", str(private_key)],
        check=True,
        capture_output=True,
    )
    subprocess.run(
        [
            OPENSSL_BIN,
            "pkey",
            "-in",
            str(private_key),
            "-pubout",
            "-outform",
            "DER",
            "-out",
            str(public_der),
        ],
        check=True,
        capture_output=True,
    )
    raw_public = public_der.read_bytes()[-32:]
    return private_key, base64.b64encode(raw_public).decode("ascii")


def build_signed_zip(
    archive_path: Path,
    private_key: Path,
    public_key_b64: str,
    *,
    min_system_version: str = "13.0",
) -> str:
    plist_bytes = plistlib.dumps(
        {
            "CFBundleShortVersionString": "2.22.0",
            "CFBundleVersion": "64",
            "LSMinimumSystemVersion": min_system_version,
            "SUPublicEDKey": public_key_b64,
        }
    )
    with zipfile.ZipFile(archive_path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("Easydict.app/Contents/Info.plist", plist_bytes)
        archive.writestr("Easydict.app/Contents/MacOS/Easydict", b"binary")
    sig_path = archive_path.with_suffix(".sig")
    subprocess.run(
        [
            OPENSSL_BIN,
            "pkeyutl",
            "-sign",
            "-rawin",
            "-inkey",
            str(private_key),
            "-in",
            str(archive_path),
            "-out",
            str(sig_path),
        ],
        check=True,
        capture_output=True,
    )
    return base64.b64encode(sig_path.read_bytes()).decode("ascii")


def appcast_item(
    version: str,
    build: str,
    channel: str = "",
    *,
    min_system_version: str = "13.0",
    length: str = "3",
    ed_signature: str = "signature",
) -> str:
    channel_element = (
        f"<sparkle:channel>{channel}</sparkle:channel>" if channel else ""
    )
    return f"""
        <item>
            <title>{version}</title>
            {channel_element}
            <pubDate>Sun, 23 Aug 2026 00:00:00 +0800</pubDate>
            <sparkle:version>{build}</sparkle:version>
            <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
            <sparkle:releaseNotesLink>https://example.com/{version}</sparkle:releaseNotesLink>
            <sparkle:minimumSystemVersion>{min_system_version}</sparkle:minimumSystemVersion>
            <enclosure url="https://example.com/{version}/Easydict.zip"
                length="{length}" type="application/octet-stream"
                sparkle:edSignature="{ed_signature}" />
        </item>
    """


def appcast_document(*items: str) -> str:
    return f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">
    <channel>
        <title>Easydict</title>
        {''.join(items)}
    </channel>
</rss>
"""


class ReleaseAppcastTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary_directory.name)
        self.original = self.directory / "original.xml"
        self.candidate = self.directory / "candidate.xml"
        self.archive = self.directory / "Easydict.zip"
        self.notes = self.directory / "2.22.0.md"
        self.private_key, self.public_key_b64 = generate_ed25519_keypair(
            self.directory
        )
        self.signature_b64 = build_signed_zip(
            self.archive,
            self.private_key,
            self.public_key_b64,
        )
        self.archive_length = str(self.archive.stat().st_size)
        self.notes.write_text(
            "## What's Changed\n* feat: test feature in https://example.com/pr/1\n",
            encoding="UTF-8",
        )
        self.original.write_text(
            appcast_document(
                appcast_item("2.21.0", "63", "beta"),
                appcast_item("2.20.0", "62"),
            ),
            encoding="UTF-8",
        )
        self.candidate.write_text(
            appcast_document(
                appcast_item(
                    "2.22.0",
                    "64",
                    "beta",
                    length=self.archive_length,
                    ed_signature=self.signature_b64,
                ),
                appcast_item("2.21.0", "63", "beta"),
                appcast_item("2.20.0", "62"),
            ),
            encoding="UTF-8",
        )
        populated = self.run_script(
            "set-link",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
        )
        if populated.returncode != 0:
            self.fail(populated.stderr)

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def run_script(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(SCRIPT), *arguments],
            check=False,
            capture_output=True,
            text=True,
        )

    def validate(
        self,
        previous_beta_version: str = "",
        *,
        expected_public_key: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        arguments = [
            "validate",
            "--original",
            str(self.original),
            "--appcast",
            str(self.candidate),
            "--archive",
            str(self.archive),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--channel",
            "beta",
            "--release-notes-url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
            "--download-url",
            "https://example.com/2.22.0/Easydict.zip",
            "--expected-public-key",
            self.public_key_b64 if expected_public_key is None else expected_public_key,
        ]
        if previous_beta_version:
            arguments.extend(
                ["--previous-beta-version", previous_beta_version]
            )
        return self.run_script(*arguments)

    def test_promotes_only_the_previous_beta_and_is_idempotent(self) -> None:
        initial_validation = self.validate()
        self.assertEqual(
            initial_validation.returncode,
            0,
            initial_validation.stderr,
        )

        result = self.run_script(
            "find-previous-beta",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--channel",
            "beta",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "2.21.0")

        promote_arguments = [
            "promote-previous-beta",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--previous-version",
            "2.21.0",
        ]
        first_promotion = self.run_script(*promote_arguments)
        second_promotion = self.run_script(*promote_arguments)
        self.assertEqual(first_promotion.returncode, 0, first_promotion.stderr)
        self.assertEqual(second_promotion.returncode, 0, second_promotion.stderr)

        tree = ET.parse(self.candidate)
        channels = {
            item.find(f"{{{SPARKLE_NS}}}shortVersionString").text:
                item.find(f"{{{SPARKLE_NS}}}channel")
            for item in tree.getroot().findall("./channel/item")
        }
        self.assertEqual(channels["2.22.0"].text, "beta")
        self.assertIsNone(channels["2.21.0"])
        self.assertIsNone(channels["2.20.0"])

        validation = self.validate("2.21.0")
        self.assertEqual(validation.returncode, 0, validation.stderr)
        unapproved_validation = self.validate()
        self.assertNotEqual(unapproved_validation.returncode, 0)
        self.assertIn(
            "unexpected change to old appcast item",
            unapproved_validation.stderr,
        )

        self.original.write_text(
            self.candidate.read_text(encoding="UTF-8"),
            encoding="UTF-8",
        )
        resumed_validation = self.validate("2.21.0")
        self.assertEqual(
            resumed_validation.returncode,
            0,
            resumed_validation.stderr,
        )

    def test_rejects_other_changes_to_old_items(self) -> None:
        promotion = self.run_script(
            "promote-previous-beta",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--previous-version",
            "2.21.0",
        )
        self.assertEqual(promotion.returncode, 0, promotion.stderr)

        contents = self.candidate.read_text(encoding="UTF-8")
        self.candidate.write_text(
            contents.replace("<title>2.20.0</title>", "<title>changed</title>"),
            encoding="UTF-8",
        )
        validation = self.validate("2.21.0")
        self.assertNotEqual(validation.returncode, 0)
        self.assertIn("unexpected change to old appcast item", validation.stderr)

    def test_stable_release_has_no_beta_predecessor_transition(self) -> None:
        result = self.run_script(
            "find-previous-beta",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--channel",
            "stable",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "")

    def test_set_link_with_notes_file_populates_description(self) -> None:
        result = self.run_script(
            "set-link",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        tree = ET.parse(self.candidate)
        target = tree.getroot().find("./channel/item")
        desc = target.find("description")
        self.assertIsNotNone(desc)
        unescaped_text = html.unescape(desc.text or "")
        self.assertIn("<h2>What's Changed</h2>", unescaped_text)
        self.assertIn("<li>feat: test feature", unescaped_text)

    def test_set_description_changes_only_target_description(self) -> None:
        before = ET.parse(self.candidate)
        before_items = before.getroot().findall("./channel/item")
        before_target = before_items[0]
        before_target.find("description").text = "old description"
        before.write(self.candidate, encoding="UTF-8", xml_declaration=True)
        original = self.candidate.read_bytes()

        result = self.run_script(
            "set-description",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--notes-file",
            str(self.notes),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        candidate_tree = ET.parse(self.candidate)
        candidate_items = candidate_tree.getroot().findall("./channel/item")
        self.assertEqual(len(before_items), len(candidate_items))
        for index, (old, new) in enumerate(zip(before_items, candidate_items)):
            if index == 0:
                self.assertNotEqual(
                    old.findtext("description"),
                    new.findtext("description"),
                )
                old.remove(old.find("description"))
                new.remove(new.find("description"))
            self.assertEqual(
                ET.tostring(old, encoding="UTF-8"),
                ET.tostring(new, encoding="UTF-8"),
            )
        self.assertNotEqual(original, self.candidate.read_bytes())

    def test_set_link_preserves_markdown_links_images_and_code(self) -> None:
        self.notes.write_text(
            """## Details

- Parent
  - Child with https://example.com/path

![Screenshot](https://example.com/image.png)

```swift
let url = "https://example.com/not-a-link"
```
""",
            encoding="UTF-8",
        )
        result = self.run_script(
            "set-link",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        description = (
            ET.parse(self.candidate)
            .getroot()
            .find("./channel/item/description")
        )
        rendered = description.text or ""
        self.assertIn('<img alt="Screenshot" src="https://example.com/image.png">', rendered)
        self.assertNotIn('<a href="https://example.com/image.png"', rendered)
        self.assertIn("<ul>", rendered)
        self.assertIn("<pre><code class=\"language-swift\">", rendered)
        self.assertIn(
            'let url = &quot;https://example.com/not-a-link&quot;',
            rendered,
        )

    def test_validate_rejects_description_drift(self) -> None:
        populated = self.run_script(
            "set-link",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
        )
        self.assertEqual(populated.returncode, 0, populated.stderr)
        self.notes.write_text("## Changed after generation\n", encoding="UTF-8")

        result = self.validate()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("release notes description", result.stderr)

    def test_validate_rejects_forged_signature_and_tampered_archive(self) -> None:
        forged = base64.b64encode(b"f" * 64).decode("ascii")
        contents = self.candidate.read_text(encoding="UTF-8")
        self.candidate.write_text(
            contents.replace(self.signature_b64, forged),
            encoding="UTF-8",
        )
        forged_result = self.validate()
        self.assertNotEqual(forged_result.returncode, 0)
        self.assertIn(
            "Sparkle Ed25519 signature verification failed",
            forged_result.stderr,
        )

        # Restore signature, then tamper archive ZIP byte keeping identical size.
        self.candidate.write_text(contents, encoding="UTF-8")
        raw_zip = bytearray(self.archive.read_bytes())
        raw_zip[-1] ^= 0xFF
        self.archive.write_bytes(bytes(raw_zip))
        tampered_result = self.validate()
        self.assertNotEqual(tampered_result.returncode, 0)
        self.assertIn(
            "Sparkle Ed25519 signature verification failed",
            tampered_result.stderr,
        )

    def test_validate_rejects_mismatched_expected_public_key(self) -> None:
        empty_result = self.validate(expected_public_key="")
        self.assertNotEqual(empty_result.returncode, 0)
        self.assertIn("--expected-public-key must be non-empty", empty_result.stderr)

        wrong_key = base64.b64encode(hashlib.sha256(b"wrong").digest()).decode("ascii")
        result = self.validate(expected_public_key=wrong_key)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Sparkle public key: expected", result.stderr)

    def test_validate_checks_dynamic_minimum_system_version_from_zip(self) -> None:
        sig_14 = build_signed_zip(
            self.archive,
            self.private_key,
            self.public_key_b64,
            min_system_version="14.1",
        )
        self.candidate.write_text(
            appcast_document(
                appcast_item(
                    "2.22.0",
                    "64",
                    "beta",
                    min_system_version="13.0",
                    length=str(self.archive.stat().st_size),
                    ed_signature=sig_14,
                ),
                appcast_item("2.21.0", "63", "beta"),
                appcast_item("2.20.0", "62"),
            ),
            encoding="UTF-8",
        )
        set_link = self.run_script(
            "set-link",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
        )
        self.assertEqual(set_link.returncode, 0, set_link.stderr)

        mismatch = self.validate()
        self.assertNotEqual(mismatch.returncode, 0)
        self.assertIn("minimum system version: expected", mismatch.stderr)

        self.candidate.write_text(
            appcast_document(
                appcast_item(
                    "2.22.0",
                    "64",
                    "beta",
                    min_system_version="14.1",
                    length=str(self.archive.stat().st_size),
                    ed_signature=sig_14,
                ),
                appcast_item("2.21.0", "63", "beta"),
                appcast_item("2.20.0", "62"),
            ),
            encoding="UTF-8",
        )
        set_link = self.run_script(
            "set-link",
            "--appcast",
            str(self.candidate),
            "--version",
            "2.22.0",
            "--build",
            "64",
            "--url",
            "https://example.com/2.22.0",
            "--notes-file",
            str(self.notes),
        )
        self.assertEqual(set_link.returncode, 0, set_link.stderr)
        matched = self.validate()
        self.assertEqual(matched.returncode, 0, matched.stderr)


if __name__ == "__main__":
    unittest.main()
