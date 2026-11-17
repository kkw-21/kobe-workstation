#!/bin/zsh
# Signs one built binary or app:  shared/sign.sh <identifier> <path>
#
# macOS ties a privacy grant (Accessibility, Input Monitoring) to the code
# signature. An ad-hoc signature is just a hash of that one build, so every
# rebuild looks like a new program and loses its grant. A real signing identity
# stays the same across rebuilds, so the grant is given once and kept.
#
# Uses KOBE_WORKSTATION_CODESIGN_IDENTITY if set, else the first "Apple
# Development" or "Developer ID Application" identity in the keychain, else
# falls back to ad-hoc (the grant must then be renewed after each rebuild).
#
# shared/sign.sh --identity  prints the identity that would be used, or nothing
# when there is none (ad-hoc).
set -euo pipefail

identity="${KOBE_WORKSTATION_CODESIGN_IDENTITY:-}"

for kind in "Apple Development:" "Developer ID Application:"; do
  [[ -n "$identity" ]] && break
  identity="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
    | /usr/bin/awk -F\" -v kind="$kind" 'index($2, kind) == 1 { print $2; exit }')"
done

if [[ "${1:-}" == "--identity" ]]; then
  echo "$identity"
  exit 0
fi
identifier="$1"
target="$2"

if [[ -z "$identity" ]]; then
  identity="-"
  echo "    no signing identity found: signing ad-hoc, privacy grants will not survive a rebuild"
fi

/usr/bin/codesign --force --sign "$identity" --identifier "$identifier" "$target"
echo "    signed $identifier with: $identity"
