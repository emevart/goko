#!/usr/bin/env bash
# Узел за границей, через который Гоко ходит к OpenAI. От root на Debian или Ubuntu с systemd:
#   relay.sh on <порт> <адрес общей машины>    relay.sh off <порт> <адрес общей машины>    relay.sh status
# Ставить нечего: systemd-socket-proxyd из самого systemd передаёт поток TCP только на api.openai.com:443. Содержимого узел
# не видит (TLS — между Гоко и OpenAI), ключей не хранит, чужим закрыт сетевым экраном: порт открыт одному адресу.
set -euo pipefail
UNITS=${RELAY_UNITS:-/etc/systemd/system}
NAME=goko-openai-relay
PROXY=/usr/lib/systemd/systemd-socket-proxyd
[ -x "$PROXY" ] || PROXY=/lib/systemd/systemd-socket-proxyd
die() { echo "[X] $*" >&2; exit 1; }
args() {
  [[ ${1:-} =~ ^[0-9]{2,5}$ ]] || die "порт — число"
  [[ ${2:-} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "адрес общей машины — x.x.x.x"
}
case "${1:-}" in
  on)
    port=${2:-} client=${3:-}; args "$port" "$client"
    [ -x "$PROXY" ] || die "нет systemd-socket-proxyd"
    # без экрана порт был бы открыт всем
    if [ -z "${RELAY_NO_UFW_CHECK:-}" ]; then ufw status | grep -q "Status: active" || die "ufw выключен: ничего не изменено"; fi
    if [ ! -f "$UNITS/$NAME.socket" ] && ss -Hltn "sport = :$port" | grep -q .; then die "порт $port занят"; fi
    ufw allow from "$client" to any port "$port" proto tcp comment "$NAME" >/dev/null
    cat > "$UNITS/$NAME.socket" <<UNIT
[Unit]
Description=Goko: stream to api.openai.com, one client only

[Socket]
ListenStream=0.0.0.0:$port
NoDelay=yes
KeepAlive=yes
KeepAliveTimeSec=60

[Install]
WantedBy=sockets.target
UNIT
    cat > "$UNITS/$NAME.service" <<UNIT
[Unit]
Description=Goko: stream to api.openai.com
Requires=$NAME.socket
After=network-online.target

[Service]
ExecStart=$PROXY --connections-max=64 api.openai.com:443
DynamicUser=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
MemoryMax=64M
TasksMax=32
UNIT
    systemctl daemon-reload
    systemctl enable "$NAME.socket" >/dev/null 2>&1
    systemctl restart "$NAME.socket"
    echo "[OK] узел слушает порт $port"
    ;;
  off)
    port=${2:-} client=${3:-}; args "$port" "$client"
    systemctl disable --now "$NAME.socket" "$NAME.service" >/dev/null 2>&1 || true
    rm -f "${UNITS:?}/${NAME:?}.socket" "${UNITS:?}/${NAME:?}.service"
    systemctl daemon-reload
    ufw delete allow from "$client" to any port "$port" proto tcp >/dev/null 2>&1 || true
    echo "[OK] узел снят"
    ;;
  status) systemctl --no-pager --lines=0 status "$NAME.socket" "$NAME.service" || true ;;
  *) echo "relay.sh on <порт> <адрес> | off <порт> <адрес> | status" >&2; exit 2 ;;
esac
