#!/bin/zsh
# Runs autoupdate.sh against a throwaway repo and a throwaway home folder, with
# stand-ins for update.sh and sign.sh, and checks what it decides in each case.
#   ./test/autoupdate.sh
set -euo pipefail
source_dir="${0:A:h}/.."
work="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT
export HOME="$work/home" KOBE_WORKSTATION_NO_NOTIFY=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
install="$HOME/Library/Application Support/KobeWorkstation"
/bin/mkdir -p "$HOME"
git() { /usr/bin/git -c init.defaultBranch=main "$@" }

git init -q --bare "$work/origin.git"
git clone -q "$work/origin.git" "$work/dev" 2>/dev/null
cd "$work/dev"
/bin/mkdir -p shared menu mouse
/bin/cp "$source_dir/autoupdate.sh" .
# Stand-ins: update.sh records how it was called and installs the version,
# unless told to fail; sign.sh reports the identity the test sets.
/bin/cat > update.sh <<'STUB'
#!/bin/zsh
dir="$HOME/Library/Application Support/KobeWorkstation"
echo "update ${1:-full} $(/usr/bin/git rev-parse HEAD)" >> "$dir/calls"
[[ -f "$dir/fail" ]] && exit 1
/usr/bin/git rev-parse HEAD > "$dir/version"
STUB
/bin/cat > shared/sign.sh <<'STUB'
#!/bin/zsh
/bin/cat "$HOME/identity" 2>/dev/null || true
STUB
/bin/chmod +x update.sh shared/sign.sh autoupdate.sh
echo 1 > menu/app.swift; echo 1 > mouse/bridge.swift
git add -A; git commit -qm first; git push -q origin main
git clone -q "$work/origin.git" "$work/mac"

push() {   # push <file> : change one file from the "other Mac"
  cd "$work/dev"; echo "$RANDOM$RANDOM" >> "$1"; git add -A; git commit -qm "change $1"; git push -q origin main
}
run() { cd "$work/mac"; ./autoupdate.sh; }
calls() { [[ -f "$install/calls" ]] && /usr/bin/wc -l < "$install/calls" | /usr/bin/tr -d ' ' || echo 0; }
last() { /usr/bin/tail -1 "$install/calls" | /usr/bin/cut -d' ' -f2; }
head_of() { /usr/bin/git -C "$work/$1" rev-parse HEAD; }
check() { if eval "$2"; then echo "  ok    $1"; else echo "  FAIL  $1"; /bin/cat "$install/update.log" 2>/dev/null; exit 1; fi }

echo signed > "$HOME/identity"
run
check "first run installs everything" '[[ $(calls) == 1 && $(last) == full && $(/bin/cat "$install/version") == $(head_of mac) ]]'
run
check "nothing new: nothing happens" '[[ $(calls) == 1 ]]'

push menu/app.swift; run
check "menu change is pulled and rebuilds only the menu" '[[ $(calls) == 2 && $(last) == --menu-only && $(head_of mac) == $(head_of dev) ]]'

: > "$HOME/identity"; before="$(head_of mac)"
push mouse/bridge.swift; run; run
check "bridge change without a signing identity is held, checkout untouched" '[[ $(calls) == 2 && $(head_of mac) == $before && $(/bin/cat "$install/update.held") == $(head_of dev) ]]'
check "the hold is logged once" '[[ $(/usr/bin/grep -c "is waiting" "$install/update.log") == 1 ]]'
push menu/app.swift; run
check "a held bridge change also holds later menu changes" '[[ $(calls) == 2 && $(head_of mac) == $before ]]'

echo signed > "$HOME/identity"; run
check "with an identity the held update goes through in full" '[[ $(calls) == 3 && $(last) == full && $(head_of mac) == $(head_of dev) && ! -f "$install/update.held" ]]'

/usr/bin/touch "$install/fail"; push mouse/bridge.swift; run; run
check "a failing update is tried once" '[[ $(calls) == 4 && $(/bin/cat "$install/update.failed") == $(head_of mac) ]]'
/bin/rm "$install/fail"; push mouse/bridge.swift; run
check "the next commit is tried again and clears the failure" '[[ $(calls) == 5 && ! -f "$install/update.failed" && $(/bin/cat "$install/version") == $(head_of dev) ]]'

echo local >> "$work/mac/menu/app.swift"; before="$(head_of mac)"
push menu/app.swift; run
check "local edits: no pull, no rebuild" '[[ $(calls) == 5 && $(head_of mac) == $before ]]'
/usr/bin/git -C "$work/mac" checkout -q menu/app.swift; run
check "edits gone: catches up" '[[ $(calls) == 6 && $(head_of mac) == $(head_of dev) ]]'

/bin/mkdir "$install/update.lock"; push menu/app.swift; run
check "a second run while one is in progress does nothing" '[[ $(calls) == 6 ]]'
/bin/rmdir "$install/update.lock"; run
check "lock released: runs" '[[ $(calls) == 7 ]]'

/bin/mv "$work/origin.git" "$work/gone.git"; push_to=gone run; run
check "origin unreachable: logged once, nothing else happens" '[[ $(calls) == 7 && $(/usr/bin/grep -c "cannot fetch" "$install/update.log") == 1 ]]'
/bin/mv "$work/gone.git" "$work/origin.git"; push menu/app.swift; run
check "origin back: logged, and the update goes through" '[[ $(calls) == 8 && $(/usr/bin/grep -c "reachable again" "$install/update.log") == 1 ]]'
echo "PASS"
