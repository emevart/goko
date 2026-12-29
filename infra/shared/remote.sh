#!/usr/bin/env bash
# Выполняется на общей машине от root, зовёт move.sh. Значений переменных не печатает никогда, только имена.
#   remote.sh check                         готова ли машина; только читает
#   remote.sh env <имя=значение>...         прежний .env — на вход; берутся только нужные переменные, новые — из аргументов
#   remote.sh data | web                    архив tar.gz на вход -> /opt/goko/data | /opt/goko/web
#   remote.sh render                        livekit.yaml из шаблона
#   remote.sh ports open | close            сетевой экран машины (группа безопасности облака — отдельно)
#   remote.sh pull | up | down | status
#   remote.sh site on | off                 адреса в общем Caddy, под общим замком, с возвратом
# Переменные GOKO_* в начале — для тестов на подставных командах; sudo их не передаёт.
set -euo pipefail
ROOT=${GOKO_ROOT:-/opt/goko}
CADDY=${GOKO_CADDY:-/etc/caddy}
LOCK=${GOKO_LOCK:-/run/caddy-sites.lock}
CERT_WAIT=${GOKO_CERT_WAIT:-300}
HERE=$(cd "$(dirname "$0")" && pwd)
ENV_FILE=$ROOT/.env
SITE=$CADDY/sites/goko.caddy
MARK='infra/shared/remote.sh проекта goko'
# Снаружи — только это; 80 и 443 на машине уже открыты. Порты TURN 30200–30399 не открываются (livekit.yaml).
PORTS="7881/tcp 3478/udp 30000:30199/udp"
# Что переезжает из прежнего .env. Остальное остаётся там: токен облака и пути ПК этой машине не нужны.
CARRY="LIVEKIT_API_KEY LIVEKIT_API_SECRET OPENAI_API_KEY APP_KEY ENGINE_KEY AGENT_NAME VOICE_MODE GOKO_VOICE GOKO_PLAYER_MODE VOICE_SESSION_MAX_MS SESSION_TTL_MS ENGINE_MOVE_DELAY_MS"
FRESH="WEB_HOST LK_HOST LIVEKIT_URL GOKO_TAG NODE_PUBLIC_IP NODE_PRIVATE_IP OPENAI_RELAY_HOST OPENAI_RELAY_PORT"
NEED="LIVEKIT_API_KEY LIVEKIT_API_SECRET OPENAI_API_KEY APP_KEY ENGINE_KEY $FRESH"

