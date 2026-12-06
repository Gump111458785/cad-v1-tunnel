# CAD-V1 Tunnel：限制服务器 127.0.0.1:<端口> 只允许指定 UID 使用
# 由守护进程通过同一台服务器的 root 别名以 `sh -s` 执行；结果以 CADV1_ 前缀的行输出。
# 设计要点：
#   - 先做完所有检查（root、同一台机器、systemd、iptables 能力），任何一项不满足都不改动服务器
#   - 两条规则：拦截其他用户连接该端口（dport），并拦截其他用户冒充该端口应答（sport，防止隧道断开时端口被抢占）
#   - systemd 常驻单元每 20 秒自检一次规则，防火墙重载（firewalld/ufw/docker）清掉后会自动补回；停止单元时删除规则
#   - 启动失败自动回滚，不留下半成品
set -u
port=__PORT__
uid=__UID__
machine='__MACHINE__'
tag="cadv1-lock-$port"
unit="/etc/systemd/system/$tag.service"

say() { echo "CADV1_$1"; }
fail() {
  say "RESULT=$1"
  if [ -n "${2:-}" ]; then say "DETAIL=$(printf '%s' "$2" | tr '\r\n' '  ' | cut -c1-300)"; fi
  say "END=1"
  exit 0
}
machine_id() {
  m=$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)
  [ -n "$m" ] || m="boot:$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
  printf '%s' "$m"
}

case "$port" in ''|*[!0-9]*) fail BAD_INPUT ;; esac
case "$uid" in ''|*[!0-9]*) fail BAD_INPUT ;; esac
[ "$(id -u)" = 0 ] || fail NOT_ROOT
if [ -n "$machine" ] && [ "$(machine_id)" != "$machine" ]; then fail WRONG_HOST; fi
command -v iptables >/dev/null 2>&1 || fail NO_IPTABLES
{ command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; } || fail NO_SYSTEMD

R1="-o lo -p tcp -d 127.0.0.1 --dport $port -m owner ! --uid-owner $uid -m comment --comment $tag -j REJECT"
R2="-o lo -p tcp -s 127.0.0.1 --sport $port -m owner ! --uid-owner $uid -m comment --comment $tag -j REJECT"

# 删除本端口的所有限制规则：带本工具注释的，以及 b471ec5 版本留下的无注释旧规则
purge() {
  iptables -w -S OUTPUT 2>/dev/null | while IFS= read -r line; do
    case "$line" in
      *"--comment $tag "*) ;;
      *"-d 127.0.0.1/32 -o lo -p tcp -m tcp --dport $port -m owner ! --uid-owner "*" -j REJECT"*) ;;
      *) continue ;;
    esac
    # shellcheck disable=SC2086
    iptables -w -D OUTPUT ${line#-A OUTPUT } 2>/dev/null || true
  done
}

# 能力预检：容器里的 root 常常没有 CAP_NET_ADMIN，或内核缺 owner/comment 模块
if ! out=$(iptables -w -I OUTPUT 1 $R1 2>&1); then fail IPTABLES_FAILED "$out"; fi
iptables -w -D OUTPUT $R1 2>/dev/null
if ! out=$(iptables -w -I OUTPUT 1 $R2 2>&1); then fail IPTABLES_FAILED "$out"; fi
iptables -w -D OUTPUT $R2 2>/dev/null

rollback() {
  systemctl disable --now "$tag.service" >/dev/null 2>&1
  rm -f "$unit" "$unit.tmp"
  systemctl daemon-reload >/dev/null 2>&1
  systemctl reset-failed "$tag.service" >/dev/null 2>&1
  purge
}

# 旧单元（可能是别的 UID）先停掉，再清干净本端口的旧规则，避免新旧两条规则叠加把所有人都拦住
systemctl stop "$tag.service" >/dev/null 2>&1
purge

cat > "$unit.tmp" <<EOF
[Unit]
Description=CAD-V1 Tunnel: allow only uid $uid to use 127.0.0.1:$port
After=network.target firewalld.service ufw.service netfilter-persistent.service iptables.service docker.service

[Service]
Type=simple
Environment="R1=$R1" "R2=$R2"
ExecStart=/bin/sh -c 'while :; do iptables -w -C OUTPUT \$\$R1 2>/dev/null || iptables -w -I OUTPUT 1 \$\$R1; iptables -w -C OUTPUT \$\$R2 2>/dev/null || iptables -w -I OUTPUT 1 \$\$R2; sleep 20; done'
ExecStopPost=/bin/sh -c 'while iptables -w -D OUTPUT \$\$R1 2>/dev/null; do :; done; while iptables -w -D OUTPUT \$\$R2 2>/dev/null; do :; done'
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
mv -f "$unit.tmp" "$unit"
systemctl daemon-reload

if ! out=$(systemctl restart "$tag.service" 2>&1); then rollback; fail START_FAILED "$out"; fi
i=0
while [ "$i" -lt 20 ]; do
  if iptables -w -C OUTPUT $R1 2>/dev/null && iptables -w -C OUTPUT $R2 2>/dev/null; then break; fi
  sleep 0.5 2>/dev/null || sleep 1
  i=$((i + 1))
done
if ! { iptables -w -C OUTPUT $R1 2>/dev/null && iptables -w -C OUTPUT $R2 2>/dev/null; }; then
  out=$(systemctl status "$tag.service" 2>&1 | tail -n 5)
  rollback
  fail START_FAILED "$out"
fi
if ! systemctl enable "$tag.service" >/dev/null 2>&1; then rollback; fail ENABLE_FAILED; fi

# FgyTunnel 遗留的 nft 表会绕过本开关继续拦截端口：只报告，不擅自删除别的软件的防火墙表
if command -v nft >/dev/null 2>&1; then
  for t in 'inet fgy_proxy_guard' 'ip fgy_proxy_guard' 'ip6 fgy_proxy_guard'; do
    # shellcheck disable=SC2086
    if nft list table $t >/dev/null 2>&1; then say "LEGACY=$t"; fi
  done
fi
say "RESULT=OK"
say "END=1"
