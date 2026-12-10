#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
build="${1:-$repo/.build/console}"
mkdir -p "$build"
stage="$(mktemp -d "$build/.stage.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/菜板.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Helpers}
export MACOSX_DEPLOYMENT_TARGET=14.0
swiftc -target arm64-apple-macos14.0 -O -parse-as-library "$repo"/console/*.swift "$repo/shared/live_viewer_policy.swift" "$repo/shared/accessory_profile.swift" "$repo/shared/actions.swift" "$repo/shared/workstation_clipboard.swift" -o "$app/Contents/MacOS/WorkstationConsole"
swiftc -target arm64-apple-macos14.0 -O "$repo/tasks/main.swift" -o "$app/Contents/Helpers/WorkstationTasks"
for bridge in mouse vn11; do mkdir -p "$stage/$bridge"; done
cp "$repo/mouse/mouse_bridge.swift" "$stage/mouse/main.swift"
cp "$repo/vn11/vn11_bridge.swift" "$stage/vn11/main.swift"
swiftc -target arm64-apple-macos14.0 -O "$stage/mouse/main.swift" "$repo/mouse/hidpp.swift" "$repo/shared/peer_link.swift" "$repo/shared/actions.swift" "$repo/shared/accessory_router.swift" -o "$app/Contents/Helpers/MouseBridge"
swiftc -target arm64-apple-macos14.0 -O "$stage/vn11/main.swift" "$repo/shared/peer_link.swift" "$repo/shared/actions.swift" "$repo/shared/accessory_profile.swift" "$repo/shared/accessory_router.swift" -o "$app/Contents/Helpers/VN11BridgeRuntime"
accessories="$app/Contents/Resources/Accessories"
mkdir -p "$accessories/vn11"
cp "$repo/config/mouse.default.conf" "$repo/console/install-accessories.command" "$accessories/"
cp "$repo"/vn11/{open_*.sh,focus_*.sh,focus_*.swift,toggle_claude_dictation.sh} "$accessories/vn11/"
cp "$repo/console/Info.plist" "$app/Contents/Info.plist"
cp "$repo/tasks/Connect Workstation.command" "$app/Contents/Resources/"
cp "$repo/console/LiveSpaceMap.js" "$app/Contents/Resources/"
mkdir -p "$stage/Workstation.iconset"
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    suffix=""
    if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
    pixels=$((size * scale))
    sips -z "$pixels" "$pixels" "$repo/console/artwork/Wheatfield.png" --out "$stage/Workstation.iconset/icon_${size}x${size}${suffix}.png" >/dev/null
  done
done
iconutil --convert icns --output "$app/Contents/Resources/Workstation.icns" "$stage/Workstation.iconset"
identity="$("$repo/shared/sign.sh" --identity)"
identity="${identity:--}"
codesign --force --options runtime --sign "$identity" --identifier com.kobe.workstation.tasks "$app/Contents/Helpers/WorkstationTasks"
codesign --force --options runtime --sign "$identity" --identifier com.kobe.workstation.mouse "$app/Contents/Helpers/MouseBridge"
codesign --force --options runtime --sign "$identity" --identifier com.kobe.vn11-bridge-runtime "$app/Contents/Helpers/VN11BridgeRuntime"
codesign --force --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
out="$build/菜板.app"
if [[ -e "$out" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$out/Contents/Info.plist")" == com.kobe.workstation.console ]]
  mv "$out" "$stage/previous.app"
fi
if ! mv "$app" "$out"; then
  if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$out"; fi
  exit 1
fi
echo "$out"
