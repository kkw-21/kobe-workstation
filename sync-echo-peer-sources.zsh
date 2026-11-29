#!/bin/zsh
# Reconcile the source of the two apps already installed by the paired release.
# The pinned tag describes a pair. A checkout's current branch is independent.
set -eu
release_tag=workstation-peer-20261124.2
source_root="${WORKSTATION_SOURCE_ROOT:-$HOME/Developer/TRMNL-Workstation}/$release_tag"
mkdir -p "$source_root"
fail() { print -u2 -r -- "$*"; exit 1; }

github_repo() {
  local url
  url=$(git -C "$1" remote get-url origin)
  case "$url" in
    https://github.com/*) url=${url#https://github.com/} ;;
    git@github.com:*) url=${url#git@github.com:} ;;
    ssh://git@github.com/*) url=${url#ssh://git@github.com/} ;;
    *) return 1 ;;
  esac
  print -r -- "${url%.git}"
}
clean_release() {
  [[ "$(git -C "$1" rev-parse HEAD)" == "$2" && -z "$(git -C "$1" status --porcelain)" ]]
}
sync_repo() {
  local repo="$1" expected="$2" existing="$3" dest="$source_root/${1:t}" anchor
  if [[ -e "$dest" ]]; then
    anchor="$dest"
  elif [[ -e "$existing/.git" ]]; then
    anchor="$existing"
  else
    gh repo clone "$repo" "$dest" -- --branch "$release_tag" --single-branch --depth 1
    anchor="$dest"
  fi
  [[ "$(github_repo "$anchor")" == "$repo" ]] || fail "已有目录的 origin 与 $repo 不匹配：$anchor"
  git -C "$anchor" -c credential.https://github.com.helper= \
    -c 'credential.https://github.com.helper=!gh auth git-credential' \
    fetch --quiet origin "refs/tags/${release_tag}:refs/tags/${release_tag}"
  [[ "$(git -C "$anchor" rev-parse "refs/tags/$release_tag^{commit}")" == "$expected" ]] ||
    fail "$repo 的发布标签与记录的提交不一致。"
  if ! clean_release "$anchor" "$expected"; then
    [[ "$anchor" != "$dest" ]] || fail "版本源码目录已有改动或切换了提交，请先检查：$dest"
    git -C "$anchor" worktree add --quiet --detach "$dest" "$expected"
    anchor="$dest"
  fi
  print -r -- "$repo  $expected"
  print -r -- "  源码目录  $anchor"
}

compare_app() {
  local bundle="$1" identifier="$2" expected_hash="$3" expected_commit="$4"
  [[ -d "$bundle" ]] || { print -u2 -r -- "未找到应用：$bundle"; return 1; }
  local info="$bundle/Contents/Info.plist" version build signature actual_hash commit
  version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info") || return 1
  build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info") || return 1
  print -r -- "  安装路径  $bundle（$version / $build）"
  /usr/bin/codesign --verify --deep --strict -R="anchor apple generic and identifier \"$identifier\" and certificate leaf[subject.OU] = \"U4TX833N33\"" "$bundle" || return 1
  signature=$(/usr/bin/codesign -d --verbose=4 --arch arm64 "$bundle" 2>&1) || return 1
  actual_hash=$(print -r -- "$signature" | awk -F= '$1 == "CDHash" {print $2}')
  [[ "$actual_hash" == "$expected_hash" ]] || { print -u2 '磁盘上的应用与此发布包签名指纹不同。'; return 1; }
  if [[ -n "$expected_commit" ]]; then
    commit=$(/usr/libexec/PlistBuddy -c 'Print :EchoBuildCommit' "$info") || return 1
    [[ "$commit" == "$expected_commit" ]] || return 1
  fi
  print '  核对结果  与配套的签名发布包一致'
}

desktop_commit=5addb968d3cc8ba8c68466302ecccefc0413b0f5
menu_repo="${KOBE_WORKSTATION_REPO:-$HOME/kobe-workstation}"
echo_app="${ECHO_PEER_LOCAL_APP:-$HOME/Desktop/Echo Local.app}"
if [[ -z "${ECHO_PEER_LOCAL_APP:-}" && ! -d "$echo_app" && -d "$HOME/Applications/Echo Local.app" ]]; then
  echo_app="$HOME/Applications/Echo Local.app"
fi
sync_repo kkw-21/kobe-workstation e17c33518e7b36286798b3299bf7ef371cdbc1d7 "$menu_repo"
sync_repo Atlas-Graph-Academy/echo-desktop "$desktop_commit" "${ECHO_DESKTOP_REPO:-$HOME/echo-desktop}"

different=0
compare_app "${KOBE_WORKSTATION_MENU_APP:-$HOME/Applications/Kobe Workstation.app}" \
  com.kobe.workstation.menu 21b7da2dd738240794bb6f2ed5311c53812e2434 '' || different=1
compare_app "$echo_app" com.echomem.desktop.local 67b89d154d87e1d33b89c60a5e94953c89bae0b8 "$desktop_commit" || different=1

agent="$HOME/Library/LaunchAgents/com.kobe.workstation.update.plist"
if [[ -f "$agent" ]]; then
  runner=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:1' "$agent" 2>/dev/null || true)
  if [[ -n "$runner" && -f "$runner" ]]; then
    auto_repo=${runner:h}
    branch=$(git -C "$auto_repo" branch --show-current 2>/dev/null || true)
    print -r -- "原自动更新器所用仓库  $auto_repo（${branch:-未检出分支}）"
    if [[ "$branch" == main ]] && ! git -C "$auto_repo" merge-base --is-ancestor 6d8ec168e4c37935c7977426f082548d13d96f4d HEAD 2>/dev/null; then
      print '注意：自动更新器当前的 main 未包含此菜单栏发布提交。以后从 main 重建可能覆盖这个配套版本。'
    fi
  fi
fi
(( different == 0 )) || { print -u2 '源码已就绪；请检查上面的安装路径或版本差异。'; exit 2; }
