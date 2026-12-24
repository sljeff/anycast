#!/usr/bin/env python3
"""Validate real-device app configuration before building or installing.

The simulator can run with synthetic configuration, but a physical-device
build needs the real Firebase plist, the RevenueCat key and a Google callback
URL scheme that agrees with the built app's Info.plist. Fail closed and never
print secret values.
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
from pathlib import Path


def fail(message: str) -> None:
    print(f"device config check failed: {message}", file=sys.stderr)
    raise SystemExit(1)


def load_plist(path: Path, label: str) -> dict:
    if not path.is_file():
        fail(f"missing {label}")
    try:
        value = plistlib.loads(path.read_bytes())
    except Exception:
        fail(f"invalid {label}")
    if not isinstance(value, dict):
        fail(f"invalid {label}")
    return value


def non_empty_string(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


def validate_secrets(path: Path, label: str = "Secrets.plist") -> None:
    secrets = load_plist(path, label)
    if not non_empty_string(secrets.get("PURCHASES_IOS_API_KEY")):
        fail("Secrets.plist is missing a non-empty PURCHASES_IOS_API_KEY")


def validate_google(
    path: Path,
    expected_bundle_id: str,
    callback_schemes: set[str],
    label: str = "GoogleService-Info.plist",
) -> None:
    google = load_plist(path, label)
    bundle_id = google.get("BUNDLE_ID")
    if not non_empty_string(bundle_id):
        fail("GoogleService-Info.plist is missing BUNDLE_ID")
    if bundle_id != expected_bundle_id:
        fail("GoogleService-Info.plist BUNDLE_ID does not match the app bundle ID")
    reversed_client_id = google.get("REVERSED_CLIENT_ID")
    if not non_empty_string(reversed_client_id):
        fail("GoogleService-Info.plist is missing REVERSED_CLIENT_ID")
    if reversed_client_id not in callback_schemes:
        fail("GoogleService-Info.plist callback does not match the app URL scheme")


def project_callback_schemes(project_yml: Path) -> set[str]:
    if not project_yml.is_file():
        fail("missing project.yml")
    text = project_yml.read_text(encoding="utf-8")
    return set(
        re.findall(
            r"^\s*-\s*(com\.googleusercontent\.apps\.[A-Za-z0-9._-]+)\s*$",
            text,
            flags=re.MULTILINE,
        )
    )


def validate_source(resources_dir: Path, project_yml: Path, bundle_id: str) -> None:
    schemes = project_callback_schemes(project_yml)
    if not schemes:
        fail("project.yml has no Google callback URL scheme")
    validate_secrets(resources_dir / "Secrets.plist")
    validate_google(
        resources_dir / "GoogleService-Info.plist",
        expected_bundle_id=bundle_id,
        callback_schemes=schemes,
    )


def validate_app(app_dir: Path) -> None:
    info_path = app_dir / "Info.plist"
    info = load_plist(info_path, "app Info.plist")
    bundle_id = info.get("CFBundleIdentifier")
    if not non_empty_string(bundle_id):
        fail("app Info.plist is missing CFBundleIdentifier")
    url_types = info.get("CFBundleURLTypes")
    if not isinstance(url_types, list):
        fail("app Info.plist is missing CFBundleURLTypes")
    schemes: set[str] = set()
    for entry in url_types:
        if not isinstance(entry, dict):
            continue
        raw = entry.get("CFBundleURLSchemes")
        if isinstance(raw, list):
            schemes.update(item for item in raw if isinstance(item, str) and item)
    if not schemes:
        fail("app Info.plist has no URL schemes")
    validate_secrets(app_dir / "Secrets.plist", "bundled Secrets.plist")
    validate_google(
        app_dir / "GoogleService-Info.plist",
        expected_bundle_id=bundle_id,
        callback_schemes=schemes,
        label="bundled GoogleService-Info.plist",
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="built app bundle to validate")
    parser.add_argument("--bundle-id", help="expected product bundle identifier")
    parser.add_argument(
        "--resources-dir",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "Anycast" / "Resources",
        help="source resources directory (source mode)",
    )
    parser.add_argument(
        "--project-yml",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "project.yml",
        help="xcodegen manifest for the expected callback URL scheme",
    )
    args = parser.parse_args()
    if args.app is not None:
        validate_app(args.app)
    elif args.bundle_id:
        validate_source(args.resources_dir, args.project_yml, args.bundle_id)
    else:
        parser.error("provide --app or --bundle-id")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
