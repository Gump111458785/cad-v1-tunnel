# CAD-V1 Tunnel

一个跑在 Windows 上的 **多 SSH 反向隧道管理器**：把本机代理（如 Clash 的 `127.0.0.1:7890`）安全地映射到远程 Linux 服务器，让服务器也能走你本机的网络。深色极简的 WPF 桌面应用，没有网页界面，也没有常驻控制台窗口。

> 典型场景：GPU 服务器/内网机器没有外网，需要借你 Windows 上的代理下载依赖、访问 GitHub 或使用在线 API。

## 功能

- **多条隧道并行**：每条隧道独立选择 SSH 别名（读取 `~/.ssh/config`，支持 `Include`）、本机端口、服务器端口，互不影响
- **新建 SSH 配置**：在界面里填写别名、地址、用户名、端口、私钥，直接追加到 `~/.ssh/config`，写入后自动选中
- **一键操作**：每条隧道可单独启动 / 停止 / 重启 / 自检 / 编辑 / 删除，也可「全部启动」「全部停止」
- **复制代理命令**：一键复制 `export http_proxy=… https_proxy=…`，粘贴到服务器终端即可使用
- **自检**：登录服务器检查端口监听，并通过隧道实际访问一次 `generate_204`，显示延迟
- **状态清晰**：运行中 / 连接中 / 等待重试（倒计时）/ 已停止，附带运行时长、重连次数、友好的错误原因（指纹未确认、密钥认证失败、服务器禁止转发…）
- **内置日志**：每条隧道可展开查看 ssh 输出和守护进程记录
- **断线自愈**：指数退避重连、休眠唤醒后主动重连、服务器残留会话识别与安全清理、防休眠
- **开机自启 + 崩溃重启**：计划任务 + 等待式静默启动器；守护进程退出/崩溃时其 ssh 子进程一并结束，下次启动还会清理遗留进程
- **单实例**：重复打开应用会激活已有窗口；应用打开时如果守护进程没运行会自动拉起

## 环境要求

- Windows 10 / 11
- Windows PowerShell 5.1（系统自带）
- OpenSSH 客户端（「设置 → 应用 → 可选功能」里的 OpenSSH 客户端）
- SSH 别名（`~/.ssh/config`，也可以在应用里点「新建 SSH 配置」添加），并且**先在终端手动 `ssh <别名>` 登录过一次**（确认主机指纹）：

```sshconfig
Host my-server
  HostName 203.0.113.10
  Port 22
  User root
  IdentityFile ~/.ssh/id_ed25519
```

- 本机有一个可用的代理端口（默认 `127.0.0.1:7890`，Clash / V2Ray 等均可，需要支持 HTTP 代理）

> 后台使用 `BatchMode=yes`，**只支持密钥登录**，不支持密码交互。

## 安装

在 PowerShell 中进入 `src` 目录执行（**不需要管理员**，请用你自己的账户运行）：

```powershell
powershell -ExecutionPolicy Bypass -File .\tunnel-control.ps1 -Action Install
```

安装会：

1. 停止正在运行的旧版守护进程（升级安装可直接覆盖，配置会保留）
2. 把程序复制到 `%LOCALAPPDATA%\CadV1Tunnel`
3. 注册计划任务 `CadV1-Tunnel-Panel`（登录时启动，崩溃自动重启）
4. 在桌面和开始菜单创建「隧道」快捷方式
5. 启动后台守护进程

> 如果之前用管理员身份装过旧版本，替换旧计划任务时可能需要管理员权限，安装程序会给出提示。

## 使用

双击桌面「隧道」：

1. 选择 SSH 主机（还没有就点「新建 SSH 配置」），填写 `本机端口 → 服务器端口`
2. 点「添加」（或在端口框里按回车），隧道立即开始连接
3. 连接成功后点「复制代理命令」，在服务器终端粘贴执行
4. 点「自检」可确认服务器端能否通过隧道上网

在服务器上手动验证：

```bash
curl -x http://127.0.0.1:10099 https://www.gstatic.com/generate_204 -w '%{http_code}\n'
```

### 新建 SSH 配置

点「新建隧道」卡片右上角的「新建 SSH 配置」，填写：

| 字段 | 说明 |
| --- | --- |
| 别名（Host） | 必填；字母/数字/下划线开头，可含 `. _ -`，最长 64 位；已存在（含 Include 的文件）时拒绝，不会覆盖 |
| 主机地址（HostName） | 必填；IPv4 / IPv6 / 域名 |
| 用户名（User） | 必填 |
| 端口（Port） | 默认 22 |
| 私钥路径（IdentityFile） | 可选；支持 `~/`；文件不存在或填成 `.pub` 时会再确认一次 |

