# 在另一台 Mac 更新 Workstation 和 Echo Local

本次接收端的 Echo Local 基于 Echo Desktop **1.1.1（46）**，内置 MCP **1.5.1**。更新 1.0.43（44）接收端后，可在「关于 Echo Local」核对版本。

适用于已和主机配对、角色为 `receiver` 的 Apple 芯片 Mac。先保存打开的工作，再将下面整段复制到那台电脑的「终端」。下载需要有这两个私有仓库读取权限的 GitHub 账户。首次运行可能会分别要求 GitHub 下载授权和 Echo 账户登录。

## 已经运行接收端：通过 GitHub 同步源码并核对安装

在另一台 Mac 的终端执行下面一行。它使用现有 GitHub 登录，只拉取两套 Git 源码并检查安装路径及签名。正在运行的应用、Echo 登录和配对配置继续使用。

```zsh
f=$(mktemp -t echo-repo-sync) && gh api -H 'Accept: application/vnd.github.raw+json' 'repos/kkw-21/kobe-workstation/contents/sync-echo-peer-sources.zsh?ref=fix%2Fworkstation-peer-desktop-1.1.1' > "$f" && /bin/zsh "$f"
```

本版共同标签为 `workstation-peer-20261124.2`：

| 接收端仓库 | 该标签的准确提交 | 对应应用 |
| --- | --- | --- |
| kkw-21/kobe-workstation | `e17c33518e7b36286798b3299bf7ef371cdbc1d7` | Kobe Workstation 菜单栏 |
| Atlas-Graph-Academy/echo-desktop | `5addb968d3cc8ba8c68466302ecccefc0413b0f5` | Echo Local 1.1.1（46） |

默认查找 `~/kobe-workstation` 和 `~/echo-desktop`。已有 checkout 若在其他分支或有改动，会从该仓库分出一个独立的发布工作目录；找不到仓库时会从 GitHub 克隆。发布目录位于 `~/Developer/TRMNL-Workstation/workstation-peer-20261124.2/`，再次运行会复用。已有仓库位于别处时，可设置 `KOBE_WORKSTATION_REPO` 和 `ECHO_DESKTOP_REPO` 指向实际路径。

两行「与配套的签名发布包一致」表示这台 Mac 磁盘上的两个 App 都与本版相符。发现差异时，脚本报告路径和版本并退出。正常的 Workstation 自动更新器有自己的 checkout 和分支，脚本会列出它的位置。若该 checkout 的 main 尚未包含此发布提交，后续从 main 重建可能覆盖本版菜单栏应用，源码核对命令本身不会改变自动更新策略。

## 需要更换安装包时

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
