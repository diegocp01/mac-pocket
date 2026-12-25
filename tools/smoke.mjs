// End-to-end check with the test pattern (nothing on this Mac is shown or controlled): starts the helper,
// pairs a pretend phone, streams, turns the phone, switches codecs, reconnects and quits.
//   node tools/smoke.mjs <path to NanoHelper>        (Node 22 or later)
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const PORT = 8897, HOST = `localhost:${PORT}`;
const dir = mkdtempSync(join(tmpdir(), 'macpocket-smoke-'));
const helper = spawn(process.argv[2], ['--headless', '--test-pattern', '--auto-approve', '--port', String(PORT),
  '--config-dir', dir, '--web', 'web', '--verbose'], { stdio: ['ignore', 'pipe', 'inherit'] });
let log = '';
helper.stdout.on('data', (d) => { log += d; });
const exited = new Promise((ok) => helper.on('exit', (code, signal) => ok({ code, signal })));
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));

async function until(what, test, ms = 20000) {
  for (const end = Date.now() + ms; Date.now() < end; await sleep(50)) {
    const v = await test();
    if (v) { console.log(`ok   ${what}`); return v; }
  }
  throw new Error(`timed out: ${what}`);
}

class Phone {
  constructor() {
    this.got = [];
    this.frames = { 1: 0, 3: 0 };
    this.ws = new WebSocket(`ws://${HOST}/ws`, { headers: { origin: `http://${HOST}` } });
    this.ws.binaryType = 'arraybuffer';
    this.ws.onmessage = ({ data }) => {
      if (typeof data === 'string') return void this.got.push(JSON.parse(data));
      const v = new DataView(data), type = v.getUint8(0);
      if (type !== 1 && type !== 3) return;
      this.frames[type]++;
      this.size = `${v.getUint16(8, true)}x${v.getUint16(10, true)}`;
      this.send({ t: 'ack', f: v.getUint32(4, true) });
    };
    this.ping = setInterval(() => this.send({ t: 'ping', ts: 1 }), 1000);
  }
  send(m) { if (this.ws.readyState === 1) this.ws.send(JSON.stringify(m)); }
  /** The next message of this type (they're taken in order). */
  async next(t) {
    return until(t, () => { const i = this.got.findIndex((m) => m.t === t); return i >= 0 && this.got.splice(i, 1)[0]; });
  }
  hello(box, codec) {
    this.send({ t: 'hello', v: 1, box, q: 'balanced', nano: { on: true, size: 'default' }, codec, fps: 60 });
  }
  async streams(type, what) { const n = this.frames[type]; await until(what, () => this.frames[type] >= n + 20); }
  close() { clearInterval(this.ping); this.ws.close(); }
}

let failed;
try {
  await until('helper answers', () => fetch(`http://${HOST}/healthz`).then((r) => r.ok, () => false));
  const code = JSON.parse(readFileSync(join(dir, 'config.json'), 'utf8')).pairCode;
  const a = new Phone();
  await a.next('welcome');
  a.send({ t: 'pair', code, name: 'Smoke test' });
  await a.next('pair-approved');
  a.send({ t: 'pin-set', pin: '482913' });
  await a.next('pin-ok');
  a.send({ t: 'pair-finish' });
  const { dev, tok } = await a.next('paired');
  const { ticket } = await a.next('authed');

  a.hello([1800, 1280], 'jpeg');
  if (!(await a.next('config')).nano) throw new Error('no Duo display');
  await a.streams(1, 'JPEG frames');
  a.send({ t: 'nano', on: true, size: 'default', box: [1280, 1800] });
  await a.next('config');
  await until('turned upright', () => { const [w, h] = a.size.split('x').map(Number); return h > w; });
  a.send({ t: 'codec', c: 'h264' });
  // No encoder on this machine is fine: the helper then goes back to JPEG by itself.
  await until('video, or JPEG after the encoder failed', () => a.frames[3] >= 20 || log.includes('sending JPEG tiles instead'));
  if (a.frames[3] < 20) await a.streams(1, 'JPEG frames after the encoder failed');

  // A second connection with the ticket takes over; the first one is told.
  const b = new Phone();
  await b.next('welcome');
  b.send({ t: 'auth', dev, tok, ticket });
  await b.next('authed');
  b.hello([1800, 1280], 'jpeg');
  await a.next('kicked');
  a.close();
  await b.next('config');
  await b.streams(1, 'frames after reconnecting');

  const t = Date.now();
  helper.kill('SIGTERM');
  const end = await Promise.race([exited, sleep(6000)]);
  if (end?.code !== 0) throw new Error(`didn't quit cleanly while streaming: ${JSON.stringify(end)}`);
  console.log(`ok   quit in ${Date.now() - t} ms`);
  b.close();
} catch (e) {
  failed = e;
}
helper.kill('SIGKILL');
rmSync(dir, { recursive: true, force: true });
if (failed) {
  console.error(`FAIL ${failed.message}\n--- helper log ---\n${log.slice(-6000)}`);
  process.exit(1);
}
process.exit(0);
