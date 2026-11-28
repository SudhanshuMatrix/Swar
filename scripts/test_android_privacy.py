#!/usr/bin/env python3
"""Host-only privacy packaging regressions; no Flutter or Android SDK needed."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

from configure_android_privacy import (
    ANDROID_NAMESPACE,
    REPOSITORY_ROOT,
    RULE_FILES,
    configure_android_privacy,
)


DOMAINS = {
    "root", "file", "database", "sharedpref", "external",
    "device_root", "device_file", "device_database", "device_sharedpref",
}


class AndroidPrivacyTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="swar-android-privacy-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.manifest = self.directory / "AndroidManifest.xml"

    def write_manifest(self, attributes=""):
        self.manifest.write_text(
            f'''<manifest xmlns:android="{ANDROID_NAMESPACE}"
                xmlns:tools="http://schemas.android.com/tools">
                <!-- Preserve generated playback declarations. -->
                <uses-permission android:name="android.permission.INTERNET" />
                <application android:label="Swar" {attributes}>
                    <activity android:name=".MainActivity" android:exported="true" />
                    <service android:name="com.ryanheise.audioservice.AudioService"
                        android:exported="true" tools:ignore="Instantiatable" />
                </application>
            </manifest>''',
            encoding="utf-8",
        )

    def application(self):
        return ET.parse(self.manifest).getroot().find("application")

    def test_replaces_existing_backup_settings_without_removing_playback(self):
        self.write_manifest('''android:allowBackup="true"
            android:fullBackupContent="@xml/old_rules"
            android:dataExtractionRules="@xml/old_extraction_rules"
            android:usesCleartextTraffic="false"''')
        configure_android_privacy(self.directory)
        application = self.application()
        namespace = f"{{{ANDROID_NAMESPACE}}}"
        self.assertEqual(application.get(namespace + "allowBackup"), "false")
        self.assertEqual(application.get(namespace + "fullBackupContent"),
                         "@xml/swar_backup_rules")
        self.assertEqual(application.get(namespace + "dataExtractionRules"),
                         "@xml/swar_data_extraction_rules")
        self.assertEqual(application.get(namespace + "usesCleartextTraffic"), "false")
        self.assertIsNotNone(application.find("activity"))
        self.assertIsNotNone(application.find("service"))
        self.assertIsNotNone(ET.parse(self.manifest).getroot().find("uses-permission"))
        self.assertIn("Preserve generated playback declarations", self.manifest.read_text())
        self.assertIn("tools:ignore", self.manifest.read_text())

    def test_fresh_manifest_gets_backup_opt_out(self):
        self.write_manifest()
        configure_android_privacy(self.directory)
        self.assertEqual(self.application().get(f"{{{ANDROID_NAMESPACE}}}allowBackup"),
                         "false")

    def test_legacy_and_modern_rules_exclude_every_appdata_domain(self):
        self.write_manifest()
        configure_android_privacy(self.directory)
        xml = self.directory / "res" / "xml"
        legacy = ET.parse(xml / "swar_backup_rules.xml").getroot()
        modern = ET.parse(xml / "swar_data_extraction_rules.xml").getroot()
        self.assertEqual(legacy.tag, "full-backup-content")
        self.assertEqual(modern.tag, "data-extraction-rules")
        self.assertEqual({element.tag for element in modern},
                         {"cloud-backup", "device-transfer"})
        for mode in [legacy, modern.find("cloud-backup"), modern.find("device-transfer")]:
            with self.subTest(mode=mode.tag):
                self.assertEqual(mode.findall("include"), [])
                exclusions = mode.findall("exclude")
                self.assertEqual(len(exclusions), len(DOMAINS))
                self.assertEqual({rule.get("domain") for rule in exclusions}, DOMAINS)
                self.assertTrue(all(rule.get("path") == "." for rule in exclusions))
        for name in RULE_FILES:
            self.assertEqual((xml / name).read_bytes(),
                             (REPOSITORY_ROOT / "packaging" / "android" / name).read_bytes())

    def test_repeat_run_is_byte_idempotent_and_does_not_rewrite_files(self):
        self.write_manifest('android:allowBackup="true"')
        configure_android_privacy(self.directory)
        generated = [self.manifest, *[
            self.directory / "res" / "xml" / name for name in RULE_FILES]]
        before = {path: path.read_bytes() for path in generated}
        known_time = 1_600_000_000_000_000_000
        for path in generated:
            os.utime(path, ns=(known_time, known_time))
        configure_android_privacy(self.directory)
        for path in generated:
            self.assertEqual(path.read_bytes(), before[path])
            self.assertEqual(path.stat().st_mtime_ns, known_time)

    def test_invalid_manifest_fails_before_writing_any_rules(self):
        self.manifest.write_text("<manifest />", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "exactly one application"):
            configure_android_privacy(self.directory)
        self.assertFalse((self.directory / "res").exists())
        self.assertEqual(self.manifest.read_text(), "<manifest />")

    def test_cli_runs_independently_of_working_directory(self):
        self.write_manifest()
        result = subprocess.run(
            [sys.executable, str(REPOSITORY_ROOT / "scripts" /
                                 "configure_android_privacy.py"), str(self.directory)],
            cwd=self.directory,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.application().get(f"{{{ANDROID_NAMESPACE}}}allowBackup"),
                         "false")


if __name__ == "__main__":
    unittest.main()
