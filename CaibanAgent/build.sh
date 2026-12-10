#!/bin/zsh
# Builds CaibanAgent and signs it. Installs nothing.   ./CaibanAgent/build.sh
# A stable signing identity (shared/sign.sh) keeps the privacy grants across rebuilds.
set -euo pipefail
cd "${0:A:h}"
/usr/bin/swift build -c release
out=".build/dist"
/bin/mkdir -p "$out"
# A new file, then rename: never write over a signed binary in place.
/bin/cp .build/release/CaibanAgent "$out/CaibanAgent.new"
../shared/sign.sh com.caiban.agent "$out/CaibanAgent.new"
/usr/bin/codesign --verify --strict "$out/CaibanAgent.new"
/bin/mv -f "$out/CaibanAgent.new" "$out/CaibanAgent"
echo "$PWD/$out/CaibanAgent"
