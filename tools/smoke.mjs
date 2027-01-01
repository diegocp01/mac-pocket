// End-to-end check with the test pattern (nothing on this Mac is shown or controlled): starts the helper,
// pairs a pretend phone, streams, turns the phone, switches codecs, reconnects and quits. With --trouble, macOS
// gets stuck on the Duo display and the video encoder breaks: the phone must keep a picture and an answer.
//   node tools/smoke.mjs <path to NanoHelper> [--trouble]        (Node 22 or later)
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TROUBLE = process.argv.includes('--trouble');
const PORT = 8897, HOST = `localhost:${PORT}`;
const dir = mkdtempSync(join(tmpdir(), 'macpocket-smoke-'));
const helper = spawn(process.argv[2], ['--headless', '--test-pattern', '--auto-approve', '--port', String(PORT),
  '--config-dir', dir, '--web', 'web', '--verbose',
  ...(TROUBLE ? ['--simulate', 'display-hang', '--simulate', 'encoder-failure'] : [])], { stdio: ['ignore', 'pipe', 'inherit'] });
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
    this.slowest = 0;
    this.ws = new WebSocket(`ws://${HOST}/ws`, { headers: { origin: `http://${HOST}` } });
    this.ws.binaryType = 'arraybuffer';
    this.ws.onmessage = ({ data }) => {
      if (typeof data === 'string') {
        const m = JSON.parse(data);
        if (m.t === 'pong') this.slowest = Math.max(this.slowest, Date.now() - m.ts);
        return void this.got.push(m);
      }
      const v = new DataView(data), type = v.getUint8(0);
      if (type !== 1 && type !== 3) return;
      this.frames[type]++;
      this.size = `${v.getUint16(8, true)}x${v.getUint16(10, true)}`;
      this.send({ t: 'ack', f: v.getUint32(4, true) });
    };
    this.ping = setInterval(() => this.send({ t: 'ping', ts: Date.now() }), 250);
  }
  send(m) { if (this.ws.readyState === 1) this.ws.send(JSON.stringify(m)); }
  /** The next message of this type (they're taken in order). */
  async next(t) {
    return until(t, () => { const i = this.got.findIndex((m) => m.t === t); return i >= 0 && this.got.splice(i, 1)[0]; });
  }
  async notice(code) {
    return until(`notice ${code}`, () => { const i = this.got.findIndex((m) => m.t === 'notice' && m.code === code); return i >= 0 && this.got.splice(i, 1)[0]; });
  }
  hello(box, codec, duo = { on: true, chosen: true }) {
    this.send({ t: 'hello', v: 1, box, q: 'balanced', nano: { ...duo, size: 'default' }, codec, fps: 60 });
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

  let phone = a;
  if (TROUBLE) {
    const began = Date.now();
    a.hello([1800, 1280], 'h264');
    // The Duo display takes 9 s: the Mac's own screen after 6, with the helper answering all along.
    if ((await a.next('config')).nano) throw new Error('the Duo display, though it was stuck');
    if (Date.now() - began > 8000) throw new Error('the Mac\'s own screen came too late');
    await a.notice('nano-unavailable');
    await a.streams(1, 'JPEG while the encoder is broken');
    if (!(await fetch(`http://${HOST}/healthz`)).ok) throw new Error('no answer over HTTP');
    await a.next('config'); // macOS let go: the setup is wound up
    if (a.slowest > 1000) throw new Error(`the helper didn't answer for ${a.slowest} ms`);
    console.log(`ok   answered within ${a.slowest} ms throughout`);
    await until('video is tried again', () => log.includes('Trying video again'));
    await until('video or JPEG goes on', (n = a.frames[1] + a.frames[3]) => sleep(500).then(() => a.frames[1] + a.frames[3] > n));
    // Not tried again by itself (folding, reconnecting), only when a size is picked; then it stays.
    a.got.length = 0;
    a.send({ t: 'nano', on: true, chosen: true, size: 'default', box: [1280, 1800] });
    if ((await a.next('config')).nano) throw new Error('tried the Duo display again by itself');
    await a.notice('nano-paused');
    a.send({ t: 'nano', on: true, chosen: true, size: 'more', box: [1280, 1800] });
    if (!(await a.next('config')).nano) throw new Error('picking a size didn\'t bring the Duo display back');
    a.send({ t: 'nano', on: true, chosen: true, size: 'more', box: [1800, 1280] });
    if (!(await a.next('config')).nano) throw new Error('turning the phone lost the Duo display');
    await until('sideways', () => { const [w, h] = a.size.split('x').map(Number); return w > h; });
  } else {
    a.hello([1800, 1280], 'jpeg');
    if (!(await a.next('config')).nano) throw new Error('no Duo display');
    await a.streams(1, 'JPEG frames');
    a.send({ t: 'nano', on: true, chosen: true, size: 'default', box: [1280, 1800] });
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
    // The Mac's own screen, in its own shape: what the phone asks for by default, and what a page from before
    // that (it asks for the Duo display by itself) gets too, also when the phone turns.
    const ownScreen = async (what) => {
      const c = await b.next('config');
      if (c.nano) throw new Error(`${what}: a Duo display nobody asked for`);
      if (c.display.pt[0] !== 1512 || c.display.pt[1] !== 982) throw new Error(`${what}: the Mac's screen changed size: ${c.display.pt}`);
      await b.streams(1, what);
    };
    b.hello([1800, 1280], 'jpeg', { on: false, chosen: true });
    await ownScreen('the Mac\'s own screen');
    b.hello([1800, 1280], 'jpeg', { on: true });
    await ownScreen('the same with an old page');
    b.send({ t: 'nano', on: true, size: 'default', box: [1280, 1800] });
    await ownScreen('the same with an old page, turned');
    phone = b;
  }

  const t = Date.now();
  helper.kill('SIGTERM');
  const end = await Promise.race([exited, sleep(6000)]);
  if (end?.code !== 0) throw new Error(`didn't quit cleanly while streaming: ${JSON.stringify(end)}`);
  console.log(`ok   quit in ${Date.now() - t} ms`);
  phone.close();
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
