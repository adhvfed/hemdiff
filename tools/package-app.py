#!/usr/bin/env python3
"""Build and package Hemdiff without installing it or publishing a release."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile


REPOSITORY = Path(__file__).resolve().parents[1]


def run(*arguments, capture=False):
    result = subprocess.run(
        [str(argument) for argument in arguments],
        cwd=REPOSITORY,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
    )
    return result.stdout.strip() if capture else None


def parse_arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output", type=Path, required=True,
        help="New directory for the app, disk image, checksums, and build record",
    )
    parser.add_argument(
        "--architecture", choices=("arm64", "x86_64", "universal"), default="universal",
        help="Target Macs (default: both Apple silicon and Intel)",
    )
    parser.add_argument("--sign-identity", help="Developer ID Application identity")
    parser.add_argument("--notary-profile", help="Existing notarytool Keychain profile")
    arguments = parser.parse_args()
    if bool(arguments.sign_identity) != bool(arguments.notary_profile):
        parser.error("Public builds require both --sign-identity and --notary-profile")
    if arguments.sign_identity == "-":
        parser.error("Omit signing options for a local, ad-hoc-signed build")
    arguments.output = arguments.output.resolve()
    if arguments.output.exists():
        parser.error("Output already exists; choose a new directory")
    return arguments


def sign_app(app, identity):
    # Sign nested code first. Xcode builds without signing so no developer
    # account or provisioning configuration is needed for local packages.
    frameworks = app / "Contents/Frameworks"
    nested_code = []
    if frameworks.exists():
        nested_code = [
            path for path in frameworks.rglob("*")
            if path.suffix in (".framework", ".dylib") and not path.is_symlink()
        ]
    helpers = app / "Contents/Helpers"
    if helpers.exists():
        nested_code += [path for path in helpers.iterdir() if path.is_file() and not path.is_symlink()]
    options = ["--options", "runtime", "--timestamp"] if identity else []
    for path in sorted(nested_code, key=lambda path: len(path.parts), reverse=True) + [app]:
        run("codesign", "--force", "--sign", identity or "-", *options, path)
    run("codesign", "--verify", "--deep", "--strict", app)


def notarize_app(app, directory, profile):
    archive = directory / "notarization.zip"
    run("ditto", "-c", "-k", "--keepParent", app, archive)
    response = json.loads(run(
        "xcrun", "notarytool", "submit", archive,
        "--keychain-profile", profile, "--wait", "--output-format", "json", capture=True,
    ))
    if response.get("status") != "Accepted":
        raise RuntimeError(f"Notarization was not accepted: {response}")
    run("xcrun", "stapler", "staple", app)
    run("xcrun", "stapler", "validate", app)
    run("spctl", "--assess", "--type", "execute", "--verbose=2", app)
    return response["id"]


def main():
    arguments = parse_arguments()
    architectures = "arm64 x86_64" if arguments.architecture == "universal" else arguments.architecture
    derived_data = REPOSITORY / "build/package-derived-data"
    run("xcodegen", "generate")
    run(
        "xcodebuild", "-project", "DiskSift.xcodeproj", "-scheme", "DiskSift",
        "-configuration", "Release", "-derivedDataPath", derived_data,
        "-destination", "generic/platform=macOS", "build",
        "CODE_SIGNING_ALLOWED=NO", "ONLY_ACTIVE_ARCH=NO", f"ARCHS={architectures}",
    )
    source = derived_data / "Build/Products/Release/Hemdiff.app"
    with (source / "Contents/Info.plist").open("rb") as stream:
        metadata = plistlib.load(stream)
    if metadata.get("CFBundleIdentifier") != "com.adrians.Disksift":
        raise RuntimeError("Unexpected app bundle identifier")

    arguments.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".hemdiff-package-", dir=arguments.output.parent) as temporary:
        staging = Path(temporary)
        deliverables = staging / "release"
        deliverables.mkdir()
        app = deliverables / "Hemdiff.app"
        run("ditto", source, app)
        executable = app / "Contents/MacOS" / metadata["CFBundleExecutable"]
        actual_architectures = set(run("lipo", "-archs", executable, capture=True).split())
        if actual_architectures != set(architectures.split()):
            raise RuntimeError(f"Unexpected executable architectures: {actual_architectures}")
        notices = app / "Contents/Resources/ThirdPartyNotices"
        if not notices.is_dir() or not any(notices.iterdir()):
            raise RuntimeError("Dependency notices are missing from the app")
        sign_app(app, arguments.sign_identity)
        submission = None
        if arguments.notary_profile:
            submission = notarize_app(app, staging, arguments.notary_profile)

        version = metadata["CFBundleShortVersionString"]
        kind = "notarized" if submission else "local"
        stem = f"Hemdiff-{version}-macOS-{arguments.architecture}-{kind}"
        image_contents = staging / "disk-image"
        image_contents.mkdir()
        run("ditto", app, image_contents / app.name)
        (image_contents / "Applications").symlink_to("/Applications")
        instructions = (
            "Hemdiff\n\nDrag Hemdiff.app to Applications, then open it.\n"
            "Requires macOS 14 or later. Choose scan locations during setup.\n"
            "Review build output before deleting it. Stop builds and dev servers first.\n"
        )
        if not submission:
            instructions += (
                "\nLOCAL BUILD: ad-hoc signed, not notarized. This is for local testing;\n"
                "Gatekeeper may block copies downloaded onto another Mac.\n"
            )
        (image_contents / "Read Me.txt").write_text(instructions)
        run("ditto", REPOSITORY / "LICENSE", image_contents / "LICENSE.txt")
        disk_image = deliverables / f"{stem}.dmg"
        run("hdiutil", "create", "-volname", "Hemdiff", "-srcfolder", image_contents,
            "-format", "UDZO", disk_image)
        run("hdiutil", "verify", disk_image)
        digest = hashlib.sha256(disk_image.read_bytes()).hexdigest()
        (deliverables / "SHA256SUMS").write_text(f"{digest}  {disk_image.name}\n")
        record = {
            "version": version,
            "build": metadata["CFBundleVersion"],
            "architectures": sorted(actual_architectures),
            "created_at": datetime.now(timezone.utc).isoformat(),
            "revision": run("git", "rev-parse", "HEAD", capture=True),
            "working_tree_modified": bool(run("git", "status", "--porcelain", capture=True)),
            "distribution": kind,
            "notarization_id": submission,
            "disk_image": disk_image.name,
            "sha256": digest,
        }
        (deliverables / "build.json").write_text(json.dumps(record, indent=2) + "\n")
        (deliverables / "Read Me.txt").write_text(instructions)
        # Failed builds leave no release directory that could be mistaken for a
        # finished package. Existing releases are never replaced.
        deliverables.rename(arguments.output)
    print(f"Packaged {kind} build: {arguments.output}")


if __name__ == "__main__":
    main()
