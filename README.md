# CAD-V1 Tunnel

一个跑在 Windows 上的 **多 SSH 反向隧道管理器**：把本机代理（如 Clash 的 `127.0.0.1:7890`）安全地映射到远程 Linux 服务器，让服务器也能走你本机的网络。黑白极简的 WPF 桌面应用，没有网页界面，也没有常驻控制台窗口。

> 典型场景：GPU 服务器/内网机器没有外网，需要借你 Windows 上的代理下载依赖、访问 GitHub 或使用在线 API。

## 功能

- **多条隧道并行**：每条隧道独立选择 SSH 别名（读取 `~/.ssh/config`）、本机端口、服务器端口，互不影响
- **一键启停**：桌面「隧道」应用里启动 / 停止 / 重启 / 自检，实时显示状态、事件和日志
- **端口自选**：默认 `7890 → 10099`，可随时修改并持久化；修改只重启当前这条隧道
- **断线自愈**：自动重连、本地孤儿 ssh 清理、服务器残留会话识别与清理、看门狗、防休眠
- **开机自启 + 崩溃重启**：计划任务 + 等待式静默启动器，任务状态真实反映进程
- **安全防护**：面板令牌、Host 校验、CSP；远程清理前做「sshd / 无终端 / 父进程为 sshd / 对端 IP 一致」四重校验；非本机会话只告警不误杀
- **单实例**：重复打开应用只会激活一个窗口

## 环境要求

- Windows 10 / 11
- Windows PowerShell 5.1（系统自带）
- OpenSSH 客户端（`C:\Windows\System32\OpenSSH\ssh.exe`）
- 已配置好的 SSH 别名（`~/.ssh/config`），例如：

```sshconfig
Host my-server
  HostName 203.0.113.10
  Port 22
  User root
  IdentityFile ~/.ssh/id_ed25519
```

- 本机有一个可用的代理端口（默认 `127.0.0.1:7890`，Clash / V2Ray 等均可）

## 安装

以**管理员身份**打开 PowerShell，进入 `src` 目录执行：

```powershell
powershell -ExecutionPolicy Bypass -File .\tunnel-control.ps1 -Action Install
```

安装会：

1. 把程序复制到 `%LOCALAPPDATA%\CadV1Tunnel`
2. 注册计划任务 `CadV1-Tunnel-Panel`（登录/开机启动，崩溃自动重启）
3. 在桌面创建「隧道」快捷方式（黑白图标）
4. 启动后台守护进程

## 使用

双击桌面「隧道」：

1. 顶部下拉选择 SSH 别名
2. 填写 `本机端口 → 服务器端口`
3. 点「添加」，隧道立即开始连接
4. 列表里每条隧道可单独启动、停止、自检、编辑、删除

在服务器上验证：

```bash
curl -x http://127.0.0.1:10099 https://www.gstatic.com/generate_204
```

## 端口规则

| 场景 | 规则 |
| --- | --- |
| 同一台服务器（按 `ssh -G` 解析出的 host:port 判断） | 服务器端口**不能重复**，添加/修改时会被拦截并提示冲突 |
| 不同服务器 | 可以使用**相同**的服务器端口，各自独立 |
| 本机端口 | 可以重复（多个隧道指向同一个本机代理），但不能和面板端口冲突 |
| 面板端口 | 默认 `17890`，被占用时自动回退到临时端口，快捷方式会自动找到实际端口 |

## 自愈与安全

- SSH 断开后按 5s/10s/…/60s 退避重连
- 每 150ms 巡检一次各隧道；进程退出、端口被占都会记录并处理
- 服务器端口被**本机**旧会话占用时自动清理；被其他客户端或非 ssh 进程占用时**只告警、不误杀**
- 远程清理只针对「sshd 且无终端且父进程是 sshd 且对端 IP 与本次连接一致」的会话
- 应用关闭后守护进程继续工作；停止隧道不会退出守护进程
- 运行期间阻止系统休眠，停止后恢复

## 数据位置

```
%LOCALAPPDATA%\CadV1Tunnel\
  profiles.json      # 隧道配置（不含密钥）
  panel.port         # 面板实际端口
  *.log              # 运行日志
```

## 卸载

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\CadV1Tunnel\tunnel-control.ps1" -Action Uninstall
```

（需要管理员权限）

## 已知限制

- 仅支持 Windows（WPF + 计划任务）
- Windows 内核级的僵尸监听套接字（进程已消失但端口仍在 LISTEN）无法通过 API 释放，只能重启系统；程序会识别、告警并自动换端口
- 反向转发只绑定服务器的 `127.0.0.1`，但**同一台服务器上的其他本地用户仍然可以使用这个端口**，多人共用的服务器请自行评估风险

## License

MIT
