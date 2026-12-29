#!/usr/bin/env bash
# Переезд Гоко на общую машину и дорога назад. Запускает агент с ПК после «да» founder'а; порядок — docs/runbooks/obshchaya-mashina.md.
#   move.sh check      обе машины готовы? только читает
#   move.sh prepare    файлы, .env, страница, livekit.yaml, образы; ничего не запускает и не открывает
#   move.sh start      порты, свежие партии, контейнеры, адреса в Caddy
#   move.sh back       снять адреса, остановить контейнеры, закрыть порты; прежний сервер всё это время работает сам
#   move.sh status
# Прежний сервер только читается. .env и партии идут потоком с машины на машину: на диск ПК и на экран не попадают.
# Адреса машин в репозитории не хранятся, всё — переменными:
#   GOKO_OLD            алиас ssh прежнего сервера (по умолчанию goko)
#   GOKO_NEW_SSH        команда входа на общую машину целиком: ssh -i … -J … пользователь@адрес (sudo без пароля)
#   GOKO_WEB_HOST, GOKO_LK_HOST            новые адреса страницы и LiveKit
#   GOKO_NODE_PUBLIC_IP, GOKO_NODE_PRIVATE_IP   внешний и внутренний адрес общей машины
#   GOKO_RELAY_HOST, GOKO_RELAY_PORT       узел к OpenAI (relay.sh)
#   GOKO_TAG            полный SHA коммита, из которого workflow images собрал образы
set -euo pipefail
trap 'echo "[X] move: ошибка на строке $LINENO" >&2' ERR
HERE=$(cd "$(dirname "$0")" && pwd)
OLD=${GOKO_OLD:-goko}
FILES="docker-compose.yml haproxy.cfg livekit.yaml goko.caddy remote.sh"
need() { local n; for n in "$@"; do [ -n "${!n:-}" ] || { echo "[X] move: нужна переменная $n" >&2; exit 2; }; done; }
need GOKO_NEW_SSH
read -ra NEW <<<"$GOKO_NEW_SSH"
old() { ssh -o BatchMode=yes "$OLD" "$@"; }
# Аргументы уходят строкой в чужую оболочку, поэтому каждый — в кавычках.
new() { "${NEW[@]}" "sudo bash /opt/goko/shared/remote.sh $(printf '%q ' "$@")"; }
# shellcheck disable=SC2086
send() { tar -C "$HERE" -czf - $FILES | "${NEW[@]}" 'sudo install -d -m 0755 /opt/goko /opt/goko/shared && sudo tar -xzf - -C /opt/goko/shared --no-same-owner'; }

case "${1:-}" in
  check)
    old 'test -r /opt/goko/.env && test -d /opt/goko/data/games && test -f /opt/goko/web/index.html' || { echo "[X] на прежнем сервере нет .env, партий или страницы" >&2; exit 1; }
    echo "[OK] прежний сервер читается"
    # без файлов на машине: проверка не оставляет следов
    "${NEW[@]}" 'sudo bash -s -- check' < "$HERE/remote.sh"
    ;;
  prepare)
    need GOKO_WEB_HOST GOKO_LK_HOST GOKO_NODE_PUBLIC_IP GOKO_NODE_PRIVATE_IP GOKO_RELAY_HOST GOKO_RELAY_PORT GOKO_TAG
    [[ $GOKO_TAG =~ ^[0-9a-f]{40}$ ]] || { echo "[X] GOKO_TAG — полный SHA коммита" >&2; exit 2; }
    send
    old 'cat /opt/goko/.env' | new env "WEB_HOST=$GOKO_WEB_HOST" "LK_HOST=$GOKO_LK_HOST" "LIVEKIT_URL=wss://$GOKO_LK_HOST" "GOKO_TAG=$GOKO_TAG" \
      "NODE_PUBLIC_IP=$GOKO_NODE_PUBLIC_IP" "NODE_PRIVATE_IP=$GOKO_NODE_PRIVATE_IP" "OPENAI_RELAY_HOST=$GOKO_RELAY_HOST" "OPENAI_RELAY_PORT=$GOKO_RELAY_PORT"
    # страница — та же сборка: APP_KEY в ней прежний, а адрес API она берёт из строки браузера
    old 'tar -C /opt/goko/web -czf - .' | new web
    new render
    new pull
    echo "[OK] подготовлено, ничего не запущено"
    ;;
  start)
    new ports open
    new down
    old 'tar -C /opt/goko/data -czf - .' | new data
    new up
    new site on
    ;;
  back)
    new site off
    new down
    new ports close
    echo "[OK] на общей машине Гоко выключен; прежний адрес работает на прежнем сервере"
    ;;
  status) new status ;;
  *) echo "move.sh check | prepare | start | back | status" >&2; exit 2 ;;
esac
