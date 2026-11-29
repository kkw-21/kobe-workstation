#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
build="${1:-$repo/.build/console}"
mkdir -p "$build"
stage="$(mktemp -d "$build/.stage.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Workstation Console.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Helpers}
export MACOSX_DEPLOYMENT_TARGET=14.0
swiftc -target arm64-apple-macos14.0 -O -parse-as-library "$repo"/console/*.swift "$repo/shared/live_viewer_policy.swift" -o "$app/Contents/MacOS/WorkstationConsole"
swiftc -target arm64-apple-macos14.0 -O "$repo/tasks/main.swift" -o "$app/Contents/Helpers/WorkstationTasks"
cp "$repo/console/Info.plist" "$app/Contents/Info.plist"
cp "$repo/tasks/Connect Workstation.command" "$app/Contents/Resources/"
swift "$repo/console/artwork/icon.swift" "$stage/Workstation.iconset"
iconutil --convert icns --output "$app/Contents/Resources/Workstation.icns" "$stage/Workstation.iconset"
identity="$("$repo/shared/sign.sh" --identity)"
identity="${identity:--}"
codesign --force --options runtime --sign "$identity" --identifier com.kobe.workstation.tasks "$app/Contents/Helpers/WorkstationTasks"
codesign --force --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
out="$build/Workstation Console.app"
if [[ -e "$out" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$out/Contents/Info.plist")" == com.kobe.workstation.console ]]
  mv "$out" "$stage/previous.app"
fi
if ! mv "$app" "$out"; then
  if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$out"; fi
  exit 1
fi
echo "$out"
