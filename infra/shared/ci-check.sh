#!/usr/bin/env bash
# Только для CI (workflow Shared machine): весь переезд на одноразовой Ubuntu. Прежний сервер изображает папка /srv/old, общую
# машину — сам компьютер: Docker, ufw, Caddy под systemd с выключенным admin и соседом. Ключей OpenAI нет.
set -euo pipefail
[ -n "${CI:-}" ] || { echo "[X] скрипт меняет машину, он только для CI" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d)
me=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
# Узлом сначала служит сам OpenAI, по адресу: его имя внутри сети Гоко занимает openai-egress. Узел из relay.sh — ниже.
openai=$(getent ahostsv4 api.openai.com | awk 'NR == 1 {print $1}')
TAG=$(git -C "$HERE" rev-parse HEAD)
part() { echo; echo "== $*"; }
ok() { echo "[OK] $*"; }
fail() { echo "[X] $*" >&2; exit 1; }
trap 'rc=$?; if [ $rc != 0 ]; then echo "[X] ci-check: код $rc, строка $LINENO"; docker ps -a; sudo ufw show added; for c in voice-agent livekit openai-egress game-server go-engine; do echo "--- $c"; docker logs --tail 25 "goko-$c-1" 2>&1 | cut -c 1-400; done; sudo journalctl -u caddy -n 15 --no-pager -o cat | cut -c 1-300; fi' EXIT

