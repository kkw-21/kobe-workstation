# 在另一台 Mac 更新 Workstation 和 Echo Local

本次接收端的 Echo Local 基于 Echo Desktop **1.1.1（46）**，内置 MCP **1.5.1**。更新 1.0.43（44）接收端后，可在「关于 Echo Local」核对版本。

适用于已和主机配对、角色为 `receiver` 的 Apple 芯片 Mac。先保存打开的工作，再将下面整段复制到那台电脑的「终端」。下载需要有这两个私有仓库读取权限的 GitHub 账户。首次运行可能会分别要求 GitHub 下载授权和 Echo 账户登录。

如果上一版已装好，GitHub CLI 已可用，可以直接在接收端终端运行这一行：

```zsh
f=$(mktemp -t echo-update) && gh api -H 'Accept: application/vnd.github.raw+json' 'repos/kkw-21/kobe-workstation/contents/update-echo-peer.zsh?ref=workstation-peer-20261124.2' > "$f" && /bin/zsh "$f"
```

首次安装可使用完整命令：

```zsh
/bin/zsh <<'UPDATE'
set -eu
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v gh >/dev/null; then
  command -v brew >/dev/null || { echo '请先安装 GitHub CLI（gh），再运行这段命令。'; exit 1; }
  brew install gh
fi
gh auth status --hostname github.com >/dev/null 2>&1 || gh auth login --hostname github.com --web --git-protocol https </dev/tty
updater=$(mktemp -t echo-workstation-update)
trap 'rm -f "$updater"' EXIT
gh api -H 'Accept: application/vnd.github.raw+json' 'repos/kkw-21/kobe-workstation/contents/update-echo-peer.zsh?ref=workstation-peer-20261124.2' > "$updater"
/bin/zsh "$updater"
UPDATE
```

安装器从两个私有仓库下载固定版本，并验证 SHA-256、Apple Developer ID 签名和应用标识。安装前会请求两个应用正常退出并保存旧版本备份。已有的菜单栏应用安装在 `~/Applications`，Echo Local 默认使用桌面上的副本，也识别 `~/Applications` 下的已有副本。使用自定义位置时，可在运行命令前设置 `ECHO_PEER_LOCAL_APP` 为现有 Echo Local.app 的完整路径。接收端包使用 Echo 官方账户和 API 服务，无需在接收端另跑网站和后端。

## 登录和验收

1. 在主机打开 [Workstation 专注模式](http://localhost:4317/?focus=1)，使用 Echo 网站登录。设备行会显示两台 Mac 各自的 Echo 登录状态。
2. 已配对的接收端收到登录检查后，会打开 Echo Local。未登录时完成正常的 Echo 登录。已登录其他账户时，进入账户页手动切换到主机所用账户。等待设备行显示两台 Mac 都是同一个账户。
3. 为接收端的一个桌面选择团队和 Ticket。开启 Echo Notch，并按 macOS 提示授予 Echo Local 辅助功能权限。在该桌面新建一个可由 Notch 识别的 Codex 或 Claude 会话。Echo 后端确认后，目标旁会显示已绑定的会话数；在 Echo 的对应 Ticket 可核对会话记录。
4. 接收端退出 Echo 账户后，主机应显示需要登录，新的绑定会暂停。主机退出看板登录后，会话规则停止执行。

两台 Mac 各自登录。设备间的加密链路传送登录匹配状态和绑定所需的会话标识。登录令牌、密码、验证码和 Keychain 凭据保存在各自设备。绑定不会改变原有记忆发布权限。

看到「等待 Notch」时，先确认两台电脑均已唤醒、菜单栏应用已连接、接收端 Echo Local 已打开。看到「对端 Workstation 需要更新」时，在接收端重新运行以上命令。安装器支持 `--verify-only`，只下载和验证更新包。
