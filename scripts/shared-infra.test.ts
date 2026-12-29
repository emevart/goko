// Общая машина (infra/shared): пределы и порты сходятся между файлами, а remote.sh не печатает значений, бережёт партии
// и возвращает Caddy, если после нас замолчал сосед. Переезд настоящими Docker, Caddy, ufw и образами репетирует workflow Shared machine.
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { MAX_JOBS } from '../apps/voice-agent/src/load.ts';

const root = path.resolve(import.meta.dirname, '..');
const shared = path.join(root, 'infra/shared');
const read = (file: string) => readFileSync(path.join(root, file), 'utf8').replaceAll('\r\n', '\n');
const compose = read('infra/shared/docker-compose.yml');
const livekit = read('infra/shared/livekit.yaml');
const remote = read('infra/shared/remote.sh');
const runbook = read('docs/runbooks/obshchaya-mashina.md');

const services = Object.fromEntries(
  compose.split('\nservices:\n')[1]!.split('\nnetworks:\n')[0]!.split(/^(?= {2}[a-z-]+:$)/m).slice(1).map((block) => [/^ {2}([a-z-]+):/.exec(block)![1]!, block]),
);
const number = (text: string, key: string) => Number(new RegExp(`^\\s*${key}: (\\d+)`, 'm').exec(text)![1]);

describe('compose общей машины', () => {
  it('пять сервисов, своего Caddy и сборки нет', () => {
    expect(Object.keys(services)).toEqual(['openai-egress', 'livekit', 'game-server', 'go-engine', 'voice-agent']);
    expect(compose).not.toMatch(/^\s*build:/m);
  });

  it('у каждого сервиса предел памяти без swap, процессора и числа процессов', () => {
    for (const [name, block] of Object.entries(services)) {
      expect(number(block, 'mem_limit'), name).toBe(number(block, 'memswap_limit'));
      expect(block, name).toMatch(/^ {4}cpus: /m);
      expect(block, name).toMatch(/^ {4}pids_limit: \d+/m);
    }
    const total = Object.values(services).reduce((sum, block) => sum + number(block, 'mem_limit'), 0);
    expect(total).toBeLessThanOrEqual(2400);
  });

  it('наружу из контейнеров не смотрит ни один порт', () => {
    const published = [...compose.matchAll(/^\s+- "([\d.:]+:\d+)"$/gm)].map((m) => m[1]);
    expect(published).toEqual(['127.0.0.1:8787:8787']);
  });

  it('образы те, что собирает images.sh, и из реестров машина ничего не тянет', () => {
    const images = [...compose.matchAll(/image: goko-([a-z-]+):/g)].map((m) => m[1]).sort();
    const built = /for app in (.*); do/.exec(read('infra/shared/images.sh'))![1]!.split(' ').sort();
    expect(built).toEqual(images);
    expect(compose).toContain('  pull_policy: never\n');
    expect(read('.github/workflows/images.yml')).not.toContain('packages: write');
  });

  it('voice-agent ходит к сигналингу внутри машины: до адресов в Caddy и мимо него', () => {
    const url = /LIVEKIT_URL: ws:\/\/([\d.]+):7880$/m.exec(services['voice-agent']!)![1]!;
    expect(compose).toContain(`gateway: ${url}`);
    expect(livekit).toContain(`- "${url}"`);
    expect(remote).toContain(`INSIDE="allow in on goko0 to ${url} port 7880 proto tcp"`);
  });
});

describe('порты', () => {
  const start = number(livekit, 'port_range_start'), end = number(livekit, 'port_range_end');

  it('диапазона хватает: комнаты x участники x два соединения, вдвое при переподключении', () => {
    expect(end - start + 1).toBeGreaterThanOrEqual(MAX_JOBS * number(livekit, 'max_participants') * 2 * 2);
  });

  it('экран открывает ровно то, что слушает LiveKit; встроенного TURN нет', () => {
    const open = /^PORTS="(.*)"$/m.exec(remote)![1]!;
    expect(open).toBe(`${number(livekit, 'tcp_port')}/tcp ${start}:${end}/udp`);
    expect(livekit).toMatch(/^turn:\n {2}enabled: false$/m);
    for (const port of open.split(' ')) expect(runbook).toContain(port.replace(':', '–'));
  });
});

