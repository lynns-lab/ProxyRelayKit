from __future__ import annotations

import argparse
from contextlib import contextmanager
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import sign_release as release  # noqa: E402


TEAM = "ABCDE12345"
FINGERPRINT = "A" * 40
SUBMISSION = "5e301e35-a541-4b57-898f-c3c0b1d4aa23"
CONFIGURATION = {
    "GITHUB_REPOSITORY": "lynns-lab/ProxyRelayKit", "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_RUN_NUMBER": "23",
    "APPLE_TEAM_ID": TEAM,
}
CI_ENVIRONMENT = {**CONFIGURATION, "GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "self-hosted",
                  "GITHUB_REPOSITORY_ID": "1505440627", "GITHUB_REPOSITORY_OWNER_ID": "350999201",
                  "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_WORKFLOW_SHA": "b" * 40,
                  "GITHUB_WORKFLOW_REF": "lynns-lab/ProxyRelayKit/.github/workflows/release.yml@refs/heads/main",
                  "GITHUB_REF": "refs/heads/main", "GITHUB_SHA": "b" * 40}
def success(stdout=b"", stderr=b""):
    return release.NativeResult(stdout, stderr, 0)


def app_fixture(root: Path) -> Path:
    app = root / release.APP_BUNDLE
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    (contents / "Resources" / "fixture.txt").write_text("test-owned fixture\n")
    (contents / "MacOS" / release.APP_NAME).write_bytes(bytes.fromhex("cffaedfe") + b"fake Mach-O")
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleExecutable": release.APP_NAME, "CFBundleIdentifier": release.APP_IDENTIFIER,
        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "23",
        "ProxyRelayReleaseVersion": "1.2.3",
    }))
    return app


class SigningTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="sign-release-tests-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.input = self.root / "input.dmg"
        self.input.write_bytes(b"test-owned input")
        self.arguments = argparse.Namespace(
            client=self.root / "sign-release.swift", input_dmg=self.input, input_sha256=release.digest(self.input), output_directory=self.root / "output",
            version="v1.2.3-beta.1", source_sha="b" * 40,
        )
        self.environment = mock.patch.dict(os.environ, CI_ENVIRONMENT, clear=True)
        self.environment.start()
        self.addCleanup(self.environment.stop)

    def test_preflight_rejects_mismatches_before_credentials_or_native_commands(self):
        for attribute, value in (
            ("input_sha256", "c" * 64), ("input_sha256", "not-a-hash"),
            ("version", "../../escape"), ("version", "v01.2.3"), ("source_sha", "c" * 40),
            ("source_sha", "b" * 7),
        ):
            with self.subTest(attribute=attribute, value=value), mock.patch.object(
                self.arguments, attribute, value,
            ), mock.patch.object(
                release.NativeTools, "run",
            ) as native:
                with self.assertRaises(release.ReleaseError):
                    release.prepare_release(self.arguments)
                native.assert_not_called()
        for name, value in (
            ("GITHUB_REF", "refs/pull/1/merge"), ("GITHUB_REF", "refs/tags/v1.2.3"),
            ("GITHUB_WORKFLOW_REF", "lynns-lab/ProxyRelayKit/.github/workflows/ci.yml@refs/heads/main"),
            ("GITHUB_WORKFLOW_SHA", "c" * 40), ("GITHUB_EVENT_NAME", "pull_request_target"),
            ("GITHUB_REPOSITORY_ID", "1"), ("GITHUB_REPOSITORY_OWNER_ID", "1"),
            ("RUNNER_ENVIRONMENT", "github-hosted"), ("GITHUB_ACTIONS", "false"), ("GITHUB_SHA", "c" * 40),
        ):
            with self.subTest(name=name), mock.patch.dict(os.environ, {name: value}), mock.patch.object(
                release, "sign_product",
            ) as request:
                with self.assertRaises(release.ReleaseError):
                    release.prepare_release(self.arguments)
                request.assert_not_called()

    def test_previous_output_and_output_diagnostics_are_rejected(self):
        output = self.arguments.output_directory
        output.mkdir()
        previous = output / "old.dmg"
        previous.write_bytes(b"previous artifact")
        with self.assertRaisesRegex(release.ReleaseError, "new or empty"):
            release.preflight(self.arguments)
        self.assertEqual(previous.read_bytes(), b"previous artifact")
        previous.unlink()
        with mock.patch.dict(os.environ, {"RELEASE_DIAGNOSTICS_DIRECTORY": str(output / "diagnostics")}):
            with self.assertRaisesRegex(release.ReleaseError, "outside"):
                release.preflight(self.arguments)

    def test_invalid_native_image_is_rejected_before_credentials(self):
        with mock.patch.object(release.NativeTools, "run", side_effect=release.ReleaseError("invalid image")), mock.patch.object(
            release, "sign_product",
        ) as request:
            with self.assertRaisesRegex(release.ReleaseError, "invalid image"):
                release.prepare_release(self.arguments)
            request.assert_not_called()
        self.assertFalse(self.arguments.output_directory.exists())
        self.assertEqual(list(self.root.iterdir()), [self.input])

    def test_native_errors_preserve_safe_stderr_and_identify_invalid_layout_file(self):
        tools = release.NativeTools()
        with mock.patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(
            ["hdiutil"], 1, b"", b"hdiutil: image is corrupt\n  checksum mismatch\n",
        )):
            with self.assertRaisesRegex(release.ReleaseError, "hdiutil: image is corrupt checksum mismatch"):
                tools.run(["hdiutil"], "Validate image")
        with self.assertRaisesRegex(release.ReleaseError, r"regular \.DS_Store file"):
            release.layout_contents(self.root)
        (self.root / ".DS_Store").write_bytes(b"test metadata")
        with self.assertRaisesRegex(release.ReleaseError, r"regular \.background.png file"):
            release.layout_contents(self.root)

    def test_old_python_is_rejected_before_parsing_arguments(self):
        with mock.patch.object(sys, "version_info", (3, 9)), mock.patch.object(sys, "stderr", new_callable=io.StringIO) as stderr:
            self.assertEqual(release.main(), 1)
        self.assertIn("requires Python 3.10", stderr.getvalue())

    def test_attach_validation_failure_detaches_only_its_device(self):
        tools = release.NativeTools()
        tools.run = mock.Mock(side_effect=[success(plistlib.dumps({"system-entities": [
            {"dev-entry": "/dev/disk42"}, {"dev-entry": "/dev/disk42s1", "mount-point": "/unexpected"},
        ]})), success()])
        with self.assertRaisesRegex(release.ReleaseError, "private directory"):
            with release.mounted_image(tools, self.input, self.root / "mount", readonly=True):
                self.fail("Unexpectedly yielded the invalid mount")
        self.assertEqual(tools.run.call_args.args[0], ["/usr/bin/hdiutil", "detach", "-force", "/dev/disk42"])

    def test_signature_verification_requires_all_distribution_properties(self):
        valid = (
            f"Identifier={release.APP_IDENTIFIER}\nCodeDirectory v=20500 flags=0x10000(runtime)\n"
            f"Authority=Developer ID Application: Test Fixture ({TEAM})\nAuthority=Developer ID Certification Authority\n"
            f"Timestamp=Sep 5, 2026 at 12:00:00\nTeamIdentifier={TEAM}\n"
        )
        for removed in ("", f"Identifier={release.APP_IDENTIFIER}\n", f"TeamIdentifier={TEAM}\n",
                        "Timestamp=Sep 5, 2026 at 12:00:00\n", "CodeDirectory v=20500 flags=0x10000(runtime)\n",
                        f"Authority=Developer ID Application: Test Fixture ({TEAM})\n"):
            with self.subTest(removed=removed):
                tools = release.NativeTools()
                tools.run = mock.Mock(side_effect=[success(), success(stderr=valid.replace(removed, "").encode())])
                if removed:
                    with self.assertRaises(release.ReleaseError):
                        release.verify_developer_id(tools, self.input, TEAM, app=True)
                else:
                    release.verify_developer_id(tools, self.input, TEAM, app=True)

    def test_app_shape_rejects_nested_code_versions_and_entitlements(self):
        app = app_fixture(self.root)
        tools = release.NativeTools()
        tools.run = mock.Mock(side_effect=lambda args, operation: success(b"arm64\n") if "lipo" in args[0] else success())
        self.assertEqual(release.validate_app(tools, self.root, "v1.2.3", "23"), app)
        with self.assertRaisesRegex(release.ReleaseError, "CFBundleVersion"):
            release.validate_app(tools, self.root, "v1.2.3", "24")
        nested = app / "Contents" / "Resources" / "nested"
        nested.write_bytes(bytes.fromhex("cffaedfe") + b"new nested code")
        with self.assertRaisesRegex(release.ReleaseError, "nested code"):
            release.validate_app(tools, self.root, "v1.2.3", "23")
        nested.unlink()
        with self.assertRaisesRegex(release.ReleaseError, "CFBundleShortVersionString"):
            release.validate_app(tools, self.root, "v1.2.4", "23")
        with self.assertRaisesRegex(release.ReleaseError, "ProxyRelayReleaseVersion"):
            release.validate_app(tools, self.root, "v1.2.3-beta.1", "23")
        tools.run.side_effect = [success(b"arm64\n"), success(), success(plistlib.dumps({"com.apple.security.get-task-allow": True}))]
        with self.assertRaisesRegex(release.ReleaseError, "Nonempty app entitlements"):
            release.validate_app(tools, self.root, "v1.2.3", "23")

    def test_manager_must_return_a_valid_receipt(self):
        tools = release.NativeTools()
        for data in (b"", b"{}", b'{"notary_submission_id": "bad", "signing_certificate_sha1": "invalid"}'):
            with mock.patch.object(tools, "run", return_value=success(data)) as call:
                with self.assertRaisesRegex(release.ReleaseError, "receipt"):
                    release.sign_product(tools, self.arguments.client, TEAM, self.input, self.root / "output")
                call.assert_called_once()

    def test_signed_assets_use_the_final_disk_image_receipt_only_after_verification(self):
        app_root = self.root / "bundle"
        app = app_fixture(app_root)
        calls = []

        @contextmanager
        def mount(*args, **kwargs):
            yield app_root

        def run(args, operation, **kwargs):
            if args[0] == "/usr/bin/swift":
                product, output = map(Path, args[3:5])
                calls.append(product.name)
                self.assertEqual(args[1:3], [str(self.arguments.client), TEAM])
                output.write_bytes(b"signed fixture")
                return success(json.dumps({
                    "signing_certificate_sha1": FINGERPRINT,
                    "notary_submission_id": SUBMISSION if product.suffix == ".dmg" else "0" * 32,
                }).encode())
            if args[0] == "/usr/bin/ditto":
                app_fixture(app_root)
            if operation == "Assess notarized image with Gatekeeper" and fail:
                raise release.ReleaseError("Gatekeeper rejected the image")
            return success()

        with mock.patch.object(release.NativeTools, "run", side_effect=run), mock.patch.object(
            release, "image_information", return_value=32 * 1024 * 1024,
        ), mock.patch.object(release, "mounted_image", mount), mock.patch.object(
            release, "validate_app", return_value=app,
        ), mock.patch.object(release, "layout_contents", return_value={}), mock.patch.object(
            release, "make_writable_image",
        ), mock.patch.object(release, "verify_developer_id"), mock.patch.object(
            release, "compress_image",
        ), mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(self.root / "github-output")}):
            fail = True
            with self.assertRaisesRegex(release.ReleaseError, "Gatekeeper"):
                release.prepare_release(self.arguments)
            self.assertFalse(self.arguments.output_directory.exists())
            self.assertFalse((self.root / "github-output").exists())
            fail = False
            calls.clear()
            image = release.prepare_release(self.arguments)
        self.assertEqual(calls, [release.APP_BUNDLE, "ProxyRelay_1.2.3-beta.1.dmg"])
        output = self.arguments.output_directory
        self.assertEqual(sorted(path.name for path in output.iterdir()), [image.name, "SHA256SUMS", "release-info.json"])
        info = json.loads((output / "release-info.json").read_text())
        self.assertEqual(info["source_sha"], self.arguments.source_sha)
        self.assertEqual(info["build_number"], "23")
        self.assertEqual(info["notary_submission_id"], SUBMISSION)
        self.assertEqual(info["signing_certificate_sha1"], FINGERPRINT)
        self.assertIs(info["notarized"], True)
        for line in (output / "SHA256SUMS").read_text().splitlines():
            sha256, name = line.split("  ")
            self.assertEqual(sha256, release.digest(output / name))
        self.assertIn(f"dmg-sha256={release.digest(image)}\n", (self.root / "github-output").read_text())
        self.assertFalse(list(self.root.glob(".release-*")))


