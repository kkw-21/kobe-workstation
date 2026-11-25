#!/bin/zsh
# Run on the paired receiver. Each Mac authenticates with Echo independently.
# Only account match status and eligible Notch session identifiers use the peer link.
set -eu
umask 077
release_tag=workstation-peer-20261124.2
desktop_zip=Echo-Local-Workstation-arm64.zip
menu_zip=Kobe-Workstation-arm64.zip
desktop_digest=ac7e8ff3ab328d7c96560efd712639a9ee64bfabff956c65b410898ecae96cde
menu_digest=1d3161315dfe210d45263b3267ba80afe23e46e6cf0eadbfba692991503c64fe
signer_team=U4TX833N33
desktop_id=com.echomem.desktop.local
menu_id=com.kobe.workstation.menu
verify_only=false
case "${1:-}" in
  --verify-only) verify_only=true ;;
  '') ;;
  *) print -u2 '用法：zsh update-echo-peer.zsh [--verify-only]'; exit 2 ;;
esac
[[ "$(uname -s)" == Darwin && "$(sysctl -in hw.optional.arm64)" == 1 ]] || {
  print -u2 '此更新包适用于 Apple 芯片 Mac。'; exit 1
}
command -v gh >/dev/null || { print -u2 '请先安装 GitHub CLI（gh）。'; exit 1; }
if ! $verify_only; then
  peer_conf="$HOME/.config/kobe-workstation/peer.conf"
  [[ -f "$peer_conf" ]] && [[ "$(awk -F= '$1 ~ /^[[:space:]]*role[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$peer_conf")" == receiver ]] || {
    print -u2 '请在已配对、角色为 receiver 的另一台 Mac 上运行。'; exit 1
  }
fi
tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/echo-peer.XXXXXXXX")
trap '/bin/rm -rf "$tmpdir"' EXIT
gh release download "$release_tag" -R Atlas-Graph-Academy/echo-desktop -p "$desktop_zip" -D "$tmpdir"
gh release download "$release_tag" -R kkw-21/kobe-workstation -p "$menu_zip" -D "$tmpdir"
(
  cd "$tmpdir"
  printf '%s  %s\n' "$desktop_digest" "$desktop_zip" "$menu_digest" "$menu_zip" | shasum -a 256 -c -
)
check_app() {
  /usr/bin/codesign --verify --deep --strict -R="anchor apple generic and identifier \"$2\" and certificate leaf[subject.OU] = \"$signer_team\"" "$1"
}
for arch in "$desktop_zip" "$menu_zip"; do /usr/bin/ditto -x -k "$tmpdir/$arch" "$tmpdir/apps"; done
check_app "$tmpdir/apps/Echo Local.app" "$desktop_id"
check_app "$tmpdir/apps/Kobe Workstation.app" "$menu_id"
plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"
}
new_desktop="$tmpdir/apps/Echo Local.app"
release_version=$(plist_value "$new_desktop" CFBundleShortVersionString)
release_build=$(plist_value "$new_desktop" CFBundleVersion)
[[ "$release_version" == 1.1.1 && "$release_build" == 46 ]] || {
  print -u2 "Echo Local 版本检查失败：$release_version ($release_build)"; exit 1
}
print "Echo Local $release_version ($release_build)"
$verify_only && { print '两个更新包的校验值和签名均已验证。'; exit 0; }

echo_app="${ECHO_PEER_LOCAL_APP:-$HOME/Desktop/Echo Local.app}"
if [[ -z "${ECHO_PEER_LOCAL_APP:-}" && ! -d "$echo_app" && -d "$HOME/Applications/Echo Local.app" ]]; then
  echo_app="$HOME/Applications/Echo Local.app"
fi
menu_app="$HOME/Applications/Kobe Workstation.app"
# Compare both installed editions before touching either target or asking apps to quit.
autoload -Uz is-at-least
for existing in "$echo_app" '/Applications/Echo.app'; do
  [[ -e "$existing" ]] || continue
  installed_version=$(plist_value "$existing" CFBundleShortVersionString)
  installed_build=$(plist_value "$existing" CFBundleVersion)
  if ! is-at-least "$installed_version" "$release_version" ||
     { [[ "$installed_version" == "$release_version" ]] && ! is-at-least "$installed_build" "$release_build"; }; then
    print -u2 "已安装 $existing $installed_version ($installed_build)，请使用基于该版本或更新版本的接收端包。"
    exit 1
  fi
done
targets=("$echo_app" "$menu_app")
ids=("$desktop_id" "$menu_id")
stages=()
# Stage on each destination volume so the final renames are atomic.
for n in 1 2; do
  target="${targets[n]}"
  [[ "$target" = /* && ! -L "$target" ]] || { print -u2 "安装路径无效：$target"; exit 1; }
  if [[ -e "$target" ]]; then
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$target/Contents/Info.plist")" == "${ids[n]}" ]] || {
      print -u2 "安装路径已有其他应用：$target"; exit 1
    }
  fi
  mkdir -p "${target:h}"
  stage=$(mktemp -d "${target:h}/.echo-peer-update.XXXXXXXX")
  stages+=("$stage")
  name='Echo Local.app'; [[ "$n" == 2 ]] && name='Kobe Workstation.app'
  ditto "$tmpdir/apps/$name" "$stage/new.app"
  check_app "$stage/new.app" "${ids[n]}"
done

# Ask AppKit to quit normally. A cancelled quit keeps the installed copies intact.
if ! /usr/bin/osascript -l JavaScript - "$desktop_id" "$menu_id" <<'JXA'
ObjC.import('AppKit');
function apps(id) {
  return $.NSRunningApplication.runningApplicationsWithBundleIdentifier(id);
}
function run(ids) {
  for (const id of ids) {
    const running = apps(id);
    for (let i = 0; i < running.count; i++) running.objectAtIndex(i).terminate;
  }
  for (let i = 0; i < 80; i++) {
    if (ids.every(id => Number(apps(id).count) === 0)) return;
    $.NSThread.sleepForTimeInterval(0.25);
  }
  throw Error('请保存工作并正常退出 Echo Local 和 Kobe Workstation 后重试。');
}
JXA
then
  for stage in "${stages[@]}"; do /bin/rm -rf "$stage"; done
  exit 1
fi

installed=()
rollback() {
  for n in 2 1; do
    stage="${stages[n]}"; target="${targets[n]}"
    if (( ${installed[(Ie)$n]} )) && [[ -d "$target" ]]; then mv "$target" "$stage/failed.app"; fi
    if [[ -d "$stage/previous.bundle" ]]; then mv "$stage/previous.bundle" "$target"; fi
  done
  [[ -d "$echo_app" ]] && open -g "$echo_app" || true
  [[ -d "$menu_app" ]] && open -g "$menu_app" || true
}
for n in 1 2; do
  stage="${stages[n]}"; target="${targets[n]}"
  if [[ -e "$target" ]]; then mv "$target" "$stage/previous.bundle" || { rollback; exit 1; }; fi
  mv "$stage/new.app" "$target" || { rollback; exit 1; }
  installed+=("$n")
done
if ! open -g "$menu_app" || ! open "$echo_app"; then
  print -u2 '应用已更新，但 macOS 未能打开应用。可在 Finder 中打开；原版本保存在下面的目录。'
  print -l -- "${stages[@]}"; exit 1
fi
print '更新完成。请在 Echo Local 登录主看板使用的同一 Echo 账户。'
print '在主机的专注模式查看两台 Mac 的登录状态，再为桌面选择 Ticket。'
print '旧版本备份目录：'
print -l -- "${stages[@]}"
