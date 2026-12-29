#!/usr/bin/env bash
# Только для CI (задание shared): настройки общей машины настоящими программами на чистой одноразовой Ubuntu. Ключей OpenAI
# нет: ответ 401 с проверенным сертификатом значит, что запрос дошёл до самого OpenAI. Образы Гоко не нужны.
set -euo pipefail
[ -n "${CI:-}" ] || { echo "[X] скрипт меняет машину, он только для CI" >&2; exit 2; }
trap 'echo "[X] ci-check: строка $LINENO" >&2' ERR
HERE=$(cd "$(dirname "$0")" && pwd)
me=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
dc() { sudo bash -c 'set -a; . /opt/goko/.env; set +a; exec docker compose --env-file /opt/goko/.env -f "$@"' dc "$HERE/docker-compose.yml" "$@"; }

echo "== .env и livekit.yaml собирает remote.sh"
sudo install -d /opt/goko
printf '%s\n' LIVEKIT_API_KEY=cikey "LIVEKIT_API_SECRET=$(openssl rand -hex 32)" OPENAI_API_KEY=none APP_KEY=ci ENGINE_KEY=ci \
  | sudo bash "$HERE/remote.sh" env WEB_HOST=goko.example LK_HOST=lk.example LIVEKIT_URL=wss://lk.example GOKO_TAG=ci \
    NODE_PUBLIC_IP=192.0.2.1 "NODE_PRIVATE_IP=$me" "OPENAI_RELAY_HOST=$me" OPENAI_RELAY_PORT=9443
sudo bash "$HERE/remote.sh" render
dc config -q && echo "[OK] compose разобран"

echo "== Caddy: глобальные настройки общей машины и наш файл"
work=$(mktemp -d)
{ printf '{\n\tadmin off\n\tservers {\n\t\tmax_header_size 16KiB\n\t\ttimeouts {\n\t\t\tread_header 10s\n\t\t\tread_body 15s\n\t\t\tidle 2m\n\t\t}\n\t}\n}\n'
  sed -e 's/__WEB_HOST__/goko.example/; s/__LK_HOST__/lk.example/' "$HERE/goko.caddy"; } > "$work/Caddyfile"
docker run --rm -v "$work:/c:ro" caddy:2.11 caddy validate --adapter caddyfile --config /c/Caddyfile 2>&1 | tail -n 1

echo "== узел к OpenAI, HAProxy и LiveKit"
# у одноразовой машины экран выключен, порт закрыт самой сетью GitHub
sudo RELAY_NO_UFW_CHECK=1 bash "$HERE/relay.sh" on 9443 "$me"
dc up -d --wait --wait-timeout 90 openai-egress livekit || { dc ps -a; dc logs openai-egress livekit; exit 1; }
dc ps --format '{{.Service}} {{.Status}}'
dc logs livekit 2>&1 | grep -F 'using explicit node IP' | grep -F '"advertiseInternalIP": true' >/dev/null && echo "[OK] LiveKit взял заданный адрес и внутренний рядом с ним"
dc logs livekit 2>&1 | grep -iE '"rtc.portICERange": *\[30000, *30199\]|"turn.relay_range_start": *30200' | cut -c 1-300
# сигналинг не виден с внешнего адреса машины
if curl -s --max-time 3 "http://$me:7880/" >/dev/null; then echo "[X] 7880 открыт наружу" >&2; exit 1; fi
echo "[OK] 7880 слушает только сама машина"

probe='
const https = require("node:https"), dns = require("node:dns/promises");
(async () => {
  const { address } = await dns.lookup("api.openai.com");
  if (!/^(10|172|192)\./.test(address)) throw new Error("имя ведёт мимо openai-egress");
  for (let i = 0; i < 20; i++) {
    const r = await fetch("https://api.openai.com/v1/models"); await r.arrayBuffer();
    if (r.status !== 401) throw new Error("HTTPS: " + r.status);
  }
  for (const path of ["/v1/realtime?model=gpt-realtime", "/v1/live/sessions"]) {
    const status = await new Promise((done, fail) => {
      const q = https.request({ host: "api.openai.com", path, headers: { Connection: "Upgrade", Upgrade: "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==" } });
      q.on("response", (r) => { r.resume(); done(r.statusCode); }).on("upgrade", (r, s) => { s.destroy(); done(101); }).on("error", fail).end();
    });
    console.log("[OK] WebSocket", path, status);
  }
  console.log("[OK] HTTPS: 20 запросов, 401");
})().catch((e) => { console.error("[X]", e.message, e.cause?.code ?? ""); process.exit(1); });'
docker run --rm --network goko_default node:22-bookworm-slim node -e "$probe"

echo "== узел выключен: напрямую ничего не уходит"
sudo bash "$HERE/relay.sh" off 9443 "$me"
if docker run --rm --network goko_default node:22-bookworm-slim node -e "$probe" 2>/dev/null; then echo "[X] запрос прошёл без узла" >&2; exit 1; fi
echo "[OK] без узла вызов падает"
dc down