窗口下方会实时预览将要追加的内容，例如：

```sshconfig
# Added by CAD-V1 Tunnel 2026-12-06 18:00
Host demo
    HostName 203.0.113.10
    User ubuntu
    Port 22
    IdentityFile ~/.ssh/id_ed25519
```

- 写入前备份为 `config.bak.cadv1`；以 UTF-8（无 BOM）写入，与原内容之间空一行；写入失败会恢复原文件，不会留下半截配置
- 所有字段都拒绝换行等控制字符，防止向配置里注入额外指令
- 如果文件靠前的 `Host *` 等段落会覆盖新写入的值（ssh 对每个选项只取第一次出现的值），写入前会用 `ssh -G` 检测并提示
- 可勾选「写入后打开终端连接一次」，用于首次确认主机指纹
- 测试时可设置环境变量 `CADV1_SSH_CONFIG` 指向其他文件（注意守护进程仍读取 `~/.ssh/config`，用这类别名添加隧道会被拒绝）

### 命令行

```powershell
$ctl = "$env:LOCALAPPDATA\CadV1Tunnel\tunnel-control.ps1"
powershell -ExecutionPolicy Bypass -File $ctl -Action Status    # 查看状态
powershell -ExecutionPolicy Bypass -File $ctl -Action Start     # 启动守护进程并启动全部隧道
powershell -ExecutionPolicy Bypass -File $ctl -Action Stop      # 停止全部隧道（守护进程保留）
powershell -ExecutionPolicy Bypass -File $ctl -Action Restart   # 重启守护进程
```

## 端口规则

| 场景 | 规则 |
| --- | --- |
| 同一台服务器（按 `ssh -G` 解析出的 host:port 判断） | 服务器端口**不能重复**，添加/修改时会被拦截并提示冲突 |
| 不同服务器 | 可以使用**相同**的服务器端口，各自独立 |
| 本机端口 | 可以重复（多条隧道指向同一个本机代理），但不能和守护进程端口冲突 |
| 守护进程端口 | 默认 `17890`，被占用时自动改用临时端口，应用会自动找到实际端口 |
| 服务器端口 < 1024 | 需要以 root 登录才能监听 |

## 自愈与安全

- SSH 断开后按 5s/10s/…/60s 退避重连（带随机抖动）；稳定运行 1 分钟后退避计数清零
- 认证失败、指纹未确认这类「重试也没用」的错误会标红并放慢重试，同时给出处理建议
- 检测到系统休眠唤醒/时间跳变，主动重建所有隧道，不必等心跳超时
- 本机代理端口没在监听时不启动 ssh，并在卡片上提示
- 服务器端口被占用时，在**后台**登录服务器识别占用者，只有同时满足以下全部条件才会清理：
  `sshd 进程` · `无终端` · `父进程是 sshd` · `属于当前登录用户` · `对端 IPv4 与本机来源 IP 一致`
  任何一项无法确认（包括 IPv6 连接）都只告警、不误杀
- 端口空闲但转发仍失败时，提示检查服务器 `sshd_config` 的 `AllowTcpForwarding` / `PermitListen`
- 守护进程只监听 `127.0.0.1`，校验 `Host` 头（防 DNS 重绑定），所有 API 需要令牌；令牌保存在你的用户目录中，不再通过网页下发
- SSH 别名只接受 `~/.ssh/config` 中存在、且只含安全字符的名字，避免被当作 ssh 参数注入
- 运行期间阻止系统睡眠，全部停止后恢复

## 数据位置

```
%LOCALAPPDATA%\CadV1Tunnel\
  profiles.json        # 隧道配置（原子写入，自动保留 .bak；不含密钥）
  panel.port           # 守护进程实际端口
  panel.token          # 本次运行的访问令牌（守护进程退出时删除）
  app-settings.json    # 窗口位置/大小
  app-<版本>.ico       # 应用图标
  ssh-<id>.log         # 每条隧道的 ssh 错误输出
  panel.log / app.log  # 守护进程 / 桌面应用日志（超过 512KB 自动轮转）
```

## 常见问题

