#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
destination="$HOME/Library/Application Support/KobeWorkstation"
mkdir -p "$destination"
staging="$(mktemp -d "$destination/.tasks-build.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
MACOSX_DEPLOYMENT_TARGET=14.0 /usr/bin/swiftc -O "$root/tasks/main.swift" -o "$staging/WorkstationTasks"
"$root/shared/sign.sh" com.kobe.workstation.tasks "$staging/WorkstationTasks"
/usr/bin/codesign --verify --strict "$staging/WorkstationTasks"
mv -f "$staging/WorkstationTasks" "$destination/WorkstationTasks"
