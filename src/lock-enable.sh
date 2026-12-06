set -eu
port=__PORT__
uid=__UID__
case "$uid" in ''|*[!0-9]*) echo BAD_UID; exit 1 ;; esac
unit=/etc/systemd/system/cadv1-lock-$port.service
{
  echo '[Unit]'
  echo "Description=Restrict CAD-V1 proxy port $port to uid $uid"
  echo 'After=network-online.target'
  echo ''
  echo '[Service]'
  echo 'Type=oneshot'
  echo 'RemainAfterExit=yes'
  echo "ExecStart=/bin/sh -c 'iptables -C OUTPUT -o lo -p tcp -d 127.0.0.1 --dport $port -m owner ! --uid-owner $uid -j REJECT 2>/dev/null || iptables -I OUTPUT 1 -o lo -p tcp -d 127.0.0.1 --dport $port -m owner ! --uid-owner $uid -j REJECT'"
  echo "ExecStop=/bin/sh -c 'iptables -D OUTPUT -o lo -p tcp -d 127.0.0.1 --dport $port -m owner ! --uid-owner $uid -j REJECT 2>/dev/null || true'"
  echo ''
  echo '[Install]'
  echo 'WantedBy=multi-user.target'
} > "$unit"
systemctl daemon-reload
systemctl enable cadv1-lock-$port >/dev/null 2>&1
systemctl restart cadv1-lock-$port
echo OK
