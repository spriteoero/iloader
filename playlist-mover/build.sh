#!/bin/bash
# usage: build.sh device|simulator  ->  build/PlaylistMover.ipa or build/simulator/PlaylistMover.app
set -euo pipefail
cd "$(dirname "$0")"
if [ "$1" = device ]; then sdk=iphoneos target=arm64-apple-ios17.0 app=build/Payload/PlaylistMover.app extra="-O"
else sdk=iphonesimulator target=$(uname -m)-apple-ios17.0-simulator app=build/simulator/PlaylistMover.app extra="-D DEMO"; fi
mkdir -p "$app"
xcrun -sdk $sdk swiftc -swift-version 5 -parse-as-library -target $target $extra -module-name PlaylistMover Sources/*.swift -o "$app/PlaylistMover"
cp Info.plist "$app/Info.plist"
codesign --force --sign - "$app"
if [ "$1" = device ]; then (cd build && zip -qry PlaylistMover.ipa Payload); fi
