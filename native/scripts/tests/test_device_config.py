import plistlib
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "check_device_config.py"
BUNDLE_ID = "com.kindjeff.anycast"
CALLBACK = "com.googleusercontent.apps.123456-abcdef"


def write_plist(path: Path, value: dict) -> None:
    path.write_bytes(plistlib.dumps(value))


class DeviceConfigCheckTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.resources = self.root / "Resources"
        self.resources.mkdir()
        self.project = self.root / "project.yml"
        self.project.write_text(
            "info:\n  properties:\n    CFBundleURLTypes:\n"
            "      - CFBundleURLSchemes:\n"
            f"          - {CALLBACK}\n",
            encoding="utf-8",
        )
        write_plist(
            self.resources / "GoogleService-Info.plist",
            {"BUNDLE_ID": BUNDLE_ID, "REVERSED_CLIENT_ID": CALLBACK},
        )
        write_plist(
            self.resources / "Secrets.plist",
            {"PURCHASES_IOS_API_KEY": "appl_test_public_key"},
        )

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_source(self, bundle_id: str = BUNDLE_ID) -> subprocess.CompletedProcess:
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--resources-dir",
                str(self.resources),
                "--project-yml",
                str(self.project),
                "--bundle-id",
                bundle_id,
            ],
            capture_output=True,
            text=True,
        )

    def test_valid_source_config_passes(self) -> None:
        result = self.run_source()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_google_plist_fails(self) -> None:
        (self.resources / "GoogleService-Info.plist").unlink()
        result = self.run_source()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GoogleService-Info.plist", result.stderr)

    def test_missing_secrets_plist_fails(self) -> None:
        (self.resources / "Secrets.plist").unlink()
        result = self.run_source()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Secrets.plist", result.stderr)

    def test_empty_secrets_key_fails(self) -> None:
        write_plist(self.resources / "Secrets.plist", {"PURCHASES_IOS_API_KEY": "  "})
        result = self.run_source()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PURCHASES_IOS_API_KEY", result.stderr)

    def test_bundle_id_mismatch_fails(self) -> None:
        result = self.run_source("com.kindjeff.anycast.dev")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BUNDLE_ID", result.stderr)

    def test_callback_mismatch_fails(self) -> None:
        write_plist(
            self.resources / "GoogleService-Info.plist",
            {"BUNDLE_ID": BUNDLE_ID, "REVERSED_CLIENT_ID": "com.googleusercontent.apps.other"},
        )
        result = self.run_source()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("callback", result.stderr)

    def make_app(self) -> Path:
        app = self.root / f"Anycast-{uuid.uuid4().hex}.app"
        app.mkdir()
        write_plist(
            app / "Info.plist",
            {
                "CFBundleIdentifier": BUNDLE_ID,
                "CFBundleURLTypes": [
                    {"CFBundleURLSchemes": [CALLBACK]},
                ],
            },
        )
        write_plist(
            app / "GoogleService-Info.plist",
            {"BUNDLE_ID": BUNDLE_ID, "REVERSED_CLIENT_ID": CALLBACK},
        )
        write_plist(
            app / "Secrets.plist",
            {"PURCHASES_IOS_API_KEY": "appl_test_public_key"},
        )
        return app

    def test_valid_app_bundle_passes(self) -> None:
        app = self.make_app()
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--app", str(app)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_app_bundle_missing_files_bundle_mismatch_or_callback_fails(self) -> None:
        cases = []
        app = self.make_app()
        (app / "Secrets.plist").unlink()
        cases.append((app, "Secrets.plist"))

        app = self.make_app()
        write_plist(
            app / "GoogleService-Info.plist",
            {"BUNDLE_ID": "com.kindjeff.anycast.other", "REVERSED_CLIENT_ID": CALLBACK},
        )
        cases.append((app, "BUNDLE_ID"))

        app = self.make_app()
        write_plist(
            app / "GoogleService-Info.plist",
            {"BUNDLE_ID": BUNDLE_ID, "REVERSED_CLIENT_ID": "com.googleusercontent.apps.other"},
        )
        cases.append((app, "callback"))

        for app_dir, needle in cases:
            result = subprocess.run(
                [sys.executable, str(SCRIPT), "--app", str(app_dir)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0, needle)
            self.assertIn(needle, result.stderr)


if __name__ == "__main__":
    unittest.main()
