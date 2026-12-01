# Workstation Console 0.4.15（21）· Mode 3

适用于已有 Workstation 的 Apple 芯片 MacBook 和 Starbase。主机 Dashboard 需要 Node.js 22 或以上。两个源码仓库的配套标签均为 `workstation-console-v0.4.15`。

## MacBook

1. 退出 Workstation Console，将包中 MacBook 文件夹下的 Workstation Console.app 更新至原安装位置。菜单栏桥位于 ~/Applications/Kobe Workstation.app，退出菜单栏桥后替换并重新打开。保留原来的输入设备配置与配对设置。
2. Dashboard 文件夹包含本版看板服务。将其放在固定位置。已有服务的运行目录可通过 `launchctl print gui/$(id -u)/com.kobe.trmnl-board` 查看。更新前备份该目录和 .local 数据；已有自定义代码时，请使用独立发布目录。在服务停止后迁移原有 .local，再从包中复制 .local/bin/mode-three 和 .local/refresh-desks 到新目录的相同位置，保留其可执行权限。若原来设置了独立的 DAYLIST_DATA_DIR，请沿用原设置和服务环境。
3. 已有启动项仍指向原目录时，可用 `launchctl kickstart -k gui/$(id -u)/com.kobe.trmnl-board` 重载。使用新目录时，检查原启动项的自定义环境后，在新目录运行 install-service.sh 注册该路径。首次安装按 Dashboard/README.md 安装依赖。

## Starbase

在当前用户的 ~/Applications 中安装 Workstation Desktop Control.app。全新安装时同时放入 Workstation Display Reader.app；已经授权的 Reader 可继续使用原副本。将 display-inventory 放入 ~/Library/Application Support/KobeWorkstation/，并保留可执行权限。MacBook 侧的 SSH 别名 starbase 应能以非交互方式登录此用户。首次打开 Reader 按 macOS 提示授权屏幕录制，首次打开 Control 按提示授权辅助功能。

## 验收

在 MacBook 的 Workstation Console 中打开「桌面布局 → 模式 3 → 专注模式」。点击两侧桌面预览，确认对应显示器实际切换，退出专注后应回到原窗口。桌面状态未变时会复用缩略图，状态轮询返回图像引用。已有图像的复用期限为 12 秒。