| 卡片上的提示 | 处理 |
| --- | --- |
| 主机指纹未确认 | 在终端执行一次 `ssh <别名>` 并输入 `yes` |
| 认证失败 | 检查 `IdentityFile`，确认公钥已加入服务器 `~/.ssh/authorized_keys` |
| 服务器端口被另一台机器的隧道使用 | 换一个服务器端口，或在那台机器上停止隧道 |
| 服务器可能禁用了端口转发 | 服务器 `sshd_config` 设置 `AllowTcpForwarding yes`（或 `remote`）后重启 sshd |
| 本机 7890 没有服务在监听 | 打开代理软件，或把本机端口改成代理实际端口 |
| 自检：联网失败（HTTP 000） | 本机代理不支持 HTTP 代理 / 代理本身无法上网 |

## 卸载

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\CadV1Tunnel\tunnel-control.ps1" -Action Uninstall          # 保留配置
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\CadV1Tunnel\tunnel-control.ps1" -Action Uninstall -Purge   # 连同配置和日志一起删除
```

## 已知限制

- 仅支持 Windows（WPF + 计划任务）
- 只支持密钥登录（后台无法交互输入密码）
- Windows 内核级的僵尸监听套接字（进程已消失但端口仍在 LISTEN）无法通过 API 释放，只能重启系统；程序会识别、告警并自动换端口
- 服务器端残留会话的自动清理只在 IPv4 下进行；如果你和同事在同一个 NAT 出口、并且用**同一个服务器账户**，对端 IP 无法区分，建议各自使用不同的服务器端口
- 普通用户（非 root）登录时，sshd 会设置 `PR_SET_DUMPABLE=0`，普通用户读不到占用进程的 `/proc/<pid>/fd`，检查结果可能是 `NO_OWNER`。若 `~/.ssh/config` 中有同一台服务器的 root 别名，守护进程会自动用它、以**原隧道用户名**复查并清理自己遗留的会话（仍要求 sshd、`stdin=/dev/null`、父进程 sshd、用户名一致、对端 IP 一致）；没有 root 别名时只退避重试，不会误杀。
- 断线（网络重置、休眠、合盖）后，服务器上的旧 `sshd` 会话要等 `ClientAliveInterval × ClientAliveCountMax`（或 TCP 超时）才会被回收；建议服务器 `sshd_config` 设置 `ClientAliveInterval 15`、`ClientAliveCountMax 3`，否则下次连接可能短暂遇到端口占用，需要等守护进程清理。
- 反向转发只绑定服务器的 `127.0.0.1`，但**同一台服务器上的其他本地用户仍然可以使用这个端口**，多人共用的服务器请自行评估风险

## 按身份限制代理使用（限本身份）

服务器上的代理端口默认对**所有本机用户**开放。多人共用服务器时，可以在隧道卡片上点「限本身份」：之后只有**这条隧道登录的 SSH 用户**（按 UID）能连接 `127.0.0.1:<服务器端口>`，其他用户（包括 root）会被拒绝。

工作方式：

1. 以这条隧道的别名登录，读取 UID 和机器标识（`/etc/machine-id`）
2. 在 `~/.ssh/config` 中找一个 **HostName 和端口相同、User 为 root** 的别名，用它安装 systemd 单元 `cadv1-lock-<端口>.service`
3. 单元维护两条 iptables `owner` 规则（带注释 `cadv1-lock-<端口>`）：
   - 拒绝其他 UID **连接**该端口
   - 拒绝其他 UID **以该端口应答**：隧道断开期间，其他用户即使抢先监听这个端口，也收不到你的代理流量
4. 单元每 20 秒自检一次，`firewalld` / `ufw` / Docker 重载防火墙清掉规则后会自动补回；开机自动恢复

再点「解除限制」会停止并删除单元和规则（不需要隧道账户可登录，账户失效也能解除）。

安全检查：任何一项不满足都**不会改动服务器**——

- root 别名登录后必须真的是 root
- root 别名与隧道别名必须连到**同一台机器**（比较 machine-id；同一个内网 IP 经过不同跳板机可能是两台机器）
- 服务器需要运行 systemd，并有可用的 iptables（容器内的 root 往往没有 `CAP_NET_ADMIN`，会直接报错）
- 启动失败会自动回滚，不留下半成品

注意：

- 开启后，修改这条隧道的 SSH 主机/服务器端口或删除它之前需要先解除限制（否则旧端口的规则会残留）；服务器已无法访问时可以「仍要删除」
- root 始终可以自行删除规则，这个功能防的是同一台服务器上的**其他普通用户**
- 服务器上如果还有 FgyTunnel 遗留的 nft 表 `fgy_proxy_guard`，它不受本开关控制；开启/解除时会检测并提示，但不会擅自删除
- 只限制 IPv4 `127.0.0.1`（隧道本身也只绑定这个地址）

## License

MIT
