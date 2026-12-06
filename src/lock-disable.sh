# CAD-V1 Tunnel：解除服务器 127.0.0.1:<端口> 的身份限制（由守护进程通过 root 别名以 `sh -s` 执行）
# 不需要以隧道身份登录：即使该账户已失效也能解除。会同时清理 b471ec5 版本留下的无注释旧规则。
set -u
port=__PORT__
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
[ "$(id -u)" = 0 ] || fail NOT_ROOT
if [ -n "$machine" ] && [ "$(machine_id)" != "$machine" ]; then fail WRONG_HOST; fi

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

if command -v systemctl >/dev/null 2>&1; then
  systemctl disable --now "$tag.service" >/dev/null 2>&1
fi
rm -f "$unit" "$unit.tmp"
if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload >/dev/null 2>&1
  systemctl reset-failed "$tag.service" >/dev/null 2>&1
fi
if command -v iptables >/dev/null 2>&1; then
  purge
  if iptables -w -S OUTPUT 2>/dev/null | grep -q -e "--comment $tag "; then
    fail RULES_LEFT "$(iptables -w -S OUTPUT 2>&1 | grep -e "$tag" | head -n 3)"
  fi
fi
if command -v nft >/dev/null 2>&1; then
  for t in 'inet fgy_proxy_guard' 'ip fgy_proxy_guard' 'ip6 fgy_proxy_guard'; do
    # shellcheck disable=SC2086
    if nft list table $t >/dev/null 2>&1; then say "LEGACY=$t"; fi
  done
fi
say "RESULT=OK"
say "END=1"
