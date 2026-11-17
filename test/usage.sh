#!/bin/zsh
# Builds test/usage.swift and checks how the agents' usage answers are read.
#   ./test/usage.sh          the reading only
#   ./test/usage.sh live     also asks the agents signed in on this Mac
set -euo pipefail
cd "${0:A:h}/.."
work="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT
/bin/cp test/usage.swift "$work/main.swift"   # top-level code must be in main.swift
/usr/bin/swiftc "$work/main.swift" menu/usage.swift -o "$work/usage"
"$work/usage" "$@"