it('в публичном репозитории нет адресов машин', () => {
  const allowed = ['127.0.0.1', '0.0.0.0', '1.1.1.1', '10.77.7.0', '10.77.7.1'];
  for (const file of ['docker-compose.yml', 'haproxy.cfg', 'livekit.yaml', 'goko.caddy', 'move.sh', 'remote.sh', 'relay.sh']) {
    const found = (read(`infra/shared/${file}`).match(/\b\d{1,3}(?:\.\d{1,3}){3}\b/g) ?? []).filter((ip) => !allowed.includes(ip));
    expect(found, file).toEqual([]);
  }
  expect((runbook.match(/\b\d{1,3}(?:\.\d{1,3}){3}\b/g) ?? []).filter((ip) => !allowed.includes(ip))).toEqual([]);
});

// На Windows имя bash может вести в WSL: там прогон только с явным путём в GOKO_TEST_BASH.
const bash = process.env.GOKO_TEST_BASH ?? (process.platform === 'win32' ? '' : 'bash');

// Git Bash на Windows запускает каждую команду долго: запас времени для него.
describe.skipIf(bash === '')('remote.sh на подставных командах', { timeout: 120_000 }, () => {
  let dir: string;
  const posix = (p: string) => (process.platform === 'win32' ? p.replaceAll('\\', '/').replace(/^([A-Za-z]):/, (_, d: string) => `/${d.toLowerCase()}`) : p);
  const at = (...p: string[]) => path.join(dir, ...p);
  const fake = (name: string, body: string) => {
    writeFileSync(at('bin', name), `#!/usr/bin/env bash\n${body}\n`);
    chmodSync(at('bin', name), 0o755);
  };
  const run = (args: string[], input: string | Buffer = '') => {
    const script = `export PATH="${posix(at('bin'))}:$PATH"; exec bash "${posix(path.join(shared, 'remote.sh'))}" "$@"`;
    const r = spawnSync(bash, ['-c', script, 'remote', ...args], {
      input,
      encoding: 'utf8',
      env: {
        ...process.env,
        GOKO_ROOT: posix(at('goko')), GOKO_CADDY: posix(at('caddy')), GOKO_LOCK: posix(at('lock')), FAKE: posix(dir),
        GOKO_CERT_WAIT: '1', GOKO_NEAR_WAIT: '1', GOKO_BACK_WAIT: '1', GOKO_PAUSE: '0.1',
      },
    });
    return { code: r.status, out: r.stdout + r.stderr };
  };
  const fresh = ['WEB_HOST=goko.example', 'LK_HOST=lk.example', 'LIVEKIT_URL=wss://lk.example', `GOKO_TAG=${'a'.repeat(40)}`,
    'NODE_PUBLIC_IP=192.0.2.1', 'NODE_PRIVATE_IP=192.0.2.2', 'OPENAI_RELAY_HOST=relay.example', 'OPENAI_RELAY_PORT=9443'];
  const secrets = ['LIVEKIT_API_KEY=secret-1', 'LIVEKIT_API_SECRET=secret-2', 'OPENAI_API_KEY=secret-3', 'APP_KEY=secret-4', 'ENGINE_KEY="secret-5"   # хвост'];
  const plain = secrets.map((line, i) => `${line.split('=')[0]}='secret-${i + 1}'`);
  const quoted = fresh.map((line) => line.replace(/=(.*)$/, "='$1'"));
  const before = [...secrets, 'HETZNER_API=secret-6', 'MAX_SESSIONS=8', 'WEB_HOST=old.example', 'VOICE_MODE=live'].join('\r\n');

  beforeEach(() => {
    dir = mkdtempSync(path.join(process.env.GOKO_TEST_TMP ?? tmpdir(), 'goko-shared-'));
    for (const d of ['bin', 'goko', 'caddy/sites']) mkdirSync(at(d), { recursive: true });
    writeFileSync(at('caddy/Caddyfile'), 'neighbour.example {\n}\nimport /etc/caddy/sites/*.caddy\n');
    writeFileSync(at('codes'), 'neighbour.example 200\ngoko.example 200\nlk.example 200\n');
    fake('caddy', 'if [ "$1" = adapt ]; then echo \'{"a":[{"match":[{"host":["neighbour.example"]}]}]}\'; else [ ! -e "$FAKE/invalid" ]; fi');
    fake('systemctl', 'if [ "$1" != restart ]; then exit 0; fi; if [ -e "$FAKE/broken" ]; then exit 1; fi; echo "$*" >> "$FAKE/calls"; if [ -f "$FAKE/after" ] && [ -f "$FAKE/caddy/sites/goko.caddy" ]; then cp "$FAKE/codes" "$FAKE/kept"; cp "$FAKE/after" "$FAKE/codes"; elif [ -f "$FAKE/kept" ]; then cp "$FAKE/kept" "$FAKE/codes"; fi');
    // последний аргумент — https://имя/
    fake('curl', 'h=${@: -1}; h=${h#https://}; h=${h%/}; c=$(grep "^$h " "$FAKE/codes" | cut -d" " -f2); printf %s "${c:-000}"');
    fake('flock', 'exit 0');
    // правила — строками, как их печатает «ufw show added»; повтор правила ufw не добавляет
    fake('ufw', `f=$FAKE/ufw; touch "$f"; r="$*"; r=\${r% comment *}
case "$r" in
  'show added') echo 'Added user rules:'; cat "$f" ;;
  delete*) r="ufw \${r#delete }"; grep -vE "^$r( comment|$)" "$f" > "$f.new"; mv "$f.new" "$f" ;;
  *) grep -qE "^ufw $r( comment|$)" "$f" || echo "ufw $r comment 'goko'" >> "$f" ;;
esac`);
    fake('docker', 'echo "$*" >> "$FAKE/docker"; case "$*" in *" up "*) [ ! -e "$FAKE/no-up" ];; esac');
    fake('chown', 'exit 0');
    if (process.platform === 'win32') fake('python3', 'python "$@" | tr -d "\\r"');
  });
  afterEach(() => rmSync(dir, { recursive: true, force: true }));

  it('.env: берёт нужное, чужое оставляет, значений не печатает', () => {
    const r = run(['env', ...fresh], before);
    expect(r.code, r.out).toBe(0);
    const env = readFileSync(at('goko/.env'), 'utf8').split('\n').filter(Boolean);
    expect(env).toEqual([...plain, "VOICE_MODE='live'", "MAX_SESSIONS='2'", ...quoted]);
    expect(r.out).toContain('OPENAI_API_KEY');
    expect(r.out).not.toContain('secret-');
  });

  it('.env без нужного значения: называет имя, прежний файл цел', () => {
    writeFileSync(at('goko/.env'), 'APP_KEY=was\n');
    const r = run(['env', ...fresh], before.replace('OPENAI_API_KEY=secret-3', 'OPENAI_API_KEY=   # пусто'));
    expect(r.code).toBe(1);
    expect(r.out).toContain('OPENAI_API_KEY');
    expect(r.out).not.toContain('secret-');
    expect(readFileSync(at('goko/.env'), 'utf8')).toBe('APP_KEY=was\n');
    expect(existsSync(at('goko/.env.new'))).toBe(false);
  });

  it('.env не исполняется: скобку берёт как есть, подстановку оболочки называет по имени', () => {
    const odd = run(['env', ...fresh], before.replace('APP_KEY=secret-4', 'APP_KEY=secret(4'));
    expect(odd.code, odd.out).toBe(0);
    expect(readFileSync(at('goko/.env'), 'utf8')).toContain("APP_KEY='secret(4'\n");
    for (const bad of ['secret-$(touch "$FAKE/ran")', 'secret-`id`', '"secret-4', 'secret 4', "\"secret'4\""]) {
      const r = run(['env', ...fresh], before.replace('APP_KEY=secret-4', `APP_KEY=${bad}`));
      expect(r.code, bad).toBe(1);
      expect(r.out).toContain('APP_KEY');
      expect(r.out).not.toContain('secret');
    }
    expect(existsSync(at('ran'))).toBe(false);
    expect(readFileSync(at('goko/.env'), 'utf8')).toContain("APP_KEY='secret(4'\n");
  });

  it('livekit.yaml: оба адреса подставлены', () => {
    run(['env', ...fresh], before);
    expect(run(['render']).code).toBe(0);
    const text = readFileSync(at('goko/livekit.yaml'), 'utf8');
    expect(text).toContain('node_ip: 192.0.2.1\n');
    expect(text.match(/- 192\.0\.2\.2\/32/g)).toHaveLength(1);
  });

  it('ports: снимает только свои правила, соседское с тем же портом остаётся', () => {
    const theirs = "ufw allow 7881/tcp comment 'сосед'\nufw allow 443/tcp\n";
    writeFileSync(at('ufw'), theirs);
    const open = run(['ports', 'open']);
    expect(open.code, open.out).toBe(0);
    expect(open.out).toContain('было до нас');
    expect(readFileSync(at('ufw'), 'utf8')).toBe(`${theirs}ufw allow 30000:30199/udp comment 'goko'\nufw allow in on goko0 to 10.77.7.1 port 7880 proto tcp comment 'goko'\n`);
    // повтор своих не присваивает и чужих не добавляет
    expect(run(['ports', 'open']).code).toBe(0);
    expect(run(['ports', 'close']).code).toBe(0);
    expect(readFileSync(at('ufw'), 'utf8')).toBe(theirs);
  });

  it('start: сервисы не поднялись — порты закрыты, контейнеры остановлены, адресов нет', () => {
    writeFileSync(at('goko/.env'), quoted.join('\n'));
    writeFileSync(at('no-up'), '');
    mkdirSync(at('from/games'), { recursive: true });
    const archive = execFileSync('tar', ['-czf', '-', '-C', at('from'), '.']);
    const r = run(['start'], archive);
    expect(r.code).toBe(1);
    expect(r.out).toContain('всё снято');
    expect(readFileSync(at('ufw'), 'utf8')).toBe('');
    expect(readFileSync(at('docker'), 'utf8').trim().split('\n').at(-1)).toMatch(/ down$/);
    expect(existsSync(at('caddy/sites/goko.caddy'))).toBe(false);
    expect(existsSync(at('goko/.live'))).toBe(false);
    rmSync(at('no-up'));
    const again = run(['start'], archive);
    expect(again.code, again.out).toBe(0);
    expect(existsSync(at('goko/.live'))).toBe(true);
    // поверх работающего не запускается и ничего не снимает
    expect(run(['start'], archive).code).toBe(1);
    expect(existsSync(at('caddy/sites/goko.caddy'))).toBe(true);
  });

  describe('адреса в Caddy', () => {
    beforeEach(() => writeFileSync(at('goko/.env'), quoted.join('\n')));
    const site = () => at('caddy/sites/goko.caddy');

    it('on ставит файл, off убирает', () => {
      const on = run(['site', 'on']);
      expect(on.code, on.out).toBe(0);
      expect(readFileSync(site(), 'utf8')).toMatch(/^goko\.example \{$/m);
      expect(readFileSync(site(), 'utf8')).toMatch(/^lk\.example \{$/m);
      expect(run(['site', 'off']).code).toBe(0);
      expect(existsSync(site())).toBe(false);
    });

    it('замолчал сосед — прежние настройки возвращаются', () => {
      writeFileSync(at('after'), 'neighbour.example 502\ngoko.example 200\nlk.example 200\n');
      const r = run(['site', 'on']);
      expect(r.code).toBe(1);
      expect(r.out).toContain('neighbour.example');
      expect(r.out).toContain('вернул, соседи отвечают');
      expect(existsSync(site())).toBe(false);
      expect(readFileSync(at('calls'), 'utf8').trim().split('\n')).toHaveLength(2);
    });

    it('свой адрес не ответил — тоже возврат', () => {
      writeFileSync(at('codes'), 'neighbour.example 200\nlk.example 200\n');
      const r = run(['site', 'on']);
      expect(r.code).toBe(1);
      expect(existsSync(site())).toBe(false);
    });

    it('Caddy не запускается и с прежними настройками — об этом сказано прямо', () => {
      writeFileSync(at('broken'), '');
      const r = run(['site', 'on']);
      expect(r.code).toBe(1);
      expect(r.out).toContain('CADDY НЕ ЗАПУСТИЛСЯ');
      expect(r.out).not.toContain('вернул, соседи');
      expect(existsSync(site())).toBe(false);
    });

    it('негодные настройки и чужой файл Caddy не трогают', () => {
      writeFileSync(at('invalid'), '');
      expect(run(['site', 'on']).code).toBe(1);
      rmSync(at('invalid'));
      writeFileSync(site(), 'someone.example {\n}\n');
      expect(run(['site', 'on']).code).toBe(1);
      expect(readFileSync(site(), 'utf8')).toBe('someone.example {\n}\n');
      expect(existsSync(at('calls'))).toBe(false);
    });
  });

  it('партии: первый раз кладёт, а после открытия адреса свои не затирает', () => {
    mkdirSync(at('from/games'), { recursive: true });
    writeFileSync(at('from/games/old.json'), '{}');
    const archive = execFileSync('tar', ['-czf', '-', '-C', at('from'), '.']);
    expect(run(['data'], archive).code).toBe(0);
    expect(existsSync(at('goko/data/games/old.json'))).toBe(true);
    writeFileSync(at('goko/data/games/new.json'), '{}');
    writeFileSync(at('goko/.live'), '');
    expect(run(['data'], archive).out).toContain('не копирую');
    expect(existsSync(at('goko/data/games/new.json'))).toBe(true);
  });
});
