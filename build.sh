#!/bin/sh
# Builds AnyVolume.app (Apple silicon + Intel) next to this script.
# After a rebuild macOS may ask for the permissions again.
set -e
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
build() { swiftc -O -parse-as-library -swift-version 5 -target "$1-apple-macos13.0" Audio.swift Monitor.swift Shortcuts.swift App.swift -o "$T/$1"; }
build arm64 & A=$!
build x86_64 & X=$!
wait $A; wait $X
mkdir -p AnyVolume.app/Contents/MacOS
cp Info.plist AnyVolume.app/Contents/
lipo -create "$T/arm64" "$T/x86_64" -output AnyVolume.app/Contents/MacOS/AnyVolume
codesign --force --sign - AnyVolume.app
