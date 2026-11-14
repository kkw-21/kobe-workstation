#!/bin/zsh
set -euo pipefail

# A cold launch may create only Reframed's menu-bar item. A second open sends
# its reopen event, which explicitly shows the Display / Window / Area toolbar.
/usr/bin/open -a /Applications/Reframed.app
/bin/sleep 1
exec /usr/bin/open -a /Applications/Reframed.app