part "машина: ufw, Caddy, сосед"
haproxy=$(sed -n 's/^    image: \(haproxy.*\)$/\1/p' "$HERE/docker-compose.yml")
docker create --name caddy-bin caddy:2.11 >/dev/null
docker cp caddy-bin:/usr/bin/caddy "$W/caddy"; docker rm caddy-bin >/dev/null
sudo install -m 0755 "$W/caddy" /usr/bin/caddy
sudo install -d /etc/caddy/sites /opt/goko
# глобальные настройки — как на общей машине; local_certs: свой центр сертификатов вместо Let's Encrypt
sudo tee /etc/caddy/Caddyfile >/dev/null <<'CADDY'
{
	admin off
	local_certs
	servers {
		max_header_size 16KiB
		timeouts {
			read_header 10s
			read_body 15s
			idle 2m
		}
	}
}
neighbour.example {
	respond "I am here" 200
}
import /etc/caddy/sites/*.caddy
CADDY
sudo tee /etc/systemd/system/caddy.service >/dev/null <<'UNIT'
[Service]
Type=notify
Environment=HOME=/root
ExecStart=/usr/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
UNIT
sudo systemctl daemon-reload
sudo systemctl start caddy
for p in 22/tcp 80/tcp 443/tcp; do sudo ufw allow "$p" >/dev/null; done
# правило соседа совпадает с нашим: его нельзя ни присвоить, ни снять
sudo ufw allow 7881/tcp comment neighbour >/dev/null
sudo ufw --force enable >/dev/null
sudo ufw show added > "$W/ufw-before"
site_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$1:443:127.0.0.1" "https://$1/" || true; }
for _ in $(seq 20); do [ "$(site_code neighbour.example)" = 200 ] && break; sleep 1; done
[ "$(site_code neighbour.example)" = 200 ] || fail "сосед не отвечает"
ok "сосед отвечает"

part "прежний сервер и вход на машины"
sudo install -d -m 0777 /srv/old
mkdir -p /srv/old/data/games /srv/old/web
echo '<!doctype html><p>goko' > /srv/old/web/index.html
key=ci-$(openssl rand -hex 16)
printf '%s\n' LIVEKIT_API_KEY=cikey "LIVEKIT_API_SECRET=$key" "OPENAI_API_KEY=$key" 'APP_KEY=ci(odd   # хвост' ENGINE_KEY=ci "HETZNER_API=$key" MAX_SESSIONS=8 > /srv/old/.env
mkdir "$W/bin"
printf '#!/usr/bin/env bash\nc=${*: -1}\nexec bash -c "${c//\\/opt\\/goko//srv/old}"\n' > "$W/bin/ssh"
# sudo не передаёт переменных, поэтому короткое ожидание сертификата вписывается в саму команду
printf '#!/usr/bin/env bash\nc=${*: -1}\nexec bash -c "${c/#sudo bash/sudo ${NEW_ENV:-} bash}"\n' > "$W/bin/new-ssh"
chmod +x "$W/bin/ssh" "$W/bin/new-ssh"
export PATH="$W/bin:$PATH" GOKO_NEW_SSH=new-ssh GOKO_WEB_HOST=goko.example GOKO_LK_HOST=lk.example GOKO_NODE_PUBLIC_IP=192.0.2.1 \
  GOKO_NODE_PRIVATE_IP=$me GOKO_RELAY_HOST=$openai GOKO_RELAY_PORT=443 GOKO_TAG=$TAG
move() { bash "$HERE/move.sh" "$@"; }

part "образы: собрать, упаковать как артефакт, убрать и загрузить"
bash "$HERE/images.sh" "$TAG" "$W/images.tar.gz" > "$W/build.log" 2>&1 || { tail -n 60 "$W/build.log"; fail "образы не собрались"; }
tail -n 1 "$W/build.log"
docker image rm "goko-game-server:$TAG" "goko-go-engine:$TAG" "goko-voice-agent:$TAG" >/dev/null
(cd "$W" && python3 -c 'import zipfile; zipfile.ZipFile("a.zip", "w").write("images.tar.gz")' && rm images.tar.gz)
sha=$(sha256sum "$W/a.zip" | cut -d ' ' -f 1)

move check
move prepare | tee "$W/said"
if grep -q "$key" "$W/said"; then fail "prepare напечатал значение"; fi
printf 'url = "file://%s"\n' "$W/a.zip" | sudo GOKO_PROTO==file bash /opt/goko/shared/remote.sh images "$sha" "$TAG"
if printf 'url = "file://%s"\n' "$W/a.zip" | sudo GOKO_PROTO==file bash /opt/goko/shared/remote.sh images "${sha//[0-9]/0}" "$TAG" 2>/dev/null; then fail "архив с чужой суммой загружен"; fi
rm "$W/a.zip"

clean() {
  [ -z "$(docker ps -aq --filter label=com.docker.compose.project=goko)" ] || fail "остались контейнеры"
  [ ! -e /etc/caddy/sites/goko.caddy ] || fail "остались адреса в Caddy"
  sudo ufw show added | diff "$W/ufw-before" - || fail "правила ufw не такие, как до нас"
  [ "$(site_code neighbour.example)" = 200 ] || fail "сосед замолчал"
}

part "запуск, который не удался: страницы нет, адрес не отвечает 200"
sudo mv /opt/goko/web/index.html "$W/index.html"
if NEW_ENV='GOKO_CERT_WAIT=5' move start > "$W/said" 2>&1; then cat "$W/said"; fail "start не заметил, что адрес не отвечает"; fi
grep -v Container "$W/said"
grep -q 'не ответил 200' "$W/said" || fail "start упал не там, где должен"
clean
ok "снято всё, правила соседа целы"
sudo mv "$W/index.html" /opt/goko/web/index.html

part "запуск"
move start
[ "$(site_code goko.example)" = 200 ] && [ "$(site_code lk.example)" = 200 ] || fail "адреса не отвечают"
if move start 2>/dev/null; then fail "второй start поверх работающего прошёл"; fi
[ "$(site_code goko.example)" = 200 ] || fail "второй start сломал работающее"
docker logs goko-livekit-1 2>&1 | grep -F 'using explicit node IP' | grep -qF '"advertiseInternalIP": true' || fail "LiveKit не взял заданный адрес"
if docker logs goko-livekit-1 2>&1 | grep -q 'Starting TURN'; then fail "TURN включён"; fi
[ -n "$(ss -Hltn 'sport = :7881')" ] && [ -z "$(ss -Hlun 'sport = :3478')" ] || fail "3478 слушают"
if curl -s --max-time 3 "http://$me:7880/" >/dev/null; then fail "7880 открыт с адреса машины"; fi
ok "LiveKit: адреса заданы, TURN нет, 7880 снаружи не виден"
docker exec goko-game-server-1 node -e "process.exit(process.env.APP_KEY === 'ci(odd' && process.env.MAX_SESSIONS === '2' && !process.env.HETZNER_API ? 0 : 1)" || fail "переменные дошли не такими"
ok "значение со скобкой дошло целым, чужие переменные не переехали"

part "комната: агент приходит по внутреннему адресу и соединяется с LiveKit звуковым портом"
docker exec goko-game-server-1 node --input-type=module -e '
import { RoomAgentDispatch, RoomServiceClient } from "/app/node_modules/livekit-server-sdk/dist/index.js";
const { LIVEKIT_API_KEY: k, LIVEKIT_API_SECRET: s } = process.env;
const rooms = new RoomServiceClient("http://10.77.7.1:7880", k, s);
await rooms.createRoom({ name: "goko-cicheck", emptyTimeout: 60, agents: [new RoomAgentDispatch({ agentName: "goko", metadata: JSON.stringify({ sessionId: "cicheck" }) })] });
for (let i = 0; i < 30; i++) {
  const list = await rooms.listParticipants("goko-cicheck");
  if (list.some((p) => p.state === 2)) { console.log("[OK] агент в комнате, соединение ACTIVE"); process.exit(0); }
  await new Promise((r) => setTimeout(r, 1000));
}
console.error("[X] агент не вошёл"); process.exit(1);'

# Без ключа Realtime открывает WebSocket (101) или отказывает (401); другой ответ значит, что говорит не OpenAI.
probe='
const https = require("node:https"), dns = require("node:dns/promises");
(async () => {
  const { address } = await dns.lookup("api.openai.com");
  if (!address.startsWith("10.77.7.")) throw new Error("имя ведёт мимо openai-egress");
  for (let i = 0; i < 20; i++) {
    const r = await fetch("https://api.openai.com/v1/models"); await r.arrayBuffer();
    if (r.status !== 401) throw new Error("HTTPS: " + r.status);
  }
  for (const [path, want] of [["/v1/realtime?model=gpt-realtime", [101, 401]], ["/v1/live/sessions", [101, 401]]]) {
    const status = await new Promise((done, fail) => {
      const q = https.request({ host: "api.openai.com", path, headers: { Connection: "Upgrade", Upgrade: "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==" } });
      q.on("response", (r) => { r.resume(); done(r.statusCode); }).on("upgrade", (r, s) => { s.destroy(); done(101); }).on("error", fail).end();
    });
    if (!want.includes(status)) throw new Error("WebSocket " + path + ": " + status);
    console.log("[OK] WebSocket", path, status);
  }
  console.log("[OK] HTTPS: 20 запросов, 401");
  process.exit(0);
})().catch((e) => { console.error("[!]", e.message, e.cause?.code ?? ""); process.exit(1); });'
ask() { timeout 60 docker run --rm --network goko_default "$@" "goko-game-server:$TAG" node -e "$probe"; }
part "OpenAI через openai-egress"
ask

part "узел: пускает один адрес, смена адреса снимает прежний"
relay() { sudo bash "$HERE/relay.sh" "$@"; }
# широкое правило, которое «уже было» на узле: сокет обязан отказать чужому и с ним
sudo ufw allow 9443/tcp >/dev/null
sudo ufw show added > "$W/ufw-relay"
through() {
  local rc=0
  docker run -d --name relay-test --network goko_default --ip "$1" -e "OPENAI_RELAY_HOST=$me" -e OPENAI_RELAY_PORT=9443 \
    -v "$HERE/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" "$haproxy" >/dev/null
  ask --add-host "api.openai.com:$1" || rc=1
  docker rm -f relay-test >/dev/null
  return $rc
}
relay on 9443 10.77.7.77
through 10.77.7.77 || fail "свой адрес через узел не прошёл"
if through 10.77.7.78; then fail "узел пустил чужой адрес"; fi
relay on 9443 10.77.7.78
through 10.77.7.78 || fail "новый адрес не прошёл"
if through 10.77.7.77; then fail "узел помнит прежний адрес"; fi
[ "$(sudo ufw show added | grep -c 'goko-openai-relay')" = 1 ] || fail "правило прежнего адреса осталось"
relay off
sudo ufw show added | diff "$W/ufw-relay" - || fail "узел оставил или снял чужие правила"
if through 10.77.7.78; then fail "запрос прошёл без узла"; fi
sudo ufw delete allow 9443/tcp >/dev/null
ok "узел проверен, без него вызов падает"

part "назад, когда Caddy исчерпал запуски systemd"
for _ in 1 2 3 4 5 6 7; do sudo systemctl restart caddy 2>/dev/null || break; done
if sudo systemctl restart caddy 2>/dev/null; then echo "[!] предел запусков systemd здесь не наступил"; else ok "systemd отказывает в запуске: start-limit-hit"; fi
sudo systemctl reset-failed caddy; sudo systemctl start caddy; sleep 1
for _ in 1 2 3 4; do sudo systemctl restart caddy; done
move back
clean
ok "дорога назад чистая"
