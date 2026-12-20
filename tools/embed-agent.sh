#!/bin/bash
# Xcode build phase: builds the hemdiff command line tool and puts it in the app.
# AI tools start it as `Hemdiff.app/Contents/Helpers/hemdiff mcp`.
# It has a folder of its own, because on a disk that ignores case `Contents/MacOS/hemdiff`
# is the same file as the app's main executable `Hemdiff`.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
: "${TARGET_BUILD_DIR:?Run this from the Xcode build}" "${CONTENTS_FOLDER_PATH:?}" "${BUILD_DIR:?}"
destination="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/hemdiff"
# Its own build folder, so a `swift build` in the package folder is never in the way.
scratch="${BUILD_DIR%/Build/Products}/HemdiffAgent"
# Xcode's build settings would point SwiftPM at the wrong SDK, so it starts with a clean environment.
# Swift 5 language mode for every target. The MCP library is pinned to a version that
# Swift 6.4 refuses in language mode 6 because of data-race errors.
build=(env -i "HOME=$HOME" "PATH=/usr/bin:/bin:/usr/sbin:/sbin" "DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}"
  /usr/bin/xcrun swift build --package-path "$repo/Packages/HemdiffAgent" --scratch-path "$scratch"
  --configuration release --jobs "${HEMDIFF_BUILD_JOBS:-4}"
  -Xswiftc -swift-version -Xswiftc 5)
"${build[@]}" --product hemdiff
mkdir -p "$(dirname "$destination")"
install -m 755 "$("${build[@]}" --show-bin-path)/hemdiff" "$destination"
# The app's signature covers this file, so it needs a signature of its own first.
/usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" ${OTHER_CODE_SIGN_FLAGS:-} --options runtime "$destination"
# The tool has dependencies that the app does not, and their licenses ask for their notices.
"$repo/tools/copy-package-notices.sh" "$scratch/checkouts" "$TARGET_BUILD_DIR/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/ThirdPartyNotices"
