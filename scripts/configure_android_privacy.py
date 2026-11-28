#!/usr/bin/env python3
"""Keep generated Android app data out of platform backup and D2D transfer.

The generated Android folder is not tracked. Run this after flutter create;
prepare_platforms.sh does so automatically for Android builds.
"""

import argparse
from pathlib import Path
import xml.etree.ElementTree as ET


ANDROID_NAMESPACE = "http://schemas.android.com/apk/res/android"
REPOSITORY_ROOT = Path(__file__).resolve().parents[1]
RULE_FILES = ("swar_backup_rules.xml", "swar_data_extraction_rules.xml")


def _write_if_changed(path: Path, content: bytes) -> None:
    if path.exists() and path.read_bytes() == content:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)


def configure_android_privacy(main_directory: Path) -> None:
    """Update one generated src/main tree without changing other app settings."""
    main_directory = Path(main_directory)
    manifest = main_directory / "AndroidManifest.xml"
    # Preserve meaningful namespace prefixes (android/tools) and XML comments.
    for _, (prefix, uri) in ET.iterparse(manifest, events=("start-ns",)):
        ET.register_namespace(prefix or "", uri)
    parser = ET.XMLParser(target=ET.TreeBuilder(insert_comments=True))
    tree = ET.parse(manifest, parser=parser)
    applications = tree.getroot().findall("application")
    if len(applications) != 1:
        raise ValueError("Android manifest must contain exactly one application")

    # Load both packaged files before modifying the generated platform tree.
    rules = {
        name: (REPOSITORY_ROOT / "packaging" / "android" / name).read_bytes()
        for name in RULE_FILES
    }
    application = applications[0]
    application.set(f"{{{ANDROID_NAMESPACE}}}allowBackup", "false")
    application.set(
        f"{{{ANDROID_NAMESPACE}}}fullBackupContent", "@xml/swar_backup_rules"
    )
    application.set(
        f"{{{ANDROID_NAMESPACE}}}dataExtractionRules",
        "@xml/swar_data_extraction_rules",
    )
    content = ET.tostring(tree.getroot(), encoding="utf-8", xml_declaration=True)
    if not content.endswith(b"\n"):
        content += b"\n"
    for name, rule_content in rules.items():
        _write_if_changed(main_directory / "res" / "xml" / name, rule_content)
    _write_if_changed(manifest, content)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "main_directory",
        nargs="?",
        type=Path,
        default=REPOSITORY_ROOT / "android" / "app" / "src" / "main",
        help="generated Android app src/main directory",
    )
    arguments = parser.parse_args()
    try:
        configure_android_privacy(arguments.main_directory)
    except (OSError, ET.ParseError, ValueError) as error:
        parser.exit(1, f"Android privacy configuration failed: {error}\n")


if __name__ == "__main__":
    main()