die() { echo "[X] $*" >&2; exit 1; }
# Переменная из файла так, как её прочтёт compose: оболочкой, с отрезанным комментарием.
value() { ( set -a; . "${2:-$ENV_FILE}"; set +a; printenv "$1" || true ); }
dc() { ( set -a; . "$ENV_FILE"; set +a; docker compose --env-file "$ENV_FILE" -f "$HERE/docker-compose.yml" "$@" ); }
# Код ответа адреса на самой машине, мимо DNS; 000 — нет ответа.
code() { curl -sS -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$1:443:127.0.0.1" "https://$1/" 2>/dev/null || true; }
fill() {
  local text name
  text=$(<"$1"); shift
  for name in "$@"; do text=${text//__${name}__/$(value "$name")}; done
  printf '%s\n' "$text"
}

check() {
  local bad=0 p
  say() { if [ "$1" = 0 ]; then echo "[OK] $2"; else echo "[X] $2"; bad=1; fi; }
  try() { local text=$1; shift; if "$@" >/dev/null 2>&1; then say 0 "$text"; else say 1 "$text"; fi; }
  try "Docker и compose" docker compose version
  # образ движка собран под AVX2: без него KataGo упадёт при старте
  try "процессор с AVX2" grep -qm1 avx2 /proc/cpuinfo
  try "Caddy работает" systemctl is-active caddy
  try "Caddy подключает sites/*.caddy" grep -qxF 'import /etc/caddy/sites/*.caddy' "$CADDY/Caddyfile"
  try "сетевой экран включён" bash -c 'ufw status | grep -q "Status: active"'
  if [ "$(df --output=avail -BM / | tail -n 1 | tr -dc 0-9)" -gt 6144 ]; then say 0 "свободно больше 6 ГБ диска"; else say 1 "свободно меньше 6 ГБ диска: образы занимают около 2,5"; fi
  if [ "$(free -m | awk '/^Mem:/{print $7}')" -gt 1800 ]; then say 0 "доступно больше 1,8 ГБ памяти"; else say 1 "доступно меньше 1,8 ГБ памяти: Гоко займёт 1,3 в покое"; fi
  if [ -z "$(docker ps -q --filter label=com.docker.compose.project=goko 2>/dev/null)" ]; then
    for p in 8787 7880 7881; do try "порт $p/tcp свободен" bash -c "! ss -Hltn 'sport = :$p' | grep -q ."; done
    try "порт 3478/udp свободен" bash -c "! ss -Hlun 'sport = :3478' | grep -q ."
  fi
  echo "Внутренний адрес машины: $(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  return "$bad"
}

# Новый файл собирается рядом и встаёт на место одним переименованием; прежний остаётся как .env.was.
make_env() {
  local new=$ENV_FILE.new pair name kept bad=""
  umask 077
  kept=$(tr ' ' '|' <<<"$CARRY")
  { tr -d '\r' | grep -E "^($kept)=" || true; } > "$new"
  # на прежнем сервере MAX_SESSIONS поднимали для приёмки; пределы памяти здесь рассчитаны на 3
  echo "MAX_SESSIONS=3" >> "$new"
  for pair in "$@"; do
    name=${pair%%=*}
    [[ " $FRESH " == *" $name "* ]] || bad="$bad $name(незнакомая)"
    [[ ${pair#*=} =~ ^[A-Za-z0-9.:/_-]+$ ]] || bad="$bad $name(недопустимые знаки)"
    printf '%s\n' "$pair" >> "$new"
  done
  if [ -z "$bad" ]; then for name in $NEED; do [ -n "$(value "$name" "$new")" ] || bad="$bad $name"; done; fi
  if [ -n "$bad" ]; then rm -f "${ENV_FILE:?}.new"; die "нет годных значений:$bad. Прежний файл не изменён"; fi
  if [ -f "$ENV_FILE" ]; then cp -p "$ENV_FILE" "$ENV_FILE.was"; fi
  mv "$new" "$ENV_FILE"
  echo "[OK] $ENV_FILE: $(cut -d= -f1 "$ENV_FILE" | tr '\n' ' ')"
}

# Папка целиком из архива, прежняя остаётся как .was.
unpack() {
  local at=$ROOT/$1 new=$ROOT/.$1.new
  if [ "$1" = data ]; then
    # здесь уже играли: партии прежнего сервера затёрли бы новые
    if [ -e "$ROOT/.live" ]; then cat >/dev/null; echo "[!] на этой машине Гоко уже открывали, партии здесь свои: прежние не копирую"; return; fi
    if [ -n "$(docker ps -q --filter label=com.docker.compose.project=goko --filter label=com.docker.compose.service=game-server)" ]; then die "game-server работает и держит партии в памяти: сначала remote.sh down"; fi
  fi
  rm -rf -- "${ROOT:?}/.$1.new"
  mkdir -p "$new"
  tar -xzf - -C "$new" --no-same-owner
  if [ "$1" = data ]; then
    # снапшоты пишет node (uid 1000) в контейнере
    mkdir -p "$new/games"
    chown -R 1000:1000 "$new/games"
  else
    [ -f "$new/index.html" ] || die "в архиве страницы нет index.html: прежняя не тронута"
    chmod -R u=rwX,go=rX "$new"
  fi
  rm -rf -- "${ROOT:?}/$1.was"
  if [ -e "$at" ]; then mv -T "$at" "$at.was"; fi
  mv -T "$new" "$at"
  echo "[OK] $at: файлов $(find "$at" -type f | wc -l)"
}

render() {
  local text
  text=$(fill "$HERE/livekit.yaml" NODE_PUBLIC_IP NODE_PRIVATE_IP)
  if grep -v '^ *#' <<<"$text" | grep -q '__[A-Z_]*__'; then die "livekit.yaml: осталась неподставленная метка"; fi
  printf '%s\n' "$text" > "$ROOT/livekit.yaml"
  chmod 644 "$ROOT/livekit.yaml"
  echo "[OK] $ROOT/livekit.yaml"
}

ports() {
  local p
  for p in $PORTS; do
    if [ "$1" = open ]; then ufw allow "$p" comment goko >/dev/null; else ufw delete allow "$p" >/dev/null 2>&1 || true; fi
  done
  echo "[OK] ufw, $1: $PORTS"
}

# Все имена из нынешних настроек Caddy. Там же лежит метка личной ссылки Human API: наружу идут только имена.
hosts() {
  caddy adapt --adapter caddyfile --config "$CADDY/Caddyfile" 2>/dev/null | python3 -c '
import json, sys
found = set()
def walk(x):
    if isinstance(x, dict):
        for k, v in x.items():
            if k == "host" and isinstance(v, list):
                found.update(h for h in v if isinstance(h, str) and "*" not in h)
            else:
                walk(v)
    elif isinstance(x, list):
        for v in x:
            walk(v)
walk(json.load(sys.stdin))
print("\n".join(sorted(found)))'
}
# Сосед, который отвечал до нас, обязан отвечать так же и после.
same() {
  local host want
  while read -r host want; do [ "$(code "$host")" = "$want" ] || { silent=$host; return 1; }; done <<<"$before"
}
within() { local end=$((SECONDS + $1)); shift; until "$@"; do [ "$SECONDS" -lt "$end" ] || return 1; sleep "${GOKO_PAUSE:-2}"; done; }
own() { [ "$(code "$web")" = 200 ] && [ "$(code "$lk")" = 200 ]; }

undo_site() {
  trap - EXIT; trap '' HUP INT TERM
  set +e
  echo "[X] возвращаю прежние настройки Caddy" >&2
  if [ -f "$SITE.was" ]; then mv -T "$SITE.was" "$SITE"; else rm -f "${SITE:?}"; fi
  systemctl restart caddy
  if within "${GOKO_BACK_WAIT:-30}" same; then echo "[!] вернул, соседи отвечают как раньше" >&2
  else echo "[X] после возврата не отвечает $silent: нужен человек, journalctl -u caddy -n 50" >&2; fi
  exit 1
}

site() {
  local want=$1 try host c
  exec 9> "$LOCK"
  flock -w 60 9 || die "Caddy занят другой выкладкой: повторить через несколько минут"
  if [ -f "$SITE" ] && ! grep -qF "$MARK" "$SITE"; then die "$SITE написан не нами: разобраться руками"; fi
  if [ "$want" = off ] && [ ! -f "$SITE" ]; then echo "[OK] адресов Гоко в Caddy нет"; return; fi
  web=$(value WEB_HOST) lk=$(value LK_HOST) before="" silent=""
  while read -r host; do
    if [ -z "$host" ] || [ "$host" = "$web" ] || [ "$host" = "$lk" ]; then continue; fi
    c=$(code "$host")
    if [ "$c" = 000 ]; then echo "[!] $host не отвечает ещё до нас"; else before="$before${before:+$'\n'}$host $c"; fi
  done <<<"$(hosts)"
  [ -n "$before" ] || die "не отвечает ни один сосед или настройки Caddy не читаются: сначала разобраться с ними"
  if [ "$want" = on ]; then
    # Настройка целиком, какой она станет, — в папке только для root: в Caddyfile лежит метка закрытого сайта.
    try=$(mktemp -d)
    mkdir "$try/sites"
    cp "$CADDY"/sites/*.caddy "$try/sites/" 2>/dev/null || true
    fill "$HERE/goko.caddy" WEB_HOST LK_HOST > "$try/sites/goko.caddy"
    (umask 077; sed "s#^import /etc/caddy/sites/#import $try/sites/#" "$CADDY/Caddyfile" > "$try/Caddyfile")
    c=0
    caddy validate --adapter caddyfile --config "$try/Caddyfile" >/dev/null 2>&1 || c=1
    install -m 0644 "$try/sites/goko.caddy" "$CADDY/sites/.goko"
    rm -rf -- "${try:?}"
    [ "$c" = 0 ] || die "настройки не прошли caddy validate, ничего не изменено"
  fi
  if [ -f "$SITE" ]; then cp -p "$SITE" "$SITE.was"; else rm -f "${SITE:?}.was"; fi
  trap undo_site EXIT; trap 'exit 1' HUP INT TERM
  if [ "$want" = on ]; then mv -T "$CADDY/sites/.goko" "$SITE"; else rm -f "${SITE:?}"; fi
  # admin API у Caddy выключен: новые настройки берёт только перезапуск, соединения всех адресов рвутся примерно на секунду
  systemctl restart caddy || die "Caddy не перезапустился"
  within "${GOKO_NEAR_WAIT:-30}" same || die "после перезапуска не отвечает сосед $silent"
  if [ "$want" = on ]; then
    # первый сертификат приходит не сразу
    within "$CERT_WAIT" own || die "$web или $lk не ответил 200 за $CERT_WAIT с: journalctl -u caddy"
    same || die "пока ждали сертификат, замолчал $silent"
    : > "$ROOT/.live"
  fi
  trap - EXIT HUP INT TERM
  rm -f "${SITE:?}.was"
  echo "[OK] адреса Гоко: $want, соседи отвечают как раньше"
}

case "${1:-}" in
  check) check ;;
  env) shift; make_env "$@" ;;
  data | web) unpack "$1" ;;
  render) render ;;
  ports) [[ ${2:-} =~ ^(open|close)$ ]] || die "ports open | close"; ports "$2" ;;
  pull) dc pull --quiet; echo "[OK] образы на машине" ;;
  up)
    # движок греется до 5 минут, --wait ждёт здоровья всех
    if ! dc up -d --remove-orphans --wait --wait-timeout 420; then
      dc ps -a --format '{{.Service}} {{.Status}}' >&2
      die "не все сервисы поднялись: docker logs goko-<сервис>-1"
    fi
    dc ps --format '{{.Service}} {{.Status}}'
    ;;
  down) if [ -f "$ENV_FILE" ]; then dc down; fi; echo "[OK] контейнеры Гоко остановлены, партии и .env на месте" ;;
  status) dc ps -a --format '{{.Service}} {{.Status}}'; docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}'; free -m | head -3 ;;
  site) [[ ${2:-} =~ ^(on|off)$ ]] || die "site on | off"; site "$2" ;;
  *) echo "remote.sh check | env | data | web | render | ports | pull | up | down | status | site" >&2; exit 2 ;;
esac
