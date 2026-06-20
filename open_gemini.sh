#!/bin/zsh
set -u

script_dir="${0:A:h}"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) open_gemini invoked" >> "$script_dir/open_gemini.log"

/usr/bin/open -a "Google Chrome" "https://gemini.google.com/app"
