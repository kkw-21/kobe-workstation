#!/bin/zsh
# Keeps this Mac's install at the newest commit of this repo. Runs by itself
# every few minutes (LaunchAgent com.kobe.workstation.update, installed by
# setup_update.sh), so a change pushed from either Mac reaches the other one
# without anyone touching it.
#
# Each run:
#   1. If the working tree has no local edits, fetch origin/main and fast-
#      forward to it. Local edits are never touched: a Mac being worked on is
#      left alone until its changes are committed.
#   2. If the commit now checked out is not the one installed, rebuild.
#        - Only the menu app changed: rebuild just that. It holds no privacy
#          grant, so this is always safe.
#        - Anything else changed: run the full update.sh, but only when this
#          Mac signs with a real identity. An ad-hoc build loses its
#          Accessibility grant on every rebuild, which would silently stop the
#          mouse and remote bridges; such an update is held, with a
#          notification, until someone runs ./update.sh by hand.
#
# A commit that fails to build is tried once, not every few minutes.
# Log: ~/Library/Application Support/KobeWorkstation/update.log
#
# The whole script is one function so that zsh has read all of it before the
# pull replaces this file.
set -uo pipefail

repo_dir="${0:A:h}"
install_dir="$HOME/Library/Application Support/KobeWorkstation"
/bin/mkdir -p "$install_dir"
# Never wait for a password: with no saved credentials the fetch just fails.
export GIT_TERMINAL_PROMPT=0

notify() {
  [[ -n "${KOBE_WORKSTATION_NO_NOTIFY:-}" ]] && return 0   # tests
  /usr/bin/osascript -e "display notification \"$1\" with title \"Kobe Workstation\"" >/dev/null 2>&1 || true
}

main() {
  cd "$repo_dir" || return 1
  log() { echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') $*" }

  # One run at a time. A lock left by a run that died is dropped after an hour.
  local lock="$install_dir/update.lock"
  if ! /bin/mkdir "$lock" 2>/dev/null; then
    [[ -n "$(/usr/bin/find "$lock" -maxdepth 0 -mmin +60 2>/dev/null)" ]] || return 0
    /bin/rmdir "$lock" 2>/dev/null; /bin/mkdir "$lock" 2>/dev/null || return 0
  fi
  trap "/bin/rmdir '$lock' 2>/dev/null" EXIT

  [[ "$(/usr/bin/git symbolic-ref --short -q HEAD)" == "main" ]] || return 0
  local dirty="$(/usr/bin/git status --porcelain --untracked-files=no)"

  # A fetch that fails (asleep network, no saved GitHub login) is logged when
  # it starts failing and when it works again, not every five minutes.
  local fetched=0 problem=""
  if [[ -z "$dirty" ]]; then
    if problem="$(/usr/bin/git fetch --quiet origin main 2>&1)"; then
      fetched=1
      if [[ -f "$install_dir/update.offline" ]]; then
        /bin/rm -f "$install_dir/update.offline"
        log "origin reachable again"
      fi
    elif [[ ! -f "$install_dir/update.offline" ]]; then
      : > "$install_dir/update.offline"
      log "cannot fetch origin/main: ${problem%%$'\n'*}"
    fi
  fi
  if (( fetched )); then
    if [[ "$(/usr/bin/git rev-parse HEAD)" != "$(/usr/bin/git rev-parse origin/main)" ]] \
       && /usr/bin/git merge-base --is-ancestor HEAD origin/main; then
      local incoming="$(/usr/bin/git rev-parse origin/main)"
      # Decide before pulling, so a held update leaves the checkout as it was.
      if ! plan "$incoming"; then return 0; fi
      /usr/bin/git merge --quiet --ff-only origin/main || { log "could not fast-forward to ${incoming:0:7}"; return 1 }
      log "pulled ${incoming:0:7}"
    fi
  fi

  # Local edits: whatever is installed stays until they are committed.
  [[ -z "$dirty" ]] || return 0
  local target="$(/usr/bin/git rev-parse HEAD)"
  plan "$target" || return 0
  [[ "$scope" == "none" ]] && return 0

  log "updating to ${target:0:7} ($scope)"
  local flags=()
  [[ "$scope" == "menu" ]] && flags=(--menu-only)
  if KOBE_WORKSTATION_AUTOUPDATE=1 ./update.sh $flags >> "$install_dir/update.log" 2>&1; then
    /bin/rm -f "$install_dir/update.failed" "$install_dir/update.held"
    log "updated to ${target:0:7}"
    notify "Updated to ${target:0:7}."
  else
    echo "$target" > "$install_dir/update.failed"
    log "update to ${target:0:7} FAILED; see above. It will not be retried until a new commit arrives."
    notify "Update to ${target:0:7} failed. See update.log."
  fi
}

# Sets $scope for moving this install to commit $1: none | menu | full.
# Returns 1 when that update must not be applied automatically.
plan() {
  local target="$1"
  local installed="$(/bin/cat "$install_dir/version" 2>/dev/null || true)"
  scope="none"
  [[ "$target" == "$installed" ]] && return 0
  [[ "$target" == "$(/bin/cat "$install_dir/update.failed" 2>/dev/null || true)" ]] && return 1

  scope="full"
  if /usr/bin/git cat-file -e "${installed}^{commit}" 2>/dev/null; then
    # Files only the menu app is built from, plus the updater itself and docs.
    if ! /usr/bin/git diff --name-only "$installed" "$target" \
         | /usr/bin/grep -qvE '^(menu/|setup_menu\.sh$|setup_update\.sh$|autoupdate\.sh$|test/|.*\.md$|\.gitignore$)'; then
      scope="menu"
    fi
  fi
  if [[ "$scope" == "full" && -z "$(./shared/sign.sh --identity)" ]]; then
    if [[ "$(/bin/cat "$install_dir/update.held" 2>/dev/null || true)" != "$target" ]]; then
      echo "$target" > "$install_dir/update.held"
      echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') update to ${target:0:7} is waiting: it rebuilds the bridges, and this Mac has no signing certificate, so they would lose their Accessibility grant. Run: cd $repo_dir && git pull --ff-only && ./update.sh"
      notify "An update is waiting. Run update.sh in Terminal (the bridges need their Accessibility grant renewed)."
    fi
    return 1
  fi
  return 0
}

main "$@" >> "$install_dir/update.log" 2>&1
