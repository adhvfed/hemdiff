# Packaging Hemdiff

The app targets macOS 14 and later. Run these commands from the repository root
with Xcode and XcodeGen installed. Packaging builds both Apple silicon and Intel
executables by default, verifies the app signature and disk image, and never
installs or publishes anything.

## Local build

```sh
python3 -B tools/package-app.py --output build/releases/1.0-local
```

The output directory must not already exist. It contains `Hemdiff.app`, a
drag-to-Applications disk image, `SHA256SUMS`, installation instructions, and
`build.json`. The build record identifies the Git revision, whether the working
tree had changes, executable architectures, and notarization status. The app
includes dependency license notices.

Open the app directly to try it, or open the disk image and drag the app to
Applications. Local packages are ad-hoc signed and explicitly named `local`;
they are not notarized public downloads. Gatekeeper may block a local package
downloaded onto another Mac. Use the public-build procedure for distribution.

For a smaller build, pass `--architecture arm64` or `--architecture x86_64`.
Build intermediates are kept in `build/package-derived-data` for incremental
builds and can be removed after packaging.

## Public build

A public build requires a valid **Developer ID Application** signing identity
and an existing `notarytool` Keychain profile for the corresponding Apple
Developer account. Credentials are never passed to the packaging script.

```sh
python3 -B tools/package-app.py \
  --output build/releases/1.0 \
  --sign-identity 'Developer ID Application: YOUR NAME (TEAMID)' \
  --notary-profile hemdiff-notary
```

This signs the app with the hardened runtime, submits it to Apple's notarization
service, waits for acceptance, staples and validates the ticket, and checks
Gatekeeper before packaging. Both signing options are required together. A
failure leaves no completed release directory. The script does not publish a
GitHub release or upload the disk image anywhere.

## Release verification

Before packaging a release:

```sh
swift test --package-path Packages/HemdiffCore
swift test --package-path Packages/HemdiffAgent -Xswiftc -swift-version -Xswiftc 5
python3 -B Packages/HemdiffAgent/Tests/Protocol/contract.py \
  Packages/HemdiffAgent/.build/debug/hemdiff
xcodegen generate
xcodebuild -project DiskSift.xcodeproj -scheme DiskSift \
  -destination 'platform=macOS' -derivedDataPath build/app-tests \
  test CODE_SIGNING_ALLOWED=NO
```

The app regression suite includes a real temporary project flowing through
discovery, review, deletion, and cached-inventory reload, with source and project
marker preservation checked independently. Cleanup tests use disposable
fixtures; there is no need to delete real projects' build output to validate a
release.

Inspect the packaged app's Clean Up, Large Files and Trash screens and its
Settings window.
Open and cancel a cleanup review, check the menu-bar panel, and close and reopen
the main window. Check first-run setup on a clean macOS user account before
public release. A universal build includes Intel code, but running on Apple
silicon alone does not validate Intel hardware behavior.

From the release directory, verify the downloaded disk image with:

```sh
shasum -a 256 -c SHA256SUMS
```
