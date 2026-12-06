set -eu
port=__PORT__
systemctl disable --now cadv1-lock-$port >/dev/null 2>&1 || true
rm -f /etc/systemd/system/cadv1-lock-$port.service
systemctl daemon-reload
echo OK