@unittest.skipUnless(sys.platform == "darwin", "Requires native macOS image and code signing tools")
class NativeImageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(prefix="sign-release-native-tests-")
        cls.addClassCleanup(temporary.cleanup)
        cls.root = Path(temporary.name).resolve()
        source = cls.root / "source"
        cls.app = app_fixture(source)
        executable = cls.app / "Contents" / "MacOS" / release.APP_NAME
        # This executable is compiled and signed by the test alone. The release
        # entry point never compiles code or accepts an ad-hoc signing identity.
        subprocess.run(["/usr/bin/xcrun", "clang", "-arch", "arm64", "-x", "c", "-", "-o", str(executable)],
                       input=b"int main(void) { return 0; }\n", capture_output=True, check=True)
        cls.tools = release.NativeTools()
        cls.tools.run(["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime", str(cls.app)], "Sign test fixture")
        cls.image = cls.root / "input.dmg"
        import build_dmg
        build_dmg.build_image(cls.app, cls.image)
        with release.mounted_image(cls.tools, cls.image, cls.root / "layout-mount", readonly=True) as mount:
            cls.layout = release.layout_contents(mount)

    def test_native_conversion_resize_adhoc_resign_and_finalization(self):
        original_digest = release.digest(self.image)
        capacity = release.image_information(self.tools, self.image, "UDZO")
        with release.mounted_image(self.tools, self.image, self.root / "input-mount", readonly=True) as mount:
            app = release.validate_app(self.tools, mount, "v1.2.3", "23")
            self.assertEqual(release.layout_contents(mount), self.layout)
            executable_size = (app / "Contents" / "MacOS" / release.APP_NAME).stat().st_size
        writable = self.root / "writable.dmg"
        release.make_writable_image(self.tools, self.image, writable, capacity, executable_size)
        self.assertGreaterEqual(release.image_information(self.tools, writable, "UDRW"), capacity * 2)
        with release.mounted_image(self.tools, writable, self.root / "writable-mount", readonly=False) as mount:
            app = release.validate_app(self.tools, mount, "v1.2.3", "23")
            self.assertGreater(shutil.disk_usage(mount).free, executable_size + 64 * 1024 * 1024)
            self.tools.run(["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime", str(app)], "Resign test fixture")
            release.validate_app(self.tools, mount, "v1.2.3", "23")
            self.assertEqual(release.layout_contents(mount), self.layout)
        final = self.root / "final.dmg"
        release.compress_image(self.tools, writable, final)
        with release.mounted_image(self.tools, final, self.root / "final-mount", readonly=True) as mount:
            release.validate_app(self.tools, mount, "v1.2.3", "23")
            self.assertEqual(release.layout_contents(mount), self.layout)
        self.assertEqual(release.digest(self.image), original_digest)
        attached = plistlib.loads(self.tools.run(["/usr/bin/hdiutil", "info", "-plist"], "Inspect test mounts").stdout)
        self.assertFalse(any(Path(image["image-path"]).is_relative_to(self.root) for image in attached["images"]))


if __name__ == "__main__":
    unittest.main()
