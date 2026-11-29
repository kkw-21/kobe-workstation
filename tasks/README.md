# Workstation 远程任务

M3 的 TRMNL Dashboard 管理任务索引。每个目标用户的 Swift 执行器在本机创建任务目录、启动独立子进程、保存原始输出与退出码。SSH 是任务传输和身份认证通道。接收端按需运行，音视频、录屏、辅助功能都不参与这个流程。

## 接入与验证

在 M3 的 Workstation 仓库运行 `./tasks/install-local.sh`，然后在 M3 打开 `Connect Workstation.command`，选择目标并完成系统 SSH 登录。第一次连接时核对目标机的主机指纹。脚本在登录成功后请求 Dashboard 运行一次设备检查，随后打开 `http://127.0.0.1:4317/#remote-tasks`。已有可信 SSH 密钥的用户可以直接从面板提交。两台 mini 使用各自的 macOS 账户。控制套接字只供本地用户复用，空闲 30 分钟后由 SSH 结束。

面板提供设备检查、磁盘容量和 Wrap 的 test/build 脚本。目标机从 `~/Projects/Wrap` 读取项目，也可以在 `~/.config/kobe-workstation/wrap-directory` 中指定项目的绝对路径。项目依赖需要已经安装。包管理器遵循 packageManager 字段或锁文件，并应在 SSH 会话的 PATH、Homebrew 或 /usr/local/bin 中可执行。Wrap 项目、登录凭据和工具链均需单独准备。

## 运行语义

- 请求端生成 UUID。M3 将 UUID 与目标和动作绑定。目标端原子登记，重复提交只返回同一次任务。
- 控制器从 M3 按 SHA-256 分发已签名的二进制。目标验签和校验散列后，以当前用户权限运行。支持 Max 本地以及 Starbase、Marina 两个固定 SSH 目标。
- 日志按字节偏移分页，单页最多 32 KiB，前端约每秒读取一次，恢复页面时从最近任务读回。本机正在运行的子任务可以继续执行到结束、取消或目标机重启。同机任务重启后以中断状态恢复。任务执行受 30 分钟期限和 8 MiB 日志软上限约束。
- 任务目录在目标机用户的 Library/Application Support/KobeWorkstation/Tasks 下。主机索引保存在 Dashboard 的私有数据目录 workstation-runs 中。此版本未提供历史清理界面，已结束任务可按现有备份策略归档。产生网络断开时继续使用原 UUID 查询或重连。
- 面板显示目标机返回的主机名、退出码、日志及错误。设有单独的系统屏幕共享入口。完整桌面沿用 Apple Screen Sharing。

## 工程验收

运行 `./test/tasks.sh` 验证并发重试、断点续读、身份字段绑定、失败与取消。在 Dashboard 仓库执行 `node --test`。按顺序通过 Max 浏览器流程、Starbase 实机、Marina 实机后，再开始 Wrap 热更新通道、窗口预览和无线/有线对照测试。此次未要求设备加入全局开机启动，也未引入云端依赖。
