#!/bin/zsh
set -eu

script_dir="${0:A:h}"
log_file="$script_dir/focus_codex.log"
helper="$script_dir/focus_codex_prompt.swift"

{
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) focus_codex invoked"

/usr/bin/open -b com.openai.codex

if [[ ! -f "$helper" ]]; then
    echo "missing helper: $helper"
    exit 1
fi

# Resolve the application by bundle ID: it may be named ChatGPT or Codex.
# Focus the actual composer instead of guessing a window-relative coordinate.
/usr/bin/swift "$helper"
} >> "$log_file" 2>&1
