#!/bin/zsh
set -u

script_dir="${0:A:h}"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) open_claude invoked" >> "$script_dir/open_claude.log"

/usr/bin/open -a "Google Chrome" "https://claude.ai/new"
