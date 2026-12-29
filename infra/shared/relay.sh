#!/usr/bin/env bash
# Узел за границей, через который Гоко ходит к OpenAI. От root на Debian или Ubuntu с systemd:
#   relay.sh on <порт> <адрес общей машины>    повтор с другим адресом или портом заменяет прежние
#   relay.sh off | status
# Ставить нечего: systemd-socket-proxyd из самого systemd передаёт поток TCP только на api.openai.com:443. Содержимого узел
# не видит (TLS — между Гоко и OpenAI), ключей не хранит. Чужих отсекает сам сокет (IPAddressDeny), что бы ни было разрешено
# в сетевом экране узла; «on» проверяет это на деле и без отказа чужому не включается.
set -euo pipefail
UNITS=/etc/systemd/system
NAME=goko-openai-relay
SOCKET=$UNITS/$NAME.socket
SERVICE=$UNITS/$NAME.service
PROXY=/usr/lib/systemd/systemd-socket-proxyd
[ -x "$PROXY" ] || PROXY=/lib/systemd/systemd-socket-proxyd
die() { echo "[X] $*" >&2; exit 1; }
rules() { ufw show added 2>/dev/null | sed -n "s/^ufw //p" | sed "s/ comment '.*'\$//"; }
has() { grep -qxF -- "$1" <<<"$(rules)"; }
# Снять прежний узел: правило экрана — только если его добавлял этот скрипт (строка «# ufw:» в файле сокета).
drop() {
  local rule=""
  if [ -f "$SOCKET" ]; then rule=$(sed -n 's/^# ufw: //p' "$SOCKET"); fi
  systemctl disable --now "$NAME.socket" "$NAME.service" >/dev/null 2>&1 || true
  if [ -n "$rule" ] && has "$rule"; then
    # shellcheck disable=SC2086
    ufw delete $rule >/dev/null
    if has "$rule"; then die "правило ufw не снялось: $rule"; fi
  fi
  rm -f /etc/systemd/system/goko-openai-relay.socket /etc/systemd/system/goko-openai-relay.service
  systemctl daemon-reload
}
on() {
  local port=$1 client=$2 rule note=""
  [[ $port =~ ^[0-9]{2,5}$ ]] || die "порт — число"
  [[ $client =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "адрес общей машины — x.x.x.x"
  [ -x "$PROXY" ] || die "нет systemd-socket-proxyd"
  drop
  [ -z "$(ss -Hltn "sport = :$port")" ] || die "порт $port занят другой программой"
  rule="allow from $client to any port $port proto tcp"
  if ! has "$rule"; then note="# ufw: $rule"; fi
  cat > "$SOCKET" <<UNIT
$note
[Unit]
Description=Goko: stream to api.openai.com, one client only

[Socket]
ListenStream=0.0.0.0:$port
IPAddressAllow=$client
IPAddressDeny=any
NoDelay=yes
KeepAlive=yes
KeepAliveTimeSec=60

[Install]
WantedBy=sockets.target
UNIT
  # Список службы не касается сокета, полученного от systemd: у неё только выход в интернет, внутренние сети закрыты.
  cat > "$SERVICE" <<UNIT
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
  systemctl start "$NAME.socket" || { drop; die "сокет не поднялся: узел снят"; }
  # На ядре без фильтра BPF запрет молча не действовал бы. Сам узел — чужой: его соединение обязано не пройти.
  if [ "$client" != 127.0.0.1 ] && timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
    drop
    die "сокет принял чужой адрес, запрет на этой системе не действует: узел снят"
  fi
  if [ -n "$note" ]; then
    # shellcheck disable=SC2086
    ufw $rule comment "$NAME" >/dev/null || { drop; die "ufw не принял правило: узел снят"; }
  fi
  echo "[OK] узел слушает порт $port, пускает один адрес, чужому отказал"
}
case "${1:-}" in
  on) on "${2:-}" "${3:-}" ;;
  off) drop; echo "[OK] узел снят" ;;
  status) systemctl --no-pager --lines=0 status "$NAME.socket" "$NAME.service" || true ;;
  *) echo "relay.sh on <порт> <адрес> | off | status" >&2; exit 2 ;;
esac
