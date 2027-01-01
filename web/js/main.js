// MacPocket — wires the edge-to-edge Mac desktop, Space Black keyboard, trackpad, Liquid Glass
// control, and automatic iPhone microphone forwarding to the Mac.
import { settings, setSetting, onSetting, freshInstall, DEFAULTS, upgrade, resetSettings } from './settings.js';
import { Link } from './net.js';
import { loadDevice, saveDevice, forgetDevice, deviceName, passkeysAvailable, createPasskey, getAssertion } from './auth.js';
import { Screen, LidTouch } from './screen.js';
import { Keyboard, MOD } from './keyboard.js';
import { Trackpad } from './trackpad.js';
import { Sheet, setAutoSplit } from './sheet.js';
import { PocketDock } from './pocketdock.js';
import { sound } from './sound.js';
import { haptic, tapHaptic, addHapticSwitch } from './haptics.js';
import { native } from './native.js';
import { ICONS, COPY, PASTE, UNDO, REDO, DICTATE, RETURN, appKeysFor } from './appkeys.js';
import { Dictation } from './dictation.js';
import { PairView } from './pairview.js';
import { showInstall, hideInstall, browserName } from './install.js';
import { Mic } from './mic.js';
import { Speaker, opusSupported } from './speaker.js';
import { MacCursor } from './cursor.js';

const $ = (s) => document.querySelector(s);
const app = $('#app');
const deck = $('#deck');
const overlay = $('#overlay');
const banner = $('#banner');
const statsEl = $('#stats');
const params = new URLSearchParams(location.search);

// ───── Pairing and unlocking (see auth.js and the Mac's Auth.swift) ─────
let device = loadDevice();   // this iPhone's key for the Mac, once paired
let pairCode = (params.get('pair') || '').replace(/[^0-9a-z]/gi, '').toUpperCase();
// From the last unlock: reconnecting soon after skips the passkey. Kept for this tab, so a reload (the page
// updating itself, see sw.js) doesn't ask for it again.
let ticket = '';
try { ticket = sessionStorage.getItem('duo.ticket') || ''; } catch {}
function setTicket(t) {
  ticket = t || '';
  try { if (ticket) sessionStorage.setItem('duo.ticket', ticket); else sessionStorage.removeItem('duo.ticket'); } catch {}
}
let authed = false;          // unlocked: may say hello and control the Mac
let tailnet = null;          // the iPhone app's own Tailscale: { state, enabled }
const LOCAL_OK_KEY = 'nano.localOK.v1';
let localTrusted = false;    // has connected on the local route: local mode is set up
try { localTrusted = localStorage.getItem(LOCAL_OK_KEY) === '1'; } catch {}
let tsPath = null;           // through Tailscale: { direct, ipv6, relay }, from the Mac
let need = null;            // the Mac's challenge, while locked
let pairing = null;          // pairing in progress: { passkey }
let passkeyOpts = null;      // while pairing: what passkey needs to make the passkey
let macLabel = '';
let wantPair = false;        // tapped Pair while the link was down
let browserOK = false;       // pair in the browser itself instead of the Home Screen app
let canPasskey = false;
const passkeyReady = passkeysAvailable().then((v) => { canPasskey = v; });

// ───── State ─────
let cfg = null;
// "Tap to power on" is there because Safari plays no sound before a tap; the iPhone app can, so it
// powers on by itself.
let powered = !settings.chime || !!native;
let autoFaceDone = false;    // the iPhone app asked for Face ID by itself for this unlock already
let chimed = false;
let everConnected = false;
let failures = 0;
let fatal = null; // a problem that needs the user (bad link, permission…)
let serverStats = null;
let link = null; // created below; declared early so the error logger can use it

// ───── Remote log: phone errors show up in the Mac helper's log ─────
const logQueue = [];
function remoteLog(level, parts) {
  const msg = parts.map((p) => (p instanceof Error ? p.message : typeof p === 'string' ? p : JSON.stringify(p))).join(' ').slice(0, 600);
  if (link?.open) link.send({ t: 'log', level, msg });
  else if (logQueue.length < 30) logQueue.push({ t: 'log', level, msg });
}
for (const level of ['error', 'warn']) {
  const orig = console[level].bind(console);
  console[level] = (...a) => { orig(...a); remoteLog(level, a); };
}
window.addEventListener('error', (e) => remoteLog('error', [`${e.message} @${(e.filename || '').split('/').pop()}:${e.lineno}`]));
window.addEventListener('unhandledrejection', (e) => remoteLog('error', [`unhandled: ${e.reason?.stack || e.reason}`]));

// ───── Screen ─────
const screen = new Screen({ area: $('#screen-area'), wrap: $('#screen-wrap'), canvas: $('#screen'), notch: $('#notch') });
// The Mac's pointer, drawn here so it moves with no lag (the video doesn't include it).
const macCursor = new MacCursor(screen, $('#mac-cursor'));
screen.pointerDrawn = true;
screen.onLayout = () => macCursor.render();
// Zoomed in (pinch on the screen): a chip says how much, and a tap on it shows the whole screen again.
const zoomChip = $('#zoom-chip');
screen.onZoom = (s) => {
  zoomChip.hidden = s <= 1.01;
  if (!zoomChip.hidden) zoomChip.textContent = `${s.toFixed(1)}× · Reset`;
};
zoomChip.addEventListener('click', () => screen.resetZoom());
// All screen: the ⌨︎ and ⚙︎ buttons sit over the Mac's bottom-right corner (a chat's send or
// microphone button, the Dock). They step aside while the Mac's pointer is near them.
const toolsEl = $('#tools');
const pocketDockEl = $('#pocket-dock');
const micLivePillEl = $('#mic-live-pill');
// If the native iOS 26/27 app provides real GPU SwiftUI Liquid Glass, yield the web pill to it.
if (native?.liquidGlass) document.documentElement.classList.add('native-glass');
// The stats, on the full screen, do the same.
let pocketShy = false;
macCursor.onRender = () => {
  const onScreen = app.classList.contains('screen-only') && macCursor.pos;
  const livePointer = !!macCursor.pos && overlay.className === 'hidden';
  const r = screen.rect, z = screen.zoom, a = screen.area.getBoundingClientRect();
  const x = livePointer ? a.left + z.x + z.s * (r.x + macCursor.pos[0] * r.w) : 0;
  const y = livePointer ? a.top + z.y + z.s * (r.y + macCursor.pos[1] * r.h) : 0;
  const near = (el, dist = 110) => {
    const t = el.getBoundingClientRect();
    return t.width > 0 && Math.hypot(Math.max(t.left - x, 0, x - t.right), Math.max(t.top - y, 0, y - t.bottom)) < dist;
  };
  toolsEl.classList.toggle('shy', !!onScreen && !toolsEl.hidden && near(toolsEl));
  statsEl.classList.toggle('shy', !!onScreen && !statsEl.hidden && statsEl.parentElement === app && near(statsEl));
  const dockOnScreen = !app.classList.contains('pad-only');
  const nextShy = livePointer && dockOnScreen && !pocketDockEl.hidden && near(pocketDockEl, 88);
  if (nextShy !== pocketShy) {
    pocketShy = nextShy;
    pocketDock?.setShy(nextShy);
    syncNativePocket();
  }
};

// ───── Input batching ─────
// Pointer and scroll deltas are summed and sent at most ~120×/s; the first after a pause goes out
// right away (no waiting for the batch). Everything else goes out immediately (in order).
const acc = { mx: 0, my: 0, sx: 0, sy: 0, glide: false };
let flushTimer = 0, lastFlush = 0, moveSeq = 0;
const r2 = (v) => Math.round(v * 100) / 100;

function flushSoon() {
  if (flushTimer) return;
  const wait = 8 - (performance.now() - lastFlush);
  if (wait <= 0) flush(false);
  else flushTimer = setTimeout(() => flush(false), wait);
}

function flush(force) {
  clearTimeout(flushTimer);
  flushTimer = 0;
  if (!force && link.buffered > 64 * 1024) { flushTimer = setTimeout(() => flush(false), 8); return; } // let a backed-up socket drain
  lastFlush = performance.now();
  // q: which moves the Mac has applied, so the pointer drawn here can be reconciled (js/cursor.js).
  if (acc.mx || acc.my) { link.send({ t: 'm', x: r2(acc.mx), y: r2(acc.my), q: ++moveSeq }); acc.mx = acc.my = 0; }
  if (acc.sx || acc.sy) { link.send({ t: 's', x: r2(acc.sx), y: r2(acc.sy), ...(acc.glide && { m: 1 }) }); acc.sx = acc.sy = 0; }
}

function sendNow(m) {
  flush(true);
  link.send(m);
}

// Clicks use the keyboard's modifiers (⌘-click, ⇧-click…) and count as "using" a held modifier,
// so letting go of it afterwards doesn't latch it.
const pointer = {
  touched() { keyboard.markUsed(); },
  move(dx, dy) { acc.mx += dx; acc.my += dy; macCursor.moved(dx, dy, moveSeq + 1); flushSoon(); },
  abs(nx, ny) {
    flush(true);
    const x = Math.round(nx * 10000) / 10000, y = Math.round(ny * 10000) / 10000;
    link.send({ t: 'a', x, y, q: ++moveSeq });
    macCursor.jumped(x, y, moveSeq);
  },
  click(b, n) {
    keyboard.markUsed();
    tapHaptic();
    sendNow({ t: 'c', b, n, mod: keyboard.mask() });
    keyboard.consumeLatched();
  },
  button(b, down, n) {
    keyboard.markUsed();
    sendNow({ t: 'b', b, d: down ? 1 : 0, n, mod: keyboard.mask() });
    if (!down) keyboard.consumeLatched();
  },
  /** A finger held still on a trackpad: sliding now drags. Glass doesn't click, so a sound says so. */
  held() { sound.click('mod', 'pad'); haptic(); },
};

// ───── Keyboard ─────
let feedbackLogs = 0;
const keyboard = new Keyboard($('#keyboard'), $('#keypop'), {
  onKey(code, down, mod, repeat) {
    if (typeIntoAuthField(code, down)) return;
    const m = { t: 'k', c: code, d: down ? 1 : 0, mod };
    if (repeat) m.r = 1;
    sendNow(m);
  },
  onAux(nx) {
    sendNow({ t: 'aux', k: nx, d: 1 });
    link.send({ t: 'aux', k: nx, d: 0 });
  },
  onMods: (kb) => showHeldCommand(kb),
  onAction(a) {
    if (a === 'iosKeyboard') openIOSKeyboard();
    else if (a === 'dictate') dictation.toggle();
    else sendNow({ t: 'act', a });
  },
  onPower() { sheet.isOpen ? sheet.close() : openSheet(); },
  onControl(id) {
    if (id === 'mic') toggleMicFromDock();
    else if (id === 'settings') sheet.isOpen ? sheet.close() : openSheet();
    else if (id === 'trackpad' || view().layout !== 'keyboard') setLayoutFromDock(id); // (Keyboard layout: already on the keys)
  },
  /** Like the lock key on a Mac's keyboard: macOS's own Lock Screen shortcut (⌃⌘Q, wherever this layout has
   *  the Q), without any other modifier that's on. The lock screen shows here, to type the password. */
  onLock() {
    if (overlay.className !== 'hidden') return; // not while signing in or pairing
    const c = keyboard.codeFor('q')?.code ?? 0x0C, mod = MOD.control | MOD.command;
    sendNow({ t: 'k', c, d: 1, mod });
    sendNow({ t: 'k', c, d: 0, mod });
    keyboard.consumeLatched(); // the password's first letter is plain
  },
  onIOSKeyboard() { openIOSKeyboard(); },
  feedback(kind) {
    sound.click(kind);
    haptic();
    if (feedbackLogs++ < 3) remoteLog('info', [`feedback: sounds ${settings.sounds} haptics ${settings.haptics} volume ${settings.volume} audio ${sound.state()}`]);
  },
});

// ───── Trackpad ─────
function scrollMac(dx, dy, glide = false) {
  keyboard.markUsed();
  if (glide !== acc.glide) { flush(true); acc.glide = glide; } // finger steps and glide steps go apart
  const k = 2.4 * settings.scrollSpeed * (settings.naturalScroll ? 1 : -1);
  acc.sx += dx * k;
  acc.sy += dy * k;
  flushSoon();
}
/** The fingers lifted, or the glide after them stopped: the Mac ends the gesture like a trackpad
 *  (apps that page sideways, like Calendar, only follow scrolls that begin and end). */
function scrollEnd(glide) { sendNow({ t: 's', p: glide ? 'me' : 'e' }); }
/** Three or four fingers swiping: Mission Control, App Exposé, or the next Space. */
function swipeMac(dir) {
  const a = { up: 'missionControl', down: 'appExpose', left: 'spaceRight', right: 'spaceLeft' }[dir];
  sendNow({ t: 'act', a });
  haptic();
}
// A pinch on a trackpad is the Mac's: the page or app under the pointer zooms, as on a MacBook.
let pinchLast = 1;
function zoomMac(phase, ratio) {
  if (phase === 'start') {
    pinchLast = 1;
    sendNow({ t: 'z', p: 'b' });
  } else if (phase === 'change') {
    const m = ratio / pinchLast - 1;
    if (Math.abs(m) < 0.002) return;
    pinchLast = ratio;
    sendNow({ t: 'z', p: 'c', m: +m.toFixed(4) });
  } else {
    sendNow({ t: 'z', p: 'e' });
  }
}
const trackpad = new Trackpad($('#padzone'), $('#trackpad'), {
  ...pointer,
  probe: () => probeText(),
  tapped: (id) => tappedText(id),
  scroll: scrollMac,
  scrollEnd,
  zoom: zoomMac,
  swipe3: swipeMac,
  touched() {
    keyboard.markUsed();
    const hint = $('#trackpad .hint');
    if (hint && !hint.classList.contains('gone')) {
      hint.classList.add('gone');
      setSetting('hintSeen', true);
    }
  },
});
if (settings.hintSeen) $('#trackpad .hint').classList.add('gone');

// ───── Shortcut buttons: beside the trackpad, and the app's keys on the full screen ─────
/** A shortcut, pressed and let go (with the modifiers it needs, plus any latched on the keyboard). */
function tapCombo(code, mods = 0) {
  keyboard.markUsed();
  const mod = mods | keyboard.mask();
  sendNow({ t: 'k', c: code, d: 1, mod });
  sendNow({ t: 'k', c: code, d: 0, mod });
  keyboard.consumeLatched();
}
function runKey(a) {
  sound.click('key', 'pad');
  haptic();
  if (a.act === 'dictate') dictation.toggle();
  else if (a.act === 'holdCommand') toggleHoldCommand();
  else if (a.act === 'screenshot') isRemote() ? tapCombo(0x15, MOD.shift | MOD.control | MOD.command) : startShot(); // Remote: ⌃⇧⌘4
  else if (a.act) sendNow({ t: 'act', a: a.act });
  else tapCombo(a.k[0], a.k[1]);
}
const dictation = new Dictation($('#dictation'), {
  type: (text) => { keyboard.markUsed(); sendNow({ t: 'txt', s: text }); },
  openKeyboard: () => openIOSKeyboard(),
  changed: (on) => { for (const b of document.querySelectorAll('[data-act="dictate"], #tool-mic')) b.classList.toggle('on', on); },
  say: (text, level) => showBanner(text, level, 5000),
});
// Trackpad layout (no keyboard): copy, paste, undo / redo, dictate, return beside the trackpad.
// (With the keyboard they're in its top row instead: appkeys.js.)
const SIDE_KEYS = { l: [COPY, PASTE, UNDO], r: [REDO, DICTATE, RETURN] };
for (const side of ['l', 'r']) {
  const box = $(`#padside-${side}`);
  for (const a of SIDE_KEYS[side]) {
    const b = document.createElement('button');
    b.type = 'button';
    if (a.act) b.dataset.act = a.act;
    b.setAttribute('aria-label', a.l);
    b.innerHTML = `${ICONS[a.i]}<span>${a.l}</span>`;
    b.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      b.classList.add('pressed');
      runKey(a);
    });
    const up = () => b.classList.remove('pressed');
    b.addEventListener('pointerup', up);
    b.addEventListener('pointercancel', up);
    box.appendChild(b);
  }
}
/** Beside the trackpad (x, y, w, h in the deck), when the margins have room for a column of buttons. */
function placeSides(x, y, w, h, W) {
  // One size for both columns: what the longer one fits.
  const most = Math.max(SIDE_KEYS.l.length, SIDE_KEYS.r.length);
  const size = Math.floor(Math.min(56, x - 12, W - (x + w) - 12, (h - (most - 1) * 6) / most));
  for (const side of ['l', 'r']) {
    const box = $(`#padside-${side}`);
    const room = side === 'l' ? x : W - (x + w);
    const n = SIDE_KEYS[side].length;
    const gap = Math.min(12, Math.max(6, (h - n * size) / (n + 1)));
    box.hidden = !settings.padButtons || size < 34;
    if (box.hidden) continue;
    const colH = n * size + (n - 1) * gap;
    Object.assign(box.style, {
      left: `${side === 'l' ? (room - size) / 2 : x + w + (room - size) / 2}px`,
      top: `${y + (h - colH) / 2}px`, width: `${size}px`, gap: `${gap}px`,
    });
    box.style.setProperty('--b', `${size}px`);
  }
}
function hideSides() { for (const side of ['l', 'r']) $(`#padside-${side}`).hidden = true; }

// On the full screen (folded, or sideways): copy, paste, undo and redo beside 🎙, ⌨︎ and ⚙︎.
const HOLD_CMD = { l: 'Hold Command', i: 'command', act: 'holdCommand' };
const TOOL_KEYS = [HOLD_CMD, COPY, PASTE, UNDO, REDO, { l: 'Screenshot', i: 'screenshot', act: 'screenshot' }, RETURN];
/** The ⌘ button: held down (locked, like double-tapping ⌘ on the keyboard) until tapped again, so a
 *  click is a ⌘-click (a link opens in your browser, in the background) and shortcuts get ⌘ too. */
function toggleHoldCommand() {
  const s = keyboard.mods.command;
  s.locked = !s.locked;
  s.latched = false;
  keyboard.renderMods();
}
function showHeldCommand(kb = keyboard) {
  const on = kb.mods.command.locked || kb.mods.command.latched;
  for (const b of document.querySelectorAll('[data-act="holdCommand"]')) {
    b.classList.toggle('held', on);
    b.setAttribute('aria-pressed', String(on));
  }
}
function setMacApp(app) {
  keyboard.setApp(app || null);
  renderRemoteKeys(app || null);
}
function renderToolKeys() {
  const box = $('#tool-keys');
  box.textContent = '';
  const on = new Set(String(settings.toolButtons).split(','));
  $('#tool-mic').hidden = !on.has('dictate');
  $('#tool-kb').hidden = !on.has('keyboard');
  for (const a of TOOL_KEYS) {
    if (!on.has(a.i)) continue;
    const b = document.createElement('button');
    b.type = 'button';
    b.setAttribute('aria-label', a.l);
    if (a.act) b.dataset.act = a.act;
    b.innerHTML = ICONS[a.i];
    b.addEventListener('pointerdown', (e) => { e.preventDefault(); runKey(a); });
    box.appendChild(b);
  }
  showHeldCommand();
}
renderToolKeys();

// ───── Remote mode (the Mac's screen on a TV): the phone is a trackpad with shortcut buttons above it ─────
/** The Layout setting is Remote. */
const isRemote = () => settings.layout === 'remote';
/** …and the Mac has switched to it (no picture comes), on a live connection. */
const remoteLive = () => isRemote() && !!cfg?.remote && link.open;
const TAB = { l: 'Tab', i: 'tab', k: [0x30, 0] };
const TOOL_SET_SVG = $('#tool-set').innerHTML;
const remoteEl = document.createElement('div');
remoteEl.id = 'remote-keys';
$('#deck').appendChild(remoteEl);
let remoteApp = null;
/** The app in front's shortcuts (as on the keyboard's top row), then the everyday ones. */
function renderRemoteKeys(app = remoteApp) {
  remoteApp = app;
  if (!isRemote()) { remoteEl.textContent = ''; return; }
  const keys = [...appKeysFor(app), HOLD_CMD, { l: 'Screenshot', i: 'screenshot', act: 'screenshot' }, TAB, RETURN,
    { l: 'Keyboard', i: 'keyboard', act: 'iosKeyboard' }, { l: 'Settings', i: 'settings', act: 'settings' }];
  remoteEl.textContent = '';
  for (const a of keys) {
    const b = document.createElement('button');
    b.type = 'button';
    if (a.act) b.dataset.act = a.act;
    b.setAttribute('aria-label', a.l);
    const icon = a.i === 'settings' ? TOOL_SET_SVG : a.i === 'tab' ? '<b class="txt">⇥</b>' : ICONS[a.i] || `<b class="txt">${a.l.slice(0, 3)}</b>`;
    b.innerHTML = `${icon}<span>${a.l.replace(/ \(.*\)$/, '')}</span>`;
    b.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      b.classList.add('pressed');
      if (a.act === 'iosKeyboard') { haptic(); openIOSKeyboard(); }
      else if (a.act === 'settings') { haptic(); sheet.isOpen ? sheet.close() : openSheet(); }
      else runKey(a);
    });
    const up = () => b.classList.remove('pressed');
    b.addEventListener('pointerup', up);
    b.addEventListener('pointercancel', up);
    remoteEl.appendChild(b);
  }
  showHeldCommand();
  if (dictation.listening) for (const x of remoteEl.querySelectorAll('[data-act="dictate"]')) x.classList.add('on');
  layoutDeck(); // another app in front can mean another number of rows
}
/** Tell the Mac: Remote mode on or off (no picture, no Duo display), with what it should show otherwise. */
let modeTimer = 0;
function sendMode() {
  clearTimeout(modeTimer);
  lastBox = screen.boxPixels(); // so the resize check doesn't also send this shape as a 'nano' meanwhile
  modeTimer = setTimeout(() => {
    if (!link.open || !authed) return;
    lastBox = screen.boxPixels();
    link.send({ t: 'mode', remote: isRemote(), nano: nanoRequest(), box: lastBox });
    link.send({ t: 'sound', on: macSoundOn(), codec: soundCodec() });
    if (!macSoundOn()) speaker.stop();
  }, 500);
}
/** The Mac's sound on the phone: not in Remote mode (it plays on the TV). */
const macSoundOn = () => !!settings.macSound && !isRemote();

$('#tool-mic')?.addEventListener('pointerdown', (e) => { e.preventDefault(); haptic(); dictation.toggle(); });
// Every full-screen button squeezes and flashes when tapped (restarted on quick repeat taps).
$('#tools').addEventListener('pointerdown', (e) => {
  const b = e.target.closest('#tools button');
  if (!b) return;
  b.classList.remove('pop');
  void b.offsetWidth;
  b.classList.add('pop');
}, true);
$('#tools').addEventListener('animationend', (e) => e.target.classList?.remove('pop'));
addHapticSwitch($('#trackpad'));

// ───── Touch on the screen half ─────
// Screen only: tapping a text field on the Mac brings up the iPhone's own keyboard. The finger going
// down asks the Mac what's under it; the answer is usually back before the finger lifts, and iOS
// only shows its keyboard from inside the tap. If it's late, a Type button appears instead.
const hits = new Map();
let hitSeq = 0, typeBtnTimer = 0;
function probeText(nx, ny) {
  if (view().layout === 'laptop' || !link.open || typing()) return 0;
  const id = ++hitSeq;
  hits.set(id, { text: null, tapped: 0 });
  if (hits.size > 8) hits.delete(hits.keys().next().value);
  // From the trackpad: whatever is under the Mac's pointer.
  link.send(nx === undefined ? { t: 'hit', id } : { t: 'hit', id, x: nx, y: ny });
  return id;
}
function tappedText(id) {
  const h = hits.get(id);
  if (!h) return;
  if (h.text) openIOSKeyboard();
  else if (h.text === null) h.tapped = performance.now();
}
function hitResult(m) {
  const h = hits.get(m.id);
  if (!h) return;
  h.text = !!m.text;
  if (h.text && h.tapped && performance.now() - h.tapped < 1500 && !typing()) showTypeButton();
}
function showTypeButton() {
  const b = $('#type-btn');
  if (!b) return;
  b.hidden = false;
  clearTimeout(typeBtnTimer);
  typeBtnTimer = setTimeout(() => { b.hidden = true; }, 4000);
}
$('#type-btn')?.addEventListener('click', () => { $('#type-btn').hidden = true; openIOSKeyboard(); });
// Without the keyboard (Trackpad and Screen only layouts): the iPhone keyboard and Settings, always at hand.
$('#tool-kb')?.addEventListener('click', () => openIOSKeyboard());
$('#tool-set')?.addEventListener('click', () => (sheet.isOpen ? sheet.close() : openSheet()));

// Screen only: the screen is touched where you point (LidTouch), or is one big trackpad.
const screenIsPad = () => { const v = view(); return (v.layout === 'screen' || v.layout === 'keyboard') && v.screenTouch === 'trackpad'; };
const lidTouch = new LidTouch($('#screen-area'), screen, {
  ...pointer, scroll: scrollMac, scrollEnd, swipe3: swipeMac, probe: probeText, tapped: tappedText, enabled: () => !screenIsPad(),
  screenOnly: () => view().layout === 'screen',
});
const screenPad = new Trackpad($('#screen-area'), $('#screen-area'), {
  ...pointer, probe: () => probeText(), tapped: (id) => tappedText(id), scroll: scrollMac, scrollEnd, zoom: zoomMac, swipe3: swipeMac,
  touched: () => keyboard.markUsed(), enabled: screenIsPad,
});

// ───── Settings sheet ─────
const sheet = new Sheet($('#sheet'), {
  iosKeyboard: () => { sheet.close(); openIOSKeyboard(); },
  resetZoom: () => screen.resetZoom(),
  refresh: () => link.send({ t: 'refresh' }),
  reconnect: () => { fatal = null; showBanner('Connecting…', 'info', 2500); link.reconnectNow(); },
  // Local mode's one-time setup: the profile that makes this iPhone trust the Mac on the local
  // network. iOS installs profiles from Safari only (not from a Home Screen app).
  localSetup: () => {
    const url = `https://${location.host}${cfg?.files?.profile || '/macpocket-local.mobileconfig'}`;
    if (navigator.standalone) location.href = `x-safari-${url}`;
    else location.href = url;
  },
  // The iPhone app's Macs (Settings › Macs).
  macOpen: (mac) => native?.call({ t: 'mac-open', mac }).catch((e) => showBanner(e?.message || 'Couldn’t open that Mac', 'error', 3000)),
  macRemove: (mac) => {
    if (!confirm(`Remove ${mac.split('.')[0]} from this app?`)) return;
    native?.call({ t: 'mac-remove', mac }).then(refreshMacs).catch(() => {});
  },
  macScan: () => native?.call({ t: 'scan-qr' }).then((text) => text && native.call({ t: 'mac-open', mac: text }))
    .catch((e) => showBanner(/NotAllowed/.test(e?.message || e) ? 'Allow the camera for MacPocket in the iPhone’s Settings.'
      : e?.message || 'Couldn’t add that Mac', 'error', 4000)),
  whisperDownload: (cellular = false) => refreshWhisper({ download: true, cellular }),
  whisperCellular: () => refreshWhisper({ download: true, cellular: true }),
  splitAuto: () => { setSetting({ trackpad: 'hingePad', keyboard: 'hingeKb' }[settings.layout] || 'hinge', null); sheet.update(sheetInfo()); },
  resetAll: () => {
    if (!confirm('Put every setting on this iPhone back to how it came? The pairing with your Mac stays.')) return;
    resetSettings();
    location.reload();
  },
  macType: () => {
    const n = prompt('The Mac’s name, as the Tailscale app lists it (e.g. fabios-imac):');
    if (n) native?.call({ t: 'mac-open', mac: n }).catch((e) => showBanner(e?.message || 'Couldn’t open that Mac', 'error', 3000));
  },
  tailnetLogin: () => native?.call({ t: 'tailnet-login' }).catch(() => {}),
  tailnetOn: () => native?.call({ t: 'tailnet-enable', on: true }).catch(() => {}),
  tailnetOff: () => native?.call({ t: 'tailnet-enable', on: false }).catch(() => {}),
  endSession: () => {
    sheet.close();
    keyboard.releaseAll();
    trackpad.reset();
    link.send({ t: 'rel' });
    link.send({ t: 'bye' });
    fatal = 'ended';
    setTimeout(() => link.close(), 150);
    setOverlay('error', 'Session ended', 'Your Mac is back to normal.', 'Reconnect');
  },
  display: (i) => { screen.resetZoom(); link.send({ t: 'display', i }); },
  lock: () => lockPhone(),
  changePin: () => { sheet.close(); askPin('change'); },
  touchIdSpot: () => { sheet.close(); setSetting('touchId', ''); showTouchId(true); },
  forget: () => {
    if (!confirm(`Unpair this iPhone from ${macName()}? To use it again you’ll have to pair it at the Mac.`)) return;
    sheet.close();
    link.send({ t: 'rel' });
    link.send({ t: 'forget' });
    unpairLocally();
    showPairing();
  },
});

function lockPhone() {
  sheet.close();
  keyboard.releaseAll();
  trackpad.reset();
  link.send({ t: 'rel' });
  link.send({ t: 'lock' }); // the Mac forgets the unlock and hangs up; reconnecting asks for passkey
  setTicket('');
  authed = false;
  updateAwake();
  showAuth('Locked', '');
}

function sheetInfo() {
  return {
    mac: cfg?.mac, display: cfg?.display, test: cfg?.test,
    displays: cfg?.displays, displayIndex: cfg?.displayIndex, nanoActive: !!cfg?.nano,
    layout: cfg?.keyboard?.layout, connected: link.open, rtt: link.rtt, device, micInstalled: cfg?.mic?.installed, micUpdate: cfg?.mic?.update, micOn: mic.running,
    route: link.open ? link.route : '', localReady: !!link.local, localTrusted, tailnet, whisper: whisperStatus,
    nanoSizes: cfg?.nanoSizes, fps: lastStats.fps, kbps: lastStats.kbps, macs: macsInfo,
    path: link.open && link.route === 'tailscale' ? tsPath : null,
  };
}

function openSheet() {
  refreshWhisper();
  refreshMacs();
  sheet.update(sheetInfo());
  sheet.open();
  for (const k of document.querySelectorAll('#keyboard .attn')) k.classList.remove('attn');
  syncPocketDock();
}

// Wrap sheet.close so closing Settings brings the Floating Liquid Glass control right back.
const _closeSheet = sheet.close.bind(sheet);
sheet.close = () => { _closeSheet(); syncPocketDock(); };

// ───── MacPocket Floating Liquid Glass Control ─────
let micStarting = false;
let lastLidHeightPx = 0;
let lastNativeLevelAt = 0;

function toggleMicFromDock() {
  if (settings.mic) {
    setSetting('mic', false);
    showBanner('Mac microphone restored', 'info', 2400);
  } else {
    if (cfg?.mic && !cfg.mic.installed) {
      showBanner(micMissing(), 'warn', 8000);
      return;
    }
    setSetting('mic', true);
    showBanner('iPhone mic ready — forwards automatically when a Mac app listens', 'info', 3400);
  }
  sheet.update(sheetInfo());
  syncPocketDock();
}

function setLayoutFromDock(target) {
  if (sideways || foldedOpen) {
    showBanner('Unfold upright to switch between Keyboard and Full Trackpad', 'info', 2600);
    return;
  }
  if (settings.layout !== target) {
    setSetting('layout', target);
    sheet.update(sheetInfo());
  }
  syncPocketDock();
}

const pocketDock = new PocketDock(pocketDockEl, micLivePillEl, {
  onLayout: setLayoutFromDock,
  onMicToggle: toggleMicFromDock,
  onSettings: () => (sheet.isOpen ? sheet.close() : openSheet()),
  onFeedback: () => { sound.click('mod', 'pad'); haptic('select'); },
});

/** With a keyboard, its top row has the controls (Keys, Pad, Mic, Settings) and the floating bar stays off
 *  the Mac's screen; unless that row is set to F1–F12. Remote keeps the app's shortcuts there. */
function controlsInKeys() {
  const l = view().layout;
  return (l === 'laptop' || l === 'keyboard') && !settings.fnStandard;
}

function pocketDockVisible() {
  const shotHidden = !$('#shot') || $('#shot').hidden;
  const isTyping = document.activeElement === $('#ios-input');
  return !lidClosed && !sheet.isOpen && overlay.className === 'hidden' && shotHidden && !isRemote() && !isTyping;
}

function syncNativePocket(levelOnly = false) {
  if (!native?.liquidGlass) return;
  const now = performance.now();
  if (levelOnly && now - lastNativeLevelAt < 60) return;
  lastNativeLevelAt = now;
  const v = view();
  const micRunning = !!micRef?.running;
  const micLevel = micRef?.level || 0;
  native.call({
    t: 'pocket-ui',
    visible: pocketDockVisible() && settings.pocketDock !== false,
    inKeys: controlsInKeys(),
    layout: v.layout,
    micEnabled: !!settings.mic,
    micLive: micRunning,
    micStarting: !!micStarting,
    micInstalled: cfg?.mic ? !!cfg.mic.installed : true,
    micLevel,
    lidY: lastLidHeightPx,
    screenOnly: v.layout === 'screen',
    sideways: sideways || foldedOpen,
    shy: pocketShy,
    topInset: safeArea().top,
  }).catch(() => {});
}

let micRef = null;
function syncPocketDock() {
  const v = view();
  const visible = pocketDockVisible(), inKeys = controlsInKeys();
  const micState = {
    micEnabled: !!settings.mic,
    micLive: !!micRef?.running,
    micInstalled: cfg?.mic ? !!cfg.mic.installed : true,
  };
  keyboard.setControls({ on: inKeys, layout: v.layout, ...micState });
  pocketDock.update({
    visible,
    inKeys,
    layout: v.layout,
    screenOnly: v.layout === 'screen',
    sideways: sideways || foldedOpen,
    micStarting,
    ...micState,
  });
  if (v.layout === 'trackpad' && pocketShy) {
    pocketShy = false;
    pocketDock.setShy(false);
  }
  // In Trackpad mode with the Floating Liquid Glass control on, hide the legacy #tools strip so the
  // bottom half stays a clean, unobstructed full-surface trackpad.
  const inPad = v.layout === 'trackpad' && settings.pocketDock !== false;
  if (v.layout === 'trackpad') toolsEl.hidden = inPad;
  const toolSetBtn = $('#tool-set');
  if (toolSetBtn) toolSetBtn.hidden = inPad;
  const toolMicBtn = $('#tool-mic');
  if (toolMicBtn && v.layout === 'trackpad') {
    const on = new Set(String(settings.toolButtons).split(','));
    toolMicBtn.hidden = !on.has('dictate') || (settings.pocketDock !== false && settings.padButtons !== false);
  }
  syncNativePocket();
}

window.macPocketCommand = (cmd) => {
  if (!cmd || typeof cmd !== 'object') return;
  if (cmd.act === 'layout' && (cmd.value === 'laptop' || cmd.value === 'trackpad')) {
    sound.click('mod', 'pad');
    setLayoutFromDock(cmd.value);
  } else if (cmd.act === 'mic') {
    sound.click('mod', 'pad');
    toggleMicFromDock();
  } else if (cmd.act === 'settings') {
    sound.click('mod', 'pad');
    sheet.isOpen ? sheet.close() : openSheet();
  }
};

if (!settings.sheetSeen) keyboard.settingsKey()?.classList.add('attn');

/** Once per launch, a moment after the Mac appears: light up the ⚙︎ key and label it, then fade away. */
let tipShown = false;
function settingsTip(tries = 0) {
  if (tipShown || sheet.isOpen || settings.pocketDock !== false) return;
  const key = keyboard.settingsKey();
  const ready = app.classList.contains('live') && overlay.className === 'hidden' && key?.offsetParent;
  if (!ready) { if (tries < 5) setTimeout(() => settingsTip(tries + 1), 1000); return; }
  tipShown = true;
  const tip = document.createElement('div');
  tip.id = 'settings-tip';
  tip.textContent = 'Settings';
  app.appendChild(tip);
  const k = key.getBoundingClientRect(), a = app.getBoundingClientRect();
  const over = Math.max(0, (k.width - tip.offsetWidth) / 2); // a key wider than the label: centered over it
  const right = a.right - k.right + over;
  tip.style.right = `${right}px`;
  tip.style.top = `${k.top - a.top - tip.offsetHeight - 9}px`;
  tip.style.setProperty('--arrow-right', `${Math.max(6, k.width / 2 - over - 5)}px`);
  key.classList.add('spot');
  requestAnimationFrame(() => tip.classList.add('on'));
  setTimeout(() => {
    tip.classList.remove('on');
    key.classList.remove('spot');
    setTimeout(() => tip.remove(), 400);
  }, 2600);
}

// ───── Layout ─────
let lastBox = [0, 0];
let resizeTimer = 0;

function px(v) { return parseFloat(v) || 0; }

// CSS custom properties hold the unresolved env(...) text, so measure the safe areas with a probe.
const probe = document.createElement('div');
probe.style.cssText = 'position:fixed;visibility:hidden;pointer-events:none;height:100lvh;' +
  'padding:env(safe-area-inset-top,0px) env(safe-area-inset-right,0px) env(safe-area-inset-bottom,0px) env(safe-area-inset-left,0px)';
document.body.appendChild(probe);
function safeArea() {
  const c = getComputedStyle(probe);
  return { top: px(c.paddingTop), right: px(c.paddingRight), bottom: px(c.paddingBottom), left: px(c.paddingLeft) };
}

/** What the screen shows. Upright and open: the Layout setting. Turned sideways, or folded with
 *  "Folding closes the lid" off: all screen, and the whole screen is a trackpad. */
let sideways = false, foldedOpen = false;
function view() {
  // Remote: upright, the Mac's keyboard over the trackpad; sideways, shortcut buttons over it.
  if (settings.layout === 'remote') return { layout: 'remote', screenTouch: 'trackpad', kb: !sideways };
  if (sideways || foldedOpen) return { layout: 'screen', screenTouch: 'trackpad' };
  // Keyboard layout: no trackpad below, so the screen is one.
  if (settings.layout === 'keyboard') return { layout: 'keyboard', screenTouch: 'trackpad' };
  return { layout: settings.layout, screenTouch: settings.screenTouch };
}

/** Keyboard layout, automatic: the screen gets everything but what an edge-to-edge keyboard needs. */
function keyboardSplit() {
  const H = app.clientHeight || innerHeight, W = innerWidth;
  const u = (W - 6) / 15.6, deckH = u * KB_UNITS + Math.max(9, H * 0.035) + Math.max(6, safeArea().bottom * 0.75) + 4;
  return Math.max(0.4, Math.min(0.8, 1 - deckH / H));
}
// The keyboard's height in key units: 5 rows + the top row (0.8) + gaps and the well around them.
const KB_UNITS = 6.54;

/** The iPhone Duo's fold, from the iPhone app (Fold.swift; Safari has it behind a flag): null on any other
 *  phone, in the browser, and while the page and the app don't agree on the shape (mid-turn). */
let fold = null;
window.duoFold = (f) => { fold = f && f.end > f.start ? f : null; layout(); };
function foldNow(vertical) {
  if (!fold || fold.vertical !== vertical) return null;
  return Math.abs(fold.w - innerWidth) < 2 && Math.abs(fold.h - innerHeight) < 2 ? fold : null;
}
/** How far below the top of the deck the fold's strip ends: keys and buttons start under it. The same flat
 *  open and folded, so nothing moves (and the Mac's display keeps its size) as the phone folds. */
function foldInDeck(lidPx) {
  const f = foldNow(false);
  return f && lidPx > f.start && lidPx < f.end ? f.end - lidPx : 0;
}

/** Screen share of the height: the setting, or automatic (more screen on tall, non-folding phones). */
function split() {
  const l = view().layout;
  const own = l === 'trackpad' ? settings.hingePad : l === 'keyboard' ? settings.hingeKb : settings.hinge; // each layout keeps its own
  if (own) return own;
  if (l === 'keyboard') return keyboardSplit();
  // A folded foldable can say where the fold is (Viewport Segments API; behind a flag in Safari 27.1).
  const f = foldNow(false);
  if (f) return (f.start + f.end) / 2 / innerHeight;
  const seg = window.viewport?.segments;
  if (seg?.length === 2 && seg[0].height < innerHeight * 0.9) return (seg[0].y + seg[0].height) / innerHeight;
  return innerHeight / innerWidth > 1.8 ? 0.56 : 0.5;
}

setAutoSplit(split); // Settings shows the split in use, whichever layout

function layout() {
  const H = app.clientHeight || window.innerHeight;
  // iPhone Duo (inner display, fold across): the status bar is an 82 pt strip with the clock and status
  // ring in its right corner only (a regular iPhone's runs across a 47–62 pt one). iOS can't hide it.
  const tallTop = safeArea().top >= 70;
  // iOS may take the iPhone keyboard's height off the window: while it's up, the phone keeps the shape
  // it had (unless it turns).
  const winH = typing() && innerWidth === kbShape.w ? Math.max(innerHeight, kbShape.h) : innerHeight;
  checkFold(tallTop, winH);
  sideways = innerWidth > winH;
  const v = view();
  const screenOnly = v.layout === 'screen';
  const remote = v.layout === 'remote';
  const padOnly = v.layout === 'trackpad' || (remote && !v.kb);
  app.classList.toggle('screen-only', screenOnly);
  app.classList.toggle('pad-only', padOnly);
  app.classList.toggle('remote', remote);
  app.classList.toggle('remote-kb', remote && !!v.kb);
  $('#tools').hidden = v.layout === 'laptop' || v.layout === 'keyboard' || remote
    || (v.layout === 'trackpad' && settings.pocketDock !== false);
  // Full screen: the buttons in a row along the bottom (next to the stats), or, where the row
  // doesn't fit (folded upright), in a column at the right edge.
  // Folded like a book: they stay on its right half.
  const book = foldNow(true)?.active ? foldNow(true) : null;
  app.classList.toggle('book', !!book);
  app.style.setProperty('--fold-end', `${book ? book.end : 0}px`);
  const nButtons = toolsEl.querySelectorAll('button:not([hidden])').length;
  const rowW = nButtons * 38 + (nButtons - 1) * 7 + 12;
  const statsW = settings.stats ? 150 : 0;
  toolsEl.classList.toggle('col', screenOnly && rowW + statsW + 12 > innerWidth - (book?.end || 0));
  app.classList.toggle('nano', settings.macDisplay === 'nano');
  app.classList.toggle('duo', !!settings.seenDuo);
  app.classList.toggle('show-notch', !!settings.notch);
  app.classList.toggle('haptics', !!settings.haptics);
  app.classList.toggle('tall-top', tallTop);
  // The iPhone app has no status bar: where nothing sits across the top (the iPhone Duo's inner
  // screen: its camera is in a corner), the Mac's screen runs to the top edge.
  const bareTop = !!native && safeArea().top < 20;
  app.classList.toggle('full-top', bareTop || (tallTop && settings.topEdge === 'full'));
  // Remote: no screen once connected; until then the whole page is the start / sign-in screen.
  const lidPx = remote ? (overlay.className === 'hidden' ? 0 : H) : screenOnly ? H : Math.round(H * split());
  lastLidHeightPx = lidPx;
  app.style.setProperty('--lid-h', `${lidPx}px`);
  // Stats live on the trackpad, out of the way; with no trackpad, on the screen.
  // (Full screen: in the same box as the buttons, so they share the bottom line.)
  const statsHome = screenOnly ? app : $('#trackpad');
  if (statsEl.parentElement !== statsHome) statsHome.appendChild(statsEl);
  if (!screenOnly) layoutDeck();
  screen.layout();
  if (typing()) fitAboveKeyboard();
  const chin = $('#chin');
  chin.classList.toggle('tiny', chin.clientHeight < 12);
  syncPocketDock();
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(sendResizeIfNeeded, 350);
}

// ───── Folding the iPhone Duo closes the lid ─────
// Unfolded, an iPhone Duo's inner screen is nearly square (669×951) under its tall 82 pt status bar.
// Folded, the app moves to the cover screen, much the same shape but a third narrower (466×678).
// So the short side, compared with the inner screen's, tells them apart in either orientation.
// Folded: show a closed lid and hang up like a closed MacBook, so the Mac stops sharing its screen
// and can sleep. The setting turns this off.
const closedEl = $('#closed');
let lidClosed = false, foldTimer = 0, lastW = 0, lastH = 0;
function checkFold(tallTop, winH) {
  const long = Math.max(innerWidth, winH), short = Math.min(innerWidth, winH) || 1;
  // (The iPhone app hides the status bar, so there it goes by the shape alone: the inner screen is the
  // biggest nearly square one it's been shown on.)
  if ((tallTop || native) && long / short < 1.6 && short > settings.duoShort) {
    setSetting('duoShort', short);
    if (!settings.seenDuo) setSetting('seenDuo', true);
  }
  const foldedShape = settings.seenDuo && settings.duoShort > 0 && short < settings.duoShort * 0.85;
  if (Math.abs(innerWidth - lastW) > 20 || Math.abs(winH - lastH) > 20) {
    lastW = innerWidth;
    lastH = winH;
    const sa = safeArea();
    remoteLog('info', [`fold: ${innerWidth}×${winH} top ${sa.top} sides ${sa.left}/${sa.right} lvh ${probe.offsetHeight} ` +
      `zoom ${(visualViewport?.scale || 1).toFixed(2)} (inner screen short side ${settings.duoShort})`]);
  }
  const folded = settings.foldCloses && foldedShape;
  foldedOpen = foldedShape && !settings.foldCloses; // used folded: the whole screen is a trackpad
  if (lidClosed) orientLid();
  clearTimeout(foldTimer);
  if (folded === lidClosed) return;
  // Folding and unfolding pass through odd sizes: act on the shape it settles in.
  foldTimer = setTimeout(() => (folded ? closeLid() : openLid()), folded ? 250 : 0);
}
/** Keep the lid fixed to the phone while iOS turns the page with it (see #closed in app.css). */
function orientLid() {
  const turn = typeof window.orientation === 'number' ? window.orientation : ((screen.orientation?.angle || 0) + 180) % 360 - 180;
  const sideways = Math.abs(turn) % 180 === 90;
  closedEl.style.setProperty('--turn', `${-turn}deg`);
  closedEl.style.setProperty('--lid-w', sideways ? '100vh' : '100vw');
  closedEl.style.setProperty('--lid-h2', sideways ? '100vw' : '100vh');
}
function closeLid() {
  if (lidClosed) return;
  lidClosed = true;
  remoteLog('info', [`lid: folded (${innerWidth}×${innerHeight})`]);
  closedEl.classList.toggle('silver', settings.theme === 'silver');
  orientLid();
  closedEl.hidden = false;
  if (sheet.isOpen) sheet.close();
  micWanted = false;
  mic.stop();
  keyboard.releaseAll();
  trackpad.reset();
  lidTouch.reset();
  screenPad.reset();
  link.send({ t: 'rel' });
  if (link.open) link.close();
  updateAwake();
  syncPocketDock();
}
function openLid() {
  if (!lidClosed) return;
  lidClosed = false;
  closedEl.hidden = true;
  if (!document.hidden && !fatal) link.reconnectNow();
  syncPocketDock();
}

function layoutDeck() {
  const W = deck.clientWidth, H = deck.clientHeight;
  if (!W || !H) return;
  const sa = safeArea();
  const sab = sa.bottom, sal = sa.left, sar = sa.right;
  // Edge to edge: the keyboard as wide as the phone (bigger keys), no MacBook margins or grilles.
  const remoteKb = view().layout === 'remote' && view().kb; // Remote, upright: keyboard over a full-width trackpad
  const wide = view().layout === 'laptop' || view().layout === 'keyboard' || remoteKb;
  const kbOnly = view().layout === 'keyboard';
  $('#padzone').style.display = kbOnly ? 'none' : '';
  const padX = (wide ? 3 : Math.max(8, W * 0.025)) + Math.max(sal, sar);
  const foldPad = foldInDeck(lastLidHeightPx);
  const padTop = Math.max(9, H * 0.035, foldPad);
  const padBot = Math.max(6, sab * 0.75); // just clear of the home indicator, like a tab bar
  const aw = W - 2 * padX, ah = H - padTop - padBot;

  if (view().layout === 'remote' && !remoteKb) {
    // Shortcut buttons in rows across the top, then the trackpad down to the bottom.
    hideSides();
    for (const id of ['#speaker-l', '#speaker-r']) $(id).classList.remove('on');
    const top = Math.max(sa.top, 8) + 6, gap = 8;
    const cols = Math.max(4, Math.floor((aw + gap) / (58 + gap)));
    const size = Math.floor((aw - (cols - 1) * gap) / cols);
    const rows = Math.max(1, Math.ceil(remoteEl.children.length / cols));
    const keysH = rows * Math.min(size, 60) + (rows - 1) * gap;
    Object.assign(remoteEl.style, { left: `${padX}px`, top: `${top}px`, width: `${aw}px`, height: `${keysH}px`,
      gridTemplateColumns: `repeat(${cols}, 1fr)`, gap: `${gap}px` });
    remoteEl.style.setProperty('--b', `${Math.min(size, 60)}px`);
    const zone = $('#padzone'), tp = $('#trackpad');
    const tpTop = top + keysH + 14;
    Object.assign(zone.style, { left: '0px', top: '0px', width: `${W}px`, height: `${H}px` });
    Object.assign(tp.style, { left: `${padX}px`, top: `${tpTop}px`, width: `${aw}px`, height: `${Math.max(80, H - tpTop - padBot)}px` });
    return;
  }

  if (view().layout === 'trackpad') {
    // Pure full-surface trackpad: fills the entire bottom half edge-to-edge (no side shortcut buttons by default).
    const tp = $('#trackpad'), zone = $('#padzone');
    const side = settings.padButtons && W >= 340 ? Math.min(66, W * 0.15) : 0;
    const tpX = side ? padX + side : Math.max(4, Math.max(sal, sar) + 4);
    const tpTop = side ? padTop : Math.max(5, foldPad);
    const tpBot = side ? padBot : Math.max(4, sab * 0.45);
    const tw = side ? aw - 2 * side : W - 2 * tpX;
    const th = H - tpTop - tpBot;
    Object.assign(zone.style, { left: '0px', top: '0px', width: `${W}px`, height: `${H}px` });
    Object.assign(tp.style, { left: `${tpX}px`, top: `${tpTop}px`, width: `${tw}px`, height: `${th}px` });
    if (side) placeSides(tpX, tpTop, tw, th, W); else hideSides();
    for (const id of ['#speaker-l', '#speaker-r']) $(id).classList.remove('on');
    return;
  }

  // Keyboard: 15.6u wide × 6.3u tall (keys + well); leave at least ~38% of the height for the trackpad
  // (~34% edge to edge, where it fills the width even when the height is what limits the keys).
  let u = Math.min(aw / 15.6, (ah * (kbOnly ? 1 : remoteKb ? 0.5 : wide ? 0.64 : 0.6)) / KB_UNITS);
  u = Math.max(12, Math.floor(u * 4) / 4);
  const kbW = wide ? aw : u * 15.6;
  const kbX = (W - kbW) / 2, kbY = remoteKb ? Math.max(padTop, sa.top + 6) : padTop; // Remote: at the very top, below the status bar
  // Remote, upright: keys taller than wide if need be, so the keyboard takes the top half (5.8 rows of
  // height, plus gaps and the well's padding, which stay at the width's unit).
  const uh = remoteKb ? Math.min(u * 2.6, Math.max(u, (H * 0.5 - kbY - u * 0.74) / 5.8)) : u;
  const kbH = uh * 5.8 + u * (KB_UNITS - 5.8);
  const kb = $('#keyboard');
  kb.style.setProperty('--u', `${u}px`);
  if (uh !== u) kb.style.setProperty('--uh', `${uh}px`); else kb.style.removeProperty('--uh');
  Object.assign(kb.style, { left: `${kbX}px`, top: `${kbY}px`, width: `${kbW}px`, height: `${kbH}px` });
  deck.style.setProperty('--u', `${u}px`);

  // Trackpad: 80% of the keyboard's width (a MacBook's is ~60%, but this one is tiny), down to the bottom.
  const tpTop = kbY + kbH + u * 0.45;
  const tpH = Math.max(36, H - tpTop - padBot);
  const tpW = remoteKb ? aw : Math.min(aw, kbW * 0.806);
  const tp = $('#trackpad');
  const zone = $('#padzone');
  const zoneTop = kbY + kbH + 2;
  Object.assign(zone.style, { left: '0px', top: `${zoneTop}px`, width: `${W}px`, height: `${H - zoneTop}px` });
  Object.assign(tp.style, { left: `${(W - tpW) / 2}px`, top: `${tpTop - zoneTop}px`, width: `${tpW}px`, height: `${tpH}px` });
  hideSides(); // the keyboard's top row has them

  // Speaker grilles beside the keyboard when there's room.
  const room = kbX - padX * 0.5;
  for (const [id, x] of [['#speaker-l', padX * 0.5], ['#speaker-r', kbX + kbW + u * 0.35]]) {
    const sp = $(id);
    const on = room > u * 1.1;
    sp.classList.toggle('on', on);
    if (on) Object.assign(sp.style, { left: `${x}px`, top: `${kbY}px`, width: `${room - u * 0.35}px`, height: `${kbH}px` });
  }
}

function sendResizeIfNeeded() {
  if (!link.open || !cfg || typing() || isRemote()) return; // the iPhone keyboard isn't a new shape (closing it checks again)
  const box = screen.boxPixels();
  if (Math.abs(box[0] - lastBox[0]) > lastBox[0] * 0.06 || Math.abs(box[1] - lastBox[1]) > lastBox[1] * 0.06) {
    // A new shape (the phone rotated, or iOS still growing the viewport just after launch, see
    // app.css): reshape the Duo display to fill the screen instead of letterboxing it. Since iOS 27.2
    // an iPhone Duo's inner screen is 8% narrower sideways than upright, so even that counts.
    const reshaped = Math.abs(Math.log((box[0] / box[1]) / (lastBox[0] / lastBox[1]))) > 0.03;
    lastBox = box;
    if (settings.macDisplay === 'nano' && (performance.now() < 6000 || reshaped)) link.send({ t: 'nano', ...nanoRequest(), box });
    else link.send({ t: 'resize', box });
  }
}

window.addEventListener('resize', layout);
new ResizeObserver(() => layout()).observe(app); // iOS doesn't always fire 'resize' when the viewport grows
window.addEventListener('orientationchange', () => setTimeout(layout, 300));

let hingeTimer = 0;

function applyTheme() {
  document.documentElement.style.setProperty('--page-bg', settings.theme === 'silver' ? '#cdd0d3' : '#1b1c1e');
  app.classList.toggle('theme-silver', settings.theme === 'silver');
  app.classList.toggle('theme-spaceblack', settings.theme !== 'silver');
}

let prevLayout = settings.layout;
onSetting((k, v) => {
  if (k === 'theme') applyTheme();
  if (k === 'foldCloses') layout();
  if (k === 'screenTouch' || k === 'layout') { lidTouch.reset(); screenPad.reset(); }
  if (k === 'hinge' || k === 'hingePad' || k === 'hingeKb' || k === 'layout' || k === 'notch' || k === 'topEdge' || k === 'haptics' || k === 'keyboardSize') layout();
  // Into or out of Remote mode: the Mac switches what it does (sendMode); otherwise just a new shape.
  const modeChange = k === 'layout' && (v === 'remote' || prevLayout === 'remote');
  if (k === 'layout') {
    prevLayout = v;
    renderRemoteKeys();
    layout();
    if (modeChange) sendMode();
  }
  if ((k === 'hinge' || k === 'hingePad' || k === 'hingeKb' || k === 'topEdge' || (k === 'layout' && !modeChange)) && settings.macDisplay === 'nano' && !isRemote()) {
    // Reshape the Mac's Duo display to the new screen area once the slider settles.
    clearTimeout(hingeTimer);
    hingeTimer = setTimeout(() => {
      lastBox = screen.boxPixels();
      link.send({ t: 'nano', ...nanoRequest(), box: lastBox });
    }, 700);
  }
  if (k === 'mic') {
    micDenied = false;
    if (v && cfg?.mic && !cfg.mic.installed) {
      // Nothing on the Mac to hear it yet: say where to get it instead of turning on for nothing.
      setSetting('mic', false);
      sheet.update(sheetInfo());
      syncPocketDock();
      showBanner(micMissing(), 'warn', 8000);
      return;
    }
    v ? micOn() : micOff();
    syncPocketDock();
  }
  if (k === 'quality') link.send({ t: 'quality', q: v });
  if (k === 'video') link.send({ t: 'codec', c: codec() });
  if (k === 'video' || k === 'smooth') link.send({ t: 'fps', fps: maxFPS() });
  if (k === 'dictationEngine') refreshWhisper();
  if (k === 'clipSync') {
    link.send({ t: 'clip-sync', on: clipSync() });
    native?.call({ t: 'clip-watch', on: clipSync() }).catch(() => {});
  }
  if (k === 'macSound') { link.send({ t: 'sound', on: macSoundOn(), codec: soundCodec() }); if (!macSoundOn()) speaker.stop(); }
  if (k === 'stats') statsEl.hidden = !v;
  if (k === 'fnStandard') { syncPocketDock(); keyboard.renderFnRow(); }
  if (k === 'toolButtons') { renderToolKeys(); layout(); }
  if (k === 'padButtons' || k === 'pocketDock' || k === 'dockAlign' || k === 'dockCollapsed') { layout(); syncPocketDock(); }
  if ((k === 'macDisplay' || k === 'nanoSize') && !isRemote()) {
    screen.resetZoom();
    layout(); // the bezel changes with the mode, so measure again before telling the Mac
    lastBox = screen.boxPixels();
    link.send({ t: 'nano', ...nanoRequest(), box: lastBox });
    sheet.update(sheetInfo());
  }
});


// ───── Overlay & banner ─────
const authForm = overlay.querySelector('.field');
const authField = authForm.querySelector('input');
const authActs = overlay.querySelector('.acts');
let onAuthField = null;
let checkTimer = 0;

function setOverlay(state, msg = '', sub = '', retry = '') {
  hideInstall();
  clearTimeout(checkTimer);
  checkTimer = 0;
  overlay.className = state;
  if (state === 'hidden') setTimeout(settingsTip, 1500); // the Mac is showing: remind where settings are
  overlay.querySelector('.msg').textContent = msg;
  overlay.querySelector('.sub').textContent = sub;
  const b = overlay.querySelector('.retry');
  b.hidden = !retry;
  b.textContent = retry;
  overlay.querySelector('.match').hidden = true;
  authForm.hidden = true;
  authField.disabled = true;
  authField.value = '';
  onAuthField = null;
  authActs.replaceChildren();
  if (document.activeElement === authField) authField.blur();
  if (isRemote()) layout();
  syncPocketDock();
}

/** The pairing / unlock screens: a message, maybe a code to compare, a field, buttons. */
function showAuth(msg, sub = '', { field = null, buttons = [], match = '' } = {}) {
  setOverlay('auth', msg, sub);
  const m = overlay.querySelector('.match');
  m.hidden = !match;
  m.textContent = match;
  if (field) {
    authForm.hidden = false;
    authField.disabled = false;
    authField.value = '';
    authField.placeholder = field.placeholder || '';
    authField.inputMode = field.numeric ? 'numeric' : 'text';
    authField.maxLength = field.max || 12;
    authField.classList.toggle('secret', !!field.secret);
    authField.setAttribute('autocapitalize', field.numeric ? 'off' : 'characters');
    authForm.querySelector('button').textContent = field.go || 'OK';
    onAuthField = field.submit;
  }
  authActs.replaceChildren(...buttons.map((b) => {
    const el = document.createElement('button');
    el.type = 'button';
    el.className = b.primary ? 'act primary' : 'act';
    el.textContent = b.label;
    el.disabled = !!b.disabled;
    el.addEventListener('click', b.onClick);
    return el;
  }));
  // Straight into the field (from a tap, iOS shows its keyboard; the drawn one types into it too).
  if (field) authField.focus({ preventScroll: true });
}

/** The drawn keyboard while a PIN is asked for: its digits, delete and return go into the field, nothing
 *  to the Mac. (Mac key codes 0–9.) */
const DIGIT_KEYS = { 0x1D: '0', 0x12: '1', 0x13: '2', 0x14: '3', 0x15: '4', 0x17: '5', 0x16: '6', 0x1A: '7', 0x1C: '8', 0x19: '9' };
function typeIntoAuthField(code, down) {
  if (authForm.hidden || overlay.className !== 'auth') return false;
  if (!down) return true;
  if (DIGIT_KEYS[code] && authField.value.length < (authField.maxLength > 0 ? authField.maxLength : 12)) {
    authField.value += DIGIT_KEYS[code];
    authField.dispatchEvent(new Event('input'));
  } else if (code === 0x33) {
    authField.value = authField.value.slice(0, -1);
  } else if (code === 0x24) {
    authForm.requestSubmit();
  }
  return true;
}

function submitAuthField(v) {
  if (authForm.hidden || overlay.className !== 'auth' || !onAuthField) return;
  const cb = onAuthField;
  onAuthField = null;
  authField.value = '';
  authField.disabled = true;
  authForm.hidden = true;
  authField.blur();
  cb(v);
}

authForm.addEventListener('submit', (e) => {
  e.preventDefault();
  const v = authField.value.trim();
  if (v) submitAuthField(v);
});
// PINs go as soon as the 6th digit is in.
authField.addEventListener('input', () => {
  if (authField.inputMode === 'numeric' && authField.value.replace(/\D/g, '').length === 6) {
    submitAuthField(authField.value);
  }
});

// Two kinds of message: one that stays until it's dealt with (Accessibility is off, "Reconnecting…"), in its
// own row, and short ones (ms) that go by themselves, below it, without wiping it.
let bannerTimer = 0;
const alertEl = $('#alert');
function showBanner(text, level = 'info', ms = 0) {
  const el = ms ? banner : alertEl;
  if (ms) clearTimeout(bannerTimer);
  el.textContent = text;
  el.className = level;
  el.hidden = false;
  if (ms) bannerTimer = setTimeout(() => { banner.hidden = true; }, ms);
}
function hideBanner() { alertEl.hidden = true; }

overlay.querySelector('.retry').addEventListener('click', () => {
  fatal = null;
  setOverlay('booting', 'Connecting…');
  if (link.open && authed) sendHello(); // still connected (e.g. capture stopped): ask the Mac to start again
  else link.reconnectNow();
});

function macName() { return cfg?.mac?.name || macLabel || 'your Mac'; }

const isIOS = /iPhone|iPad|iPod/.test(navigator.userAgent);
/** Under "Tap to power on": the Mac's name, plus a nudge to install the full-screen app. */
function offSub() {
  return isIOS && !navigator.standalone
    ? `${macName()} · Tip: add it to your Home Screen for full screen`
    : macName();
}

function reveal() {
  if (fatal || !authed) return;
  setOverlay('hidden');
  if (settings.chime && !chimed) {
    chimed = true;
    sound.chime();
  }
}

function powerOn() {
  if (powered) return;
  powered = true;
  sound.unlock();
  if (fatal || !authed) return; // the pairing / unlock screen stays
  if (screen.gotFrame || remoteLive()) reveal();
  else setOverlay('booting', link.open ? `Starting ${macName()}…` : 'Looking for your Mac…');
}

screen.onFirstFrame = () => { if (powered) reveal(); macCursor.render(); };

// iOS only lets audio start from a touch *end*; unlock there too.
app.addEventListener('pointerup', () => {
  sound.unlock();
  // The microphone's audio too, for when a Mac app starts listening. If one already is and iOS
  // wouldn't start without a tap, this is that tap.
  if (settings.mic) {
    mic.unlock();
    if (micWanted && !mic.running && !micDenied) record();
  }
}, true);

// The first tap anywhere powers the Nano on (and unlocks audio on iOS); it isn't sent to the Mac.
app.addEventListener('pointerdown', (e) => {
  sound.unlock();
  if (!powered && !e.target.closest('#sheet, button, input')) {
    e.stopPropagation();
    e.preventDefault();
    powerOn();
  }
}, true);

// ───── Where Touch ID is ─────
// An iPhone Duo's Touch ID is in its side button. Native apps get a bar from iOS pointing at it;
// a web app doesn't, so while a passkey is asked for, a marker shows where to touch, turning with
// the phone. Apple's specs put the button on the right edge of the closed phone; on the inner
// screen that leaves two spots upright (iOS doesn't say which way up its 0° is): the first time,
// both are shown and you tap the right one. Spots are in the upright (0°) frame, 0…1 across, down.
const TOUCH_ID_SPOTS = { a: [0.345, 0], b: [0.655, 1] }; // checked on the phone: ~5 mm further in than first guessed
const COVER_SPOT = [1, 0.3]; // folded, on the cover screen: the right edge, near the top
const touchIdEl = document.createElement('div');
touchIdEl.id = 'touchid';
touchIdEl.hidden = true;
document.body.appendChild(touchIdEl);
let touchIdAsk = false, touchIdTimer = 0;

/** How far the phone is turned from upright: 0, 90 (counterclockwise), -90 or 180. */
function phoneTurn() {
  if (typeof window.orientation === 'number') return window.orientation;
  return (((window.screen.orientation?.angle || 0) + 180) % 360) - 180;
}

/** A spot in the upright frame, where it is on the screen now. */
function spotNow([u, v]) {
  switch (phoneTurn()) {
    case 90: return [v, 1 - u];   // the phone's top edge is on the left
    case -90: return [1 - v, u];  // … on the right
    case 180: return [1 - u, 1 - v];
    default: return [u, v];
  }
}

function placeTouchId() {
  const spots = foldedOpen ? { c: COVER_SPOT } : settings.touchId ? { [settings.touchId]: TOUCH_ID_SPOTS[settings.touchId] } : TOUCH_ID_SPOTS;
  const W = innerWidth, H = innerHeight;
  const edges = {};
  touchIdEl.replaceChildren(...Object.entries(spots).map(([k, s]) => {
    const [x, y] = spotNow(s);
    const edge = y <= 0 ? 'top' : y >= 1 ? 'bottom' : x <= 0 ? 'left' : 'right';
    edges[k] = edge;
    const m = document.createElement('div');
    m.className = `tid ${edge}`;
    m.innerHTML = `<i></i><span>${touchIdAsk ? 'Here?' : 'Touch ID'}</span>`;
    if (edge === 'top' || edge === 'bottom') m.style.left = `${Math.round(x * W)}px`;
    else m.style.top = `${Math.round(y * H)}px`;
    return m;
  }));
  if (touchIdAsk) {
    // The answer buttons sit in the middle: iOS keeps taps on the status bar strip for itself.
    const note = document.createElement('div');
    note.className = 'tid-note';
    note.innerHTML = '<p>Which marker is next to the Touch ID button?</p>';
    for (const [k, edge] of Object.entries(edges)) {
      const b = document.createElement('button');
      b.type = 'button';
      b.textContent = `The ${edge} one`;
      b.addEventListener('click', () => {
        setSetting('touchId', k);
        remoteLog('info', [`Touch ID marker: spot ${k}, the ${edge} one (turn ${phoneTurn()}°)`]);
        hideTouchId();
      });
      note.appendChild(b);
    }
    touchIdEl.appendChild(note);
  }
}

function showTouchId(ask) {
  if (!settings.seenDuo) return; // an iPhone Duo (other iPhones have Face ID)
  clearTimeout(touchIdTimer);
  touchIdAsk = ask;
  touchIdEl.classList.toggle('ask', ask);
  placeTouchId();
  touchIdEl.hidden = false;
  if (ask) touchIdTimer = setTimeout(hideTouchId, 60000);
}

function hideTouchId() {
  clearTimeout(touchIdTimer);
  touchIdEl.hidden = true;
  touchIdAsk = false;
}

/** While passkey `p` asks for Touch ID, mark where it is; then, the first time, ask which spot was right. */
function touchIdWhile(p) {
  if (native) return; // the iPhone app's Face ID / Touch ID prompt shows where the button is itself
  showTouchId(false);
  p.finally(() => (settings.touchId || foldedOpen ? hideTouchId() : showTouchId(true))).catch(() => {});
}
window.addEventListener('resize', () => { if (!touchIdEl.hidden) placeTouchId(); });
window.addEventListener('orientationchange', () => setTimeout(() => { if (!touchIdEl.hidden) placeTouchId(); }, 300));

// ───── Pairing ─────
let pairView = null;
function showPairing(note = '') {
  pairing = null;
  if (!pairCode) {
    setOverlay('pair');
    pairView ??= new PairView($('#pairview'), {
      scan: native ? scanPairCode : null,
      code: (v) => { pairCode = v; requestPair(); },
    });
    pairView.show(note);
    return;
  }
  if (isIOS && !navigator.standalone && !browserOK) {
    const useHere = () => { browserOK = true; showPairing(); };
    showAuth('Add it to your Home Screen', note || 'Then open MacPocket from your Home Screen to pair it — it runs full screen there.', {
      buttons: [{ label: 'Show me how', primary: true, onClick: () => showInstall({ useHere }) }, { label: `Pair in ${browserName} instead`, onClick: useHere }],
    });
    showInstall({ useHere });
    return;
  }
  showAuth(`Pair with ${macName()}`, note || 'You’ll confirm it on the Mac.', {
    buttons: [{ label: 'Pair this iPhone', primary: true, onClick: requestPair }],
  });
}

/** The iPhone app: scan the Mac's pairing QR code with the camera, here. */
function scanPairCode() {
  native.call({ t: 'scan-qr' }).then((text) => {
    if (!text) return;
    let code = '';
    try {
      const u = new URL(text);
      // Another Mac's QR code: add it and open it there (it pairs from the link).
      if (u.host && u.host !== location.host) return native.call({ t: 'mac-open', mac: text });
      code = u.searchParams.get('pair') || '';
    } catch { code = text; }
    code = code.replace(/[^0-9a-z]/gi, '').toUpperCase();
    if (code.length !== 8) return showPairing('That isn’t a MacPocket pairing code. Scan the one in Add iPhone… on your Mac.');
    pairCode = code;
    requestPair();
  }).catch(() => showPairing('Allow the camera for MacPocket in Settings, or type the code.'));
}

function requestPair() {
  powered = true;
  sound.unlock();
  if (!link.open) {
    wantPair = true;
    link.reconnectNow();
    showAuth('Connecting…');
    return;
  }
  link.send({ t: 'pair', code: pairCode, name: deviceName() });
  showAuth('Asking your Mac…');
}

function pairFailed(reason) {
  const notes = {
    'bad-code': 'That pairing code is out of date. Scan the QR code on your Mac again, or type the code shown there.',
    busy: 'Another device is pairing right now. Try again in a minute.',
    denied: 'Your Mac said no.',
    timeout: 'Nobody answered on the Mac. Try again.',
    'too-soon': 'One moment: your Mac is still showing the last request. Try again in a few seconds.',
  };
  if (reason === 'bad-code') pairCode = '';
  if (reason === 'no-unlock') return askPin('required');
  showPairing(notes[reason] || 'Pairing didn’t work. Try again.');
}

/** Allowed on the Mac: set up passkey (or a PIN) before the Mac saves this iPhone. */
function setUpUnlock() {
  if (canPasskey && window.isSecureContext) {
    link.send({ t: 'passkey-begin' });
    showAuth('Allowed', 'One moment…');
  } else {
    askPin('required', 'Choose a 6-digit PIN. You’ll enter it each time you open MacPocket.');
  }
}

function showFaceIDSetup(note = '') {
  if (!passkeyOpts) return askPin('required', 'A passkey can’t be used here. Choose a 6-digit PIN instead.');
  showAuth('Unlock with a passkey', note || `Each time you open MacPocket, your passkey unlocks ${macName()}.`, {
    buttons: [
      { label: 'Set Up Passkey', primary: true, onClick: () => {
        const p = createPasskey(passkeyOpts); // straight from the tap, or Safari won't show passkey
        showAuth('Passkey…');
        touchIdWhile(p);
        p.then((r) => link.send({ t: 'passkey-register', ...r }))
          .catch((e) => {
            console.warn('passkey setup failed:', e?.name, e?.message);
            showFaceIDSetup(e?.name === 'NotAllowedError' ? 'Canceled. Try again, or use a PIN instead.' : `That didn’t work (${e?.name || 'error'}).`);
          });
      } },
      { label: 'Use a PIN instead', onClick: () => askPin('required') },
    ],
  });
}

let pinFirst = '';
/** mode: 'required' (only unlock method) | 'backup' (after passkey) | 'change' (from settings). */
function askPin(mode, note = '') {
  pinFirst = '';
  const title = mode === 'backup' ? 'Choose a backup PIN' : mode === 'change' ? 'Choose a new PIN' : 'Choose a PIN';
  const sub = note || (mode === 'backup' ? 'For when the passkey isn’t available. 6 digits.' : '6 digits. You’ll need it to unlock MacPocket.');
  const buttons = mode === 'backup' ? [{ label: 'Skip', onClick: finishPairing }]
    : mode === 'change' ? [{ label: 'Cancel', onClick: () => { setOverlay('hidden'); reveal(); } }] : [];
  showAuth(title, sub, { field: pinField('Next', (v) => pinEntered(v, mode)), buttons });
}

function pinField(go, submit) {
  return { numeric: true, secret: true, max: 6, placeholder: '6 digits', go, submit };
}

function weakPin(p) {
  return /^(\d)\1{5}$/.test(p) || '0123456789'.includes(p) || '9876543210'.includes(p);
}

function pinEntered(v, mode) {
  const pin = v.replace(/\D/g, '');
  if (pin.length !== 6) return askPin(mode, 'Use exactly 6 digits.');
  if (!pinFirst) {
    if (weakPin(pin)) return askPin(mode, 'That one is too easy to guess. Pick another.');
    pinFirst = pin;
    showAuth('Enter it again', '', { field: pinField(mode === 'change' ? 'Save' : 'Next', (v2) => pinEntered(v2, mode)) });
    return;
  }
  if (pin !== pinFirst) return askPin(mode, 'The two PINs didn’t match. Try again.');
  pinFirst = '';
  link.send({ t: 'pin-set', pin });
  showAuth('Saving…');
}

function finishPairing() {
  link.send({ t: 'pair-finish' });
  showAuth('Finishing…');
}

// ───── Unlocking ─────
let unlockNote = '';

function fmtWait(s) {
  return s >= 5400 ? `${Math.round(s / 3600)} hours` : s >= 90 ? `${Math.round(s / 60)} minutes` : `${s} seconds`;
}

function showUnlock(note = unlockNote) {
  unlockNote = '';
  const n = need;
  if (!n) return;
  const face = n.passkey && canPasskey;
  // The iPhone app needs no tap before Face ID: ask straight away (once: after a cancel, the buttons).
  if (native && face && !autoFaceDone && !note && !document.hidden) {
    autoFaceDone = true;
    return faceIdUnlock();
  }
  const buttons = [];
  if (face) buttons.push({ label: 'Unlock with Passkey', primary: true, onClick: faceIdUnlock });
  // A paused PIN can't be tried: the button says for how long, and comes back by itself.
  const paused = n.pin && n.pinWait > 0;
  clearTimeout(pinTimer);
  if (paused) {
    pinTimer = setTimeout(() => {
      if (need !== n || overlay.className !== 'auth') return;
      n.pinWait = Math.max(0, n.pinWait - 30);
      showUnlock(unlockNote || ' ');
    }, 30000);
  }
  if (n.pin) buttons.push({ label: paused ? `PIN paused · ${fmtWait(n.pinWait)}` : face ? 'Use PIN' : 'Enter PIN', primary: !face && !paused, disabled: paused, onClick: () => askUnlockPin() });
  if (!buttons.length) {
    showAuth('Can’t unlock here', 'This iPhone’s passkey was set up for another address of the Mac, and it has no PIN. Pair it again.', {
      buttons: [{ label: 'Pair Again', primary: true, onClick: () => { unpairLocally(); showPairing(); } }],
    });
    return;
  }
  if (paused && !note.trim()) note = face ? 'Too many wrong PINs. Use your passkey, or wait.' : 'Too many wrong PINs. Try again when the pause is over.';
  showAuth(`Unlock ${macName()}`, note.trim(), { buttons });
}
let pinTimer = 0;

function faceIdUnlock() {
  const p = getAssertion({ challenge: need.challenge, rpId: need.rpId, cred: need.cred }); // straight from the tap
  powered = true;
  sound.unlock();
  showAuth('Passkey…');
  touchIdWhile(p);
  p.then((r) => link.send({ t: 'auth-passkey', ...r }))
    .catch((e) => {
      console.warn('passkey unlock failed:', e?.name, e?.message);
      showUnlock(e?.name === 'NotAllowedError' ? '' : `The passkey didn’t work (${e?.name || 'error'}).`);
    });
}

function askUnlockPin(note = '') {
  if (authed) { reveal(); return; }
  powered = true;
  sound.unlock();
  const face = need?.passkey && canPasskey;
  showAuth('Enter your PIN', note, {
    field: pinField('Unlock', (v) => {
      if (authed) { reveal(); return; }
      if (!link.send({ t: 'auth-pin', pin: v.replace(/\D/g, '') })) {
        showAuth('Connecting…');
        link.reconnectNow();
        return;
      }
      showAuth('Checking…');
      checkTimer = setTimeout(() => {
        if (overlay.className !== 'auth') return;
        if (authed) reveal();
        else showUnlock('Didn’t hear back from your Mac. Try again.');
      }, 6000);
    }),
    buttons: face ? [{ label: 'Use Passkey', onClick: faceIdUnlock }] : [],
  });
}

function authFailed(m) {
  switch (m.reason) {
    case 'unknown-device':
      unpairLocally();
      showPairing(`${macName()} doesn’t know this iPhone any more. Pair it again.`);
      break;
    case 'passkey':
      unlockNote = 'The passkey didn’t match. Try again.'; // a fresh challenge follows
      break;
    case 'pin':
      askUnlockPin(m.left > 0 ? `Wrong PIN. ${m.left} ${m.left === 1 ? 'try' : 'tries'} left before a pause.`
        : `Wrong PIN. The PIN is paused for ${fmtWait(m.wait)}.`);
      break;
    case 'pin-locked':
      showUnlock(`Too many wrong PINs: paused for ${fmtWait(m.wait)}.`);
      break;
    case 'off':
      connectionsOff();
      break;
  }
}

function connectionsOff() {
  showAuth('Connections are off', `Turn on “Allow iPhone connections” in MacPocket on ${macName()}.`, {
    buttons: [{ label: 'Try again', primary: true, onClick: () => { showAuth('Connecting…'); link.reconnectNow(); } }],
  });
}

function unpairLocally() {
  forgetDevice();
  device = null;
  ticket = '';
  authed = false;
  need = null;
}

/** The link just opened: prove who we are, or offer to pair. */
function startAuth() {
  authed = false;
  if (device) {
    link.send({ t: 'auth', dev: device.dev, tok: device.tok, ticket: ticket || undefined });
    if (overlay.className !== 'hidden') setOverlay('booting', 'Connecting…');
  } else if (wantPair) {
    wantPair = false;
    requestPair();
  } else {
    showPairing();
  }
}

/** The Mac keeps a copy of these settings, so they survive adding the Home Screen app again. */
let prefsTimer = 0;
function backUpPrefs() {
  clearTimeout(prefsTimer);
  prefsTimer = setTimeout(() => { if (authed) link.send({ t: 'prefs', v: settings }); }, 800);
}
onSetting(backUpPrefs);
let prefsRestored = false;

function onAuthed(m) {
  if (freshInstall && !prefsRestored && m.prefs && typeof m.prefs === 'object') {
    for (const [k, v] of Object.entries(upgrade({ ...m.prefs }))) if (k in DEFAULTS && typeof v === typeof DEFAULTS[k] || k === 'hinge' || k === 'hingePad' || k === 'hingeKb') setSetting(k, v);
  }
  prefsRestored = true;
  authed = true;
  backUpPrefs();
  need = null;
  pairing = null;
  setTicket(m.ticket);
  updateAwake();
  if (device && m.device) {
    Object.assign(device, { name: m.device.name, passkey: m.device.passkey, pin: m.device.pin, mac: macLabel });
    saveDevice(device);
  }
  if (pairCode && location.search) history.replaceState(null, '', location.pathname); // the code isn't needed any more
  for (const q of logQueue.splice(0)) link.send(q);
  logDictation();
  // The Duo display takes its shape from the hello, so give iOS a moment after launch to settle the viewport.
  clearTimeout(helloTimer);
  helloTimer = setTimeout(() => {
    if (!link.open || !authed) return;
    sendHello();
    const r = (sel) => Math.round(document.querySelector(sel).getBoundingClientRect().bottom);
    const sa = safeArea();
    remoteLog('info', [`layout: inner ${innerWidth}×${innerHeight} screen ${window.screen.width}×${window.screen.height} app ${app.clientHeight} ` +
      `vv ${Math.round(visualViewport?.height || 0)} sat ${sa.top} sab ${sa.bottom} ` +
      `deck→${r('#deck')} trackpad→${r('#trackpad')}`]);
    remoteLog('info', [`hello from page ${PAGE_BUILD} on ${navigator.platform} ${innerWidth}×${innerHeight}@${devicePixelRatio}x ` +
      `${navigator.standalone ? 'home-screen app' : 'browser'} · ${navigator.userAgent.replace(/^Mozilla\/5.0 /, '')}`]);
  }, Math.max(0, 800 - performance.now()));
  if (fatal) return;
  if ((screen.gotFrame || remoteLive()) && powered) reveal();
  else if (powered) setOverlay('booting', `Starting ${macName()}…`);
  else setOverlay('off', 'Tap to power on', offSub());
}

// ───── Connection ─────
let helloTimer = 0;
let stuckTimer = 0;

/** Keep this iPhone's screen on while it shows the Mac (unlocked, connected, open, in front); otherwise it
 *  locks by itself as usual: at the unlock screen, folded shut, or when another device took over. */
let awakeOn = false, wakeLock = null, pairWaiting = false;
function updateAwake() {
  // (Also while the Mac is asked to Allow a pairing: you walk over to it.)
  const on = !!link?.open && (authed || pairWaiting) && !lidClosed && !document.hidden;
  if (on === awakeOn) return;
  awakeOn = on;
  native?.call({ t: 'awake', on }).catch(() => {});
  // In Safari (no app): the Screen Wake Lock API, where there is one.
  if (!native && navigator.wakeLock) {
    if (on) navigator.wakeLock.request('screen').then((l) => { wakeLock = l; }).catch(() => {});
    else { wakeLock?.release().catch(() => {}); wakeLock = null; }
  }
}
let lastProbe = '';
link = new Link({
  onState(state, code) {
    app.classList.toggle('connecting', state === 'connecting');
    app.classList.toggle('live', state === 'open');
    if (state === 'open') {
      tsPath = null; // a new connection: the Mac tells us again
      // A local connection means this iPhone trusts the Mac's certificate: local mode is set up.
      if (link.route === 'local' && !localTrusted) {
        localTrusted = true;
        try { localStorage.setItem(LOCAL_OK_KEY, '1'); } catch {}
      }
      if (sheet.isOpen) sheet.update(sheetInfo());
      failures = 0;
      everConnected = true;
      clearTimeout(stuckTimer);
      hideBanner();
      warnExpiry();
      return;
    }
    if (state === 'kicked') {
      authed = false;
      updateAwake();
      fatal = 'kicked';
      setOverlay('error', 'Connected somewhere else', `${macName()} is now being used from another tab or device.`, 'Use here');
      return;
    }
    if (state === 'closed') {
      failures++;
      native?.call({ t: 'clip-watch', on: false }).catch(() => {});
      findMacNearby();
      authed = false;
      updateAwake();
      keyboard.releaseAll();
      trackpad.reset();
      lidTouch.reset();
      screenPad.reset();
      if (code === 4002) {
        setTicket('');
        showAuth('Disconnected', 'After 30 minutes without use. Unlock again to carry on.', {
          buttons: [{ label: 'Reconnect', primary: true, onClick: () => { showAuth('Connecting…'); link.reconnectNow(); } }],
        });
        return;
      }
      if (code === 4003) {
        unpairLocally();
        showPairing('This iPhone was removed on the Mac. Pair it again to use it.');
        return;
      }
      if (code === 4004) return connectionsOff();
      if (fatal) return;
      if (screen.gotFrame && overlay.className === 'hidden' && !isRemote()) {
        showBanner('Reconnecting…');
        // Still nothing after a while (the Mac went to sleep, lost its network, or Duo Mac quit): say so, instead
        // of a frozen picture. Retrying carries on underneath; the picture comes back by itself.
        clearTimeout(stuckTimer);
        stuckTimer = setTimeout(() => {
          if (link.open || fatal || lidClosed || document.hidden) return;
          hideBanner();
          setOverlay('error', `Can’t reach ${macName()}`, 'Is it awake, with MacPocket running? Away from its network, is Tailscale connected?', 'Try again');
        }, 8000);
      } else setOverlay('booting', 'Looking for your Mac…', failures > 2 ? 'Is MacPocket open on the Mac, and is Tailscale connected on this iPhone?' : '');
    }
  },
  /** Moving a Tailscale session to the local route signs in with the reconnect ticket. */
  authMessage() {
    return authed && device && ticket ? { t: 'auth', dev: device.dev, tok: device.tok, ticket } : null;
  },
  onProbe(what) {
    if (what !== lastProbe) remoteLog('info', [`local route: ${what}`]);
    lastProbe = what;
  },
  onOpen() {
    // A fresh connection: earlier problems (permission, capture stopped) are re-reported by the Mac if still there.
    if (fatal === 'permission' || fatal === 'kicked') fatal = null;
    // The Mac says 'welcome' (with its name) first; authentication starts from there.
  },
  onMessage(m) {
    switch (m.t) {
      case 'hit':
        hitResult(m);
        break;
      case 'welcome':
        macLabel = m.mac || '';
        if (checkVersion(m.build)) break; // a newer page: it reloads in a moment
        passkeyReady.then(startAuth);
        break;
      case 'auth-need':
        need = m;
        passkeyReady.then(() => showUnlock());
        break;
      case 'auth-fail':
        authFailed(m);
        break;
      case 'authed':
        onAuthed(m);
        break;
      case 'pair-wait':
        pairWaiting = true;
        updateAwake();
        showAuth('Check your Mac', `Click Allow in the MacPocket window on ${macName()}. It shows the same code:`, { match: m.match });
        break;
      case 'pair-fail':
        pairWaiting = false;
        updateAwake();
        pairFailed(m.reason);
        break;
      case 'pair-approved':
        pairWaiting = false;
        pairing = { passkey: false };
        setUpUnlock();
        break;
      case 'passkey-options':
        passkeyOpts = m.unavailable ? null : m;
        showFaceIDSetup();
        break;
      case 'passkey-ok':
        if (pairing) pairing.passkey = true;
        askPin('backup');
        break;
      case 'passkey-fail':
        link.send({ t: 'passkey-begin' }); // a fresh challenge, then try again
        break;
      case 'pin-ok':
        if (pairing) finishPairing();
        else { reveal(); showBanner('New PIN saved.', 'info', 3000); }
        break;
      case 'pin-fail':
        askPin(pairing ? (pairing.passkey ? 'backup' : 'required') : 'change', 'That PIN can’t be used. Choose 6 digits.');
        break;
      case 'app':
        setMacApp(m.app);
        break;
      case 'keymap': // the Mac's keyboard language changed
        keyboard.setLayout({ iso: m.keyboard?.iso, labels: m.keyboard?.labels });
        if (m.name) showBanner(`⌨︎ ${m.name}`, 'info', 1500);
        break;
      case 'shot-done':
        showBanner(m.ok ? 'Screenshot on the clipboard' : 'The screenshot didn’t work', m.ok ? 'info' : 'error', 2500);
        break;
      case 'clip': // copied on the Mac
        if (clipSync()) native.call({ t: 'clip-set', text: m.text, img: m.img }).catch(() => {});
        break;
      case 'paired':
        device = { dev: m.dev, tok: m.tok, mac: macLabel };
        saveDevice(device);
        break;
      case 'revoked':
        unpairLocally();
        break;
      case 'config':
        cfg = m;
        speaker.setMacName(m.mac?.name);
        if (m.mac?.name) tellAppAboutMac(m.mac);
        if (m.local?.hosts) {
          link.setLocal(m.local);
          try { localStorage.setItem(LOCAL_KEY, JSON.stringify(link.local)); } catch {}
        }
        screen.setDisplay(m.display);
        keyboard.setLayout({ iso: m.keyboard?.iso, labels: m.keyboard?.labels });
        setMacApp(m.app);
        layout();
        sheet.update(sheetInfo());
        if (m.perms && !m.perms.input) showBanner('Keyboard and trackpad are off: allow Accessibility for MacPocket on the Mac.', 'error');
        if (powered && remoteLive() && !fatal) reveal(); // Remote mode: no picture to wait for
        else if (powered && !screen.gotFrame && !fatal) setOverlay('booting', `Starting ${macName()}…`);
        if (!powered && !fatal) setOverlay('off', 'Tap to power on', offSub());
        break;
      case 'path':
        tsPath = { direct: !!m.direct, ipv6: !!m.ipv6, relay: m.relay || '' };
        if (sheet.isOpen) sheet.update(sheetInfo());
        break;
      case 'perms':
        if (m.input) hideBanner();
        else showBanner('Keyboard and trackpad are off: allow Accessibility for MacPocket on the Mac.', 'error');
        if (cfg) cfg.perms = { screen: m.screen, input: m.input };
        break;
      case 'mic':
        if (cfg) cfg.mic = { installed: m.installed, update: m.update };
        if (m.status) { // just installed on the Mac
          sheet.update(sheetInfo());
          syncPocketDock();
          if (m.installed) showBanner('The MacPocket Microphone is ready. Tap the mic button to enable automatic forwarding.', 'info', 5000);
          break;
        }
        remoteLog('info', [`mic: the Mac says on=${m.on} installed=${m.installed}`]);
        if (!m.on) {
          micWanted = false;
          mic.stop();
          setSetting('mic', false);
          sheet.update(sheetInfo());
          syncPocketDock();
          showBanner(m.installed ? 'The Mac couldn’t use the iPhone microphone.' : micMissing(), 'warn', 8000);
        } else {
          syncPocketDock();
        }
        break;
      case 'mic-listen':
        // A Mac app started (or stopped) listening to the MacPocket Microphone.
        micWanted = !!m.on && settings.mic;
        clearTimeout(micIdle);
        if (micWanted) record();
        else micIdle = setTimeout(() => { if (!micWanted) mic.stop(); }, 3000); // dictation often stops and restarts
        syncPocketDock();
        break;
      case 'notice':
        if (m.level === 'error' && (m.code === 'screen-permission' || m.code === 'capture' || m.code === 'lid-closed')) {
          fatal = 'permission';
          setOverlay('error', m.code === 'capture' ? 'Screen sharing stopped' : m.code === 'lid-closed' ? 'The Mac’s screen is off' : 'One more step on the Mac', m.msg, 'Try again');
        } else if (m.code !== 'idle') {
          showBanner(m.msg, m.level === 'error' ? 'error' : 'info', m.level === 'info' ? 4000 : 0);
        }
        break;
      case 'p': // where the Mac's pointer really is
        macCursor.server(m);
        break;
      case 'cursor': // what it looks like
        macCursor.setShape(m);
        break;
      case 'stats':
        serverStats = m;
        break;
    }
  },
  onFrame(buf) {
    { const t = new Uint8Array(buf, 0, 1)[0]; if (t === 2 || t === 6) { speaker.push(buf); return; } } // the Mac's sound: plain (2) or Opus (6)
    screen.enqueue(buf).then((id) => {
      if (id == null) return; // the video's description, not a frame
      link.send({ t: 'ack', f: id });
      if (powered && overlay.className !== 'hidden' && overlay.className !== 'auth') {
        if (fatal === 'permission') fatal = null; // frames again: the problem is gone
        reveal();
      }
    });
  },
});

function nanoRequest() {
  // chosen: it's off unless turned on here (older pages asked for it by themselves, and the Mac ignores those)
  return { on: settings.macDisplay === 'nano' && !isRemote(), chosen: true, size: settings.nanoSize };
}

function sendHello() {
  lastBox = screen.boxPixels();
  link.send({ t: 'hello', v: 1, box: lastBox, q: settings.quality, standalone: !!navigator.standalone, nano: nanoRequest(), remote: isRemote(), sound: macSoundOn(), soundCodec: soundCodec(), codec: codec(), hevc: hevc(), fps: maxFPS(), clip: clipSync() });
  native?.call({ t: 'clip-watch', on: clipSync() }).catch(() => {});
  if (settings.mic) link.send({ t: 'mic', on: true });
}

// ───── H.264 video: much less data than JPEG tiles when a lot changes (if the phone can decode it) ─────
let videoOK = false;
const codec = () => ((videoOK || native?.video) && settings.video ? 'h264' : 'jpeg');
/** The iPhone app decodes HEVC in hardware: a third less data than H.264 for the same picture. */
const hevc = () => !!native?.video && !!native?.hevc && settings.video;
/** The Mac's sound as Opus (an eighth of the data) when this phone decodes it. */
let opusOK = false;
const soundCodec = () => (opusOK ? 'opus' : 'pcm');
opusSupported.then((ok) => {
  opusOK = ok;
  remoteLog('info', [`sound: Opus decoding ${ok ? 'available' : 'not available'}`]);
  if (ok && link.open && authed && settings.macSound) link.send({ t: 'sound', on: true, codec: soundCodec() });
});
/** Frames a second to ask for: 120 in the iPhone app on a ProMotion screen (it shows video natively). */
/** Shared clipboard: only the iPhone app can read and set the iPhone's clipboard by itself. */
const clipSync = () => !!native && !!settings.clipSync;
// The iPhone app hands over what was copied in another app; true only if it went to the Mac (else the app
// keeps it and tries again once connected).
window.duoClipboard = (m) => {
  if (!link.open || !authed) return false;
  link.send({ t: 'clip', ...m });
  return true;
};
// The iPhone app's frame rate: 60 in Low Power Mode or when it's hot, else the screen's (120 on ProMotion).
let appFPS = native?.maxFPS || 60;
window.duoFPS = (n) => {
  appFPS = n || 60;
  if (link.open && authed) link.send({ t: 'fps', fps: maxFPS() });
};
const maxFPS = () => (native?.video && settings.smooth && settings.video ? Math.min(120, appFPS) : 60);
Screen.videoSupported().then((ok) => {
  videoOK = ok;
  remoteLog('info', [`video: H.264 decoding ${ok ? 'available' : 'not available'}`]);
  if (ok && settings.video && link.open) link.send({ t: 'codec', c: codec() });
});
let keyAsked = 0;
screen.onNeedKey = () => {
  if (performance.now() - keyAsked < 500) return;
  keyAsked = performance.now();
  link.send({ t: 'key' });
};

// ───── The Mac's sound, on the iPhone ─────
const speaker = new Speaker();

// ───── The iPhone's microphone, for the Mac ─────
const mic = new Mic((buf) => link.sendBinary(buf), {
  onState({ running, starting }) {
    micStarting = !!starting;
    syncPocketDock();
    if (sheet.isOpen) sheet.update(sheetInfo());
  },
  onLevel(lvl) {
    pocketDock.setLevel(lvl);
    syncNativePocket(true);
  },
});
micRef = mic;
let micDenied = false;
let micWanted = false; // a Mac app is listening
let micIdle = 0;
const micMissing = () => cfg?.mic?.update
  ? 'Update the MacPocket Microphone on your Mac first: menu bar › Settings… › General › Update….'
  : 'Install the MacPocket Microphone on your Mac first: menu bar › Settings… › General › Install….';
/** The setting turned on (a tap): the Mac makes the MacPocket Microphone its input; the iPhone records
 *  automatically once a Mac app listens to it. */
function micOn() {
  mic.unlock();
  link.send({ t: 'mic', on: true });
  syncPocketDock();
}
function micOff() {
  micWanted = false;
  mic.stop();
  link.send({ t: 'mic', on: false });
  syncPocketDock();
}
async function record() {
  if (document.hidden || mic.running) return;
  remoteLog('info', ['mic: a Mac app is listening, recording']);
  if (await mic.start()) {
    if (!micWanted) mic.stop(); // it stopped listening meanwhile
    else {
      remoteLog('info', [`mic: recording at ${mic.ctx?.sampleRate} Hz (${mic.describe()})`]);
      // No audio coming out: say why, and give the audio a nudge (iOS can leave it interrupted).
      setTimeout(() => {
        if (!mic.running || mic.chunks) return;
        remoteLog('warn', [`mic: no audio yet (${mic.describe()})`]);
        mic.ctx?.resume().catch(() => {});
        setTimeout(() => { if (mic.running) remoteLog('info', [`mic: after a nudge, ${mic.describe()}`]); }, 2000);
      }, 1500);
    }
    return;
  }
  remoteLog('warn', [`mic: couldn't start: ${mic.error}`]);
  if (mic.error === 'NotAllowedError') {
    micDenied = true; // don't ask again on every tap; flipping the setting retries
    showBanner('Microphone access was denied. Allow it for this app in iPhone Settings, then turn it on again.', 'warn', 7000);
  } else {
    // iOS wants a tap before it starts audio: the next one starts it (see pointerup).
    showBanner('The Mac wants your microphone: tap the screen to start it.', 'info', 6000);
  }
}

// ───── iPhone keyboard (dictation, emoji, accents) ─────
const iosInput = $('#ios-input');
const iosBar = $('#ios-bar');
function typing() { return document.activeElement === iosInput; }

/** A key from the iPhone's own keyboard, with ⌘ ⌃ ⌥ ⇧ held on the drawn keyboard or the ⌘ button. */
function tapKey(code, mod = 0) {
  mod |= keyboard.mask();
  keyboard.markUsed();
  sendNow({ t: 'k', c: code, d: 1, mod });
  link.send({ t: 'k', c: code, d: 0, mod });
  keyboard.consumeLatched();
}

/** Text from the iPhone's keyboard. With a modifier held (the ⌘ button, or ⌘ ⌃ ⌥ on the drawn keyboard) it
 *  goes as key presses, so ⌘ then Space opens Spotlight or Raycast, ⌘ then C copies; otherwise as text. */
function typeFromIOS(s) {
  const mods = keyboard.mask() & (MOD.command | MOD.control | MOD.option);
  if (!mods) return sendNow({ t: 'txt', s });
  for (const ch of s) {
    const k = keyboard.codeFor(ch);
    if (k) tapKey(k.code, k.shift ? MOD.shift : 0);
    else sendNow({ t: 'txt', s: ch });
  }
}

function resetIOSInput() {
  iosInput.value = ' ';
  try { iosInput.setSelectionRange(1, 1); } catch {}
}

function openIOSKeyboard() {
  resetIOSInput();
  iosInput.style.pointerEvents = 'auto';
  iosInput.focus({ preventScroll: true });
  kbOpened = performance.now();
  kbLogged = false;
  kbShape = { w: innerWidth, h: innerHeight };
  fitAboveKeyboard(kbCover[shapeKey()]); // as tall as last time: the screen shrinks while it slides in
  syncPocketDock();
  clearTimeout(kbTimer);
  kbTimer = setTimeout(fitAboveKeyboard, 1100); // settled (or no keyboard came: a hardware one)
}

function closeIOSKeyboard() {
  iosInput.blur();
}

iosInput.addEventListener('blur', () => {
  iosBar.hidden = true;
  iosInput.style.pointerEvents = 'none';
  clearTimeout(kbTimer);
  screen.setFit(null);
  placeIOSBar();
  syncPocketDock();
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(sendResizeIfNeeded, 350); // the phone may have turned meanwhile
});

// ───── The screen above the iPhone keyboard ─────
// iOS slides its keyboard over the page without making the page smaller (only the visual viewport
// shrinks), so it hid the bottom of the Mac's screen, often where you type (a chat box, Terminal).
// While it's up, the whole screen is shown, smaller, in the part still visible. The Mac's display
// keeps its shape: only the picture shrinks.
const vv = window.visualViewport;
const KB_KEY = 'nano.kbCover.v1';
let kbCover = {}; // what the keyboard hid last time, per page size: { top, bottom } px
try { kbCover = JSON.parse(localStorage.getItem(KB_KEY) || '{}') || {}; } catch {}
let kbOpened = 0, kbTimer = 0, kbLogged = false, kbShape = { w: 0, h: 0 };
const shapeKey = () => `${app.clientWidth}x${app.clientHeight}`;

/** Fits the screen into what the keyboard leaves visible: measured, or `guess` ({ top, bottom } hidden). */
function fitAboveKeyboard(guess) {
  if (!typing()) { screen.setFit(null); placeIOSBar(); return; }
  const H = app.clientHeight;
  let hid = guess;
  if (!hid) {
    if (!vv) return;
    hid = { top: Math.max(0, vv.offsetTop), bottom: Math.max(0, H - vv.offsetTop - vv.height) };
    if (hid.bottom < 40 && performance.now() - kbOpened < 1000) return; // it may still be on its way
    if (hid.bottom >= 40) {
      kbCover[shapeKey()] = hid;
      try { localStorage.setItem(KB_KEY, JSON.stringify(kbCover)); } catch {}
    }
  }
  const a = screen.area.getBoundingClientRect();
  const top = Math.max(a.top, hid.top), bottom = Math.min(a.bottom, H - hid.bottom);
  const covered = a.bottom - bottom > Math.max(12, a.height * 0.04) || top - a.top > 4;
  screen.setFit(covered ? { x: 0, y: top - a.top, w: a.width, h: Math.max(60, bottom - top) } : null);
  placeIOSBar();
  if (!guess && !kbLogged && performance.now() - kbOpened > 1000) {
    kbLogged = true;
    remoteLog('info', [`iPhone keyboard: page ${app.clientWidth}×${H} window ${innerWidth}×${innerHeight} ` +
      `visible ${Math.round(vv.width)}×${Math.round(vv.height)} from ${Math.round(vv.offsetTop)} → ` +
      `screen ${Math.round(screen.rect.w)}×${Math.round(screen.rect.h)}${covered ? '' : ' (not covered)'}`]);
  }
}
vv?.addEventListener('resize', () => { if (typing()) fitAboveKeyboard(); });
vv?.addEventListener('scroll', () => { if (typing()) fitAboveKeyboard(); });

/** Black space beside or above the picture while the iPhone keyboard is up, in px (the most on one side). */
function blackAroundScreen() {
  const f = screen.fit;
  if (!f) return 0;
  const r = screen.rect, a = screen.area;
  return Math.max(r.x, a.clientWidth - (r.x + r.w), r.y - f.y);
}
/** Tapping that black space puts the keyboard away. Only when there's none (a hardware keyboard,
 *  nothing covered) is the "Typing with the iPhone keyboard · Done" bar shown instead. */
function placeIOSBar() {
  iosBar.hidden = !typing() || blackAroundScreen() >= 40;
  if (iosBar.hidden) return;
  iosBar.classList.remove('side');
  iosBar.style.width = iosBar.style.left = iosBar.style.top = '';
}
$('#screen-area').addEventListener('pointerdown', (e) => {
  if (!typing() || !screen.fit || e.target.closest('button')) return;
  const a = screen.area.getBoundingClientRect(), r = screen.rect;
  const x = e.clientX - a.left, y = e.clientY - a.top;
  if (x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h) return; // on the picture: a normal touch
  e.stopImmediatePropagation();
  e.preventDefault();
  closeIOSKeyboard();
}, true);
iosInput.addEventListener('beforeinput', (e) => {
  const t = e.inputType || '';
  if (t === 'insertText' || t === 'insertReplacementText' || t === 'insertFromPaste' || t === 'insertFromDictation') {
    const s = e.data ?? e.dataTransfer?.getData('text/plain') ?? '';
    if (s) typeFromIOS(s);
    e.preventDefault();
  } else if (t === 'insertLineBreak' || t === 'insertParagraph') {
    tapKey(0x24);
    e.preventDefault();
  } else if (t === 'deleteContentBackward') {
    tapKey(0x33);
    e.preventDefault();
  } else if (t === 'deleteWordBackward') {
    tapKey(0x33, MOD.option);
    e.preventDefault();
  } else if (t === 'deleteContentForward') {
    tapKey(0x75);
    e.preventDefault();
  }
});
iosInput.addEventListener('compositionend', (e) => {
  if (e.data) sendNow({ t: 'txt', s: e.data });
  resetIOSInput();
});
iosInput.addEventListener('input', (e) => {
  if (!e.isComposing) resetIOSInput();
});
iosInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.isComposing && e.keyCode !== 229) {
    tapKey(0x24);
    e.preventDefault();
  }
});
$('#ios-done').addEventListener('click', closeIOSKeyboard);

// ───── Hardware keyboard (Bluetooth keyboard on the iPhone, or a desktop browser) ─────
// Physical key position (KeyboardEvent.code) → Mac virtual keycode, so the Mac's own layout applies.
const HW = {
  KeyA: 0x00, KeyS: 0x01, KeyD: 0x02, KeyF: 0x03, KeyH: 0x04, KeyG: 0x05, KeyZ: 0x06, KeyX: 0x07, KeyC: 0x08,
  KeyV: 0x09, IntlBackslash: 0x0A, KeyB: 0x0B, KeyQ: 0x0C, KeyW: 0x0D, KeyE: 0x0E, KeyR: 0x0F, KeyY: 0x10,
  KeyT: 0x11, Digit1: 0x12, Digit2: 0x13, Digit3: 0x14, Digit4: 0x15, Digit6: 0x16, Digit5: 0x17, Equal: 0x18,
  Digit9: 0x19, Digit7: 0x1A, Minus: 0x1B, Digit8: 0x1C, Digit0: 0x1D, BracketRight: 0x1E, KeyO: 0x1F, KeyU: 0x20,
  BracketLeft: 0x21, KeyI: 0x22, KeyP: 0x23, Enter: 0x24, KeyL: 0x25, KeyJ: 0x26, Quote: 0x27, KeyK: 0x28,
  Semicolon: 0x29, Backslash: 0x2A, Comma: 0x2B, Slash: 0x2C, KeyN: 0x2D, KeyM: 0x2E, Period: 0x2F, Tab: 0x30,
  Space: 0x31, Backquote: 0x32, Backspace: 0x33, Escape: 0x35, NumpadEnter: 0x4C, Delete: 0x75, Home: 0x73,
  End: 0x77, PageUp: 0x74, PageDown: 0x79, ArrowLeft: 0x7B, ArrowRight: 0x7C, ArrowDown: 0x7D, ArrowUp: 0x7E,
  F1: 0x7A, F2: 0x78, F3: 0x63, F4: 0x76, F5: 0x60, F6: 0x61, F7: 0x62, F8: 0x64, F9: 0x65, F10: 0x6D, F11: 0x67, F12: 0x6F,
};
const hwMods = (e) => (e.shiftKey ? MOD.shift : 0) | (e.ctrlKey ? MOD.control : 0) | (e.altKey ? MOD.option : 0) | (e.metaKey ? MOD.command : 0);
for (const type of ['keydown', 'keyup']) {
  window.addEventListener(type, (e) => {
    if (sheet.isOpen && type === 'keydown' && e.key === 'Escape') { e.preventDefault(); sheet.close(); return; }
    if (document.activeElement === iosInput || document.activeElement === authField || sheet.isOpen || !link.open || !authed) return;
    const code = HW[e.code];
    if (code === undefined) return;
    e.preventDefault();
    const m = { t: 'k', c: code, d: type === 'keydown' ? 1 : 0, mod: hwMods(e) };
    if (e.repeat) m.r = 1;
    sendNow(m);
  });
}

// ───── Stop the browser from zooming, selecting or scrolling ─────
document.addEventListener('touchstart', (e) => {
  if (!e.target.closest('#sheet, #ios-bar, button, input')) e.preventDefault();
}, { passive: false });
document.addEventListener('touchmove', (e) => {
  if (!e.target.closest('#sheet .panel')) e.preventDefault();
}, { passive: false });
for (const ev of ['gesturestart', 'gesturechange', 'gestureend', 'contextmenu', 'dblclick']) {
  document.addEventListener(ev, (e) => e.preventDefault());
}

// ───── Background / foreground ─────
// Folded shut / switched apps: let go of everything and hang up, so the Mac stops capturing and can
// sleep. Coming back reconnects (≈half a second) instead of trusting a socket iOS may have frozen.
// While pairing or unlocking the link stays up (the passkey sheet may hide the page for a moment).
document.addEventListener('visibilitychange', () => {
  if (document.hidden) {
    micWanted = false;
    mic.stop(); // the link closes; reconnecting turns it back on
    keyboard.releaseAll();
    trackpad.reset();
    lidTouch.reset();
    screenPad.reset();
    link.send({ t: 'rel' });
    if (link.open && authed) link.close();
    updateAwake();
  } else {
    autoFaceDone = false; // back in the app: Face ID asks by itself again
    // The phone may have been turned or folded meanwhile: lay out again.
    layout();
    requestAnimationFrame(layout);
    if (!fatal && !lidClosed) link.reconnectNow();
  }
});
window.addEventListener('pagehide', () => link.send({ t: 'rel' }));

// ───── Stats overlay ─────
let prev = { frames: 0, bytes: 0, decodeMs: 0 };
let lastStats = { fps: 0, kbps: 0 };
setInterval(() => {
  const f = screen.frames - prev.frames, b = screen.bytes - prev.bytes, d = screen.decodeMs - prev.decodeMs;
  prev = { frames: screen.frames, bytes: screen.bytes, decodeMs: screen.decodeMs };
  lastStats = { fps: f, kbps: Math.round(b / 1024) };
  if (!settings.stats) return;
  statsEl.hidden = false;
  statsEl.innerHTML = `<b>${f}</b> fps · <b>${(b / 1024).toFixed(0)}</b> KB/s · <b>${Math.round(link.rtt)}</b> ms`;
}, 1000);

// Debug handle (Safari Web Inspector / tests).
window.__nano = { screen, keyboard, trackpad, sheet, macCursor, pocketDock, get link() { return link; }, settings };
window.__macPocket = {
  pocketDock,
  syncPocketDock,
  setLayout: setLayoutFromDock,
  toggleMic: toggleMicFromDock,
  previewMic({ enabled = true, live = true, level = 0.72 } = {}) {
    pocketDock.update({ visible: true, micEnabled: enabled, micLive: live, micStarting: false, micInstalled: true });
    if (live) pocketDock.setLevel(level);
  },
};

// ───── Screenshot (the full-screen button): drag over a part of the Mac's screen, or tap for all ─────
// The Mac captures it at full resolution and puts it on its clipboard (Screenshot.swift), and the
// shared clipboard brings it to the iPhone's.
const shotEl = $('#shot'), shotBox = shotEl.querySelector('.shot-box');
let shotFrom = null;
function startShot() {
  if (!link.open) return showBanner('Not connected to the Mac', 'error', 2000);
  shotFrom = null;
  shotBox.hidden = true;
  shotEl.hidden = false;
  syncPocketDock();
}
function endShot() { shotEl.hidden = true; shotFrom = null; syncPocketDock(); }
shotEl.querySelector('.shot-cancel').addEventListener('pointerdown', (e) => { e.stopPropagation(); e.preventDefault(); endShot(); });
shotEl.addEventListener('pointerdown', (e) => {
  e.preventDefault();
  try { shotEl.setPointerCapture(e.pointerId); } catch {}
  shotFrom = { x: e.clientX, y: e.clientY };
});
shotEl.addEventListener('pointermove', (e) => {
  if (!shotFrom) return;
  const x = Math.min(shotFrom.x, e.clientX), y = Math.min(shotFrom.y, e.clientY);
  Object.assign(shotBox.style, { left: `${x}px`, top: `${y}px`, width: `${Math.abs(e.clientX - shotFrom.x)}px`, height: `${Math.abs(e.clientY - shotFrom.y)}px` });
  shotBox.hidden = false;
});
shotEl.addEventListener('pointerup', (e) => {
  if (!shotFrom) return;
  const a = shotFrom;
  endShot();
  let r = { x: 0, y: 0, w: 1, h: 1 }; // a tap: the whole screen
  if (Math.abs(e.clientX - a.x) > 12 || Math.abs(e.clientY - a.y) > 12) {
    const [x1, y1] = screen.normalized(a.x, a.y), [x2, y2] = screen.normalized(e.clientX, e.clientY);
    r = { x: Math.min(x1, x2), y: Math.min(y1, y2), w: Math.abs(x2 - x1), h: Math.abs(y2 - y1) };
    if (r.w < 0.005 || r.h < 0.005) return; // dragged off the screen
  }
  sound.click('key', 'pad');
  haptic('medium');
  sendNow({ t: 'shot', ...r });
});
shotEl.addEventListener('pointercancel', endShot);

// ───── The iPhone app (ios/) ─────
/** On this iPhone's hotspot the Mac gets a new address now and then, and its .local name doesn't
 *  resolve there: the app knocks at each address of the (tiny) hotspot network to find it. */
let finding = false;
function findMacNearby() {
  // Not before pairing: a new iPhone pairs through Tailscale only (the Mac refuses it on the local network).
  if (!native || finding || !device) return;
  finding = true;
  const port = link.local?.port || 8892;
  native.call({ t: 'find-mac', port }).then((hosts) => {
    if (!hosts?.length) return;
    const known = link.local?.hosts || [];
    link.setLocal({ port, hosts: [...hosts, ...known.filter((h) => !hosts.includes(h))] });
    remoteLog('info', [`found the Mac on the hotspot at ${hosts.join(', ')}`]);
    if (!link.open) link.reconnectNow();
  }).catch(() => {}).finally(() => { finding = false; });
}

/** The iPhone app's Settings › Macs: this Mac's name, model and picture (once per visit). */
let toldApp = false;
async function tellAppAboutMac(mac) {
  if (!native || toldApp) return;
  toldApp = true;
  let picture;
  try {
    const r = await fetch(cfg?.files?.picture || '/mac-picture.png', { cache: 'no-store' });
    if (r.ok) {
      const blob = await r.blob();
      picture = await new Promise((ok) => { const f = new FileReader(); f.onload = () => ok(f.result); f.onerror = () => ok(undefined); f.readAsDataURL(blob); });
    }
  } catch {}
  native.call({ t: 'mac-name', name: mac.name, product: mac.product, picture }).catch(() => {});
}

/** The iPhone app's saved Macs, for Settings › Macs. */
let macsInfo = null;
function refreshMacs() {
  native?.call({ t: 'macs' }).then((m) => { macsInfo = m; if (sheet.isOpen) sheet.update(sheetInfo()); }).catch(() => {});
}

/** Whisper dictation (the iPhone app): how its model is doing (downloaded only when you tap Download in
 *  Settings, on Wi-Fi unless you say otherwise), followed while Settings is open. */
let whisperStatus = null, whisperTimer = 0;
function refreshWhisper(extra = {}) {
  if (!native) return;
  clearTimeout(whisperTimer);
  native.call({ t: 'whisper', engine: settings.dictationEngine, ...extra }).then((st) => {
    whisperStatus = st;
    if (sheet.isOpen) {
      sheet.update(sheetInfo());
      if (['downloading', 'loading', 'wifi'].includes(st?.state)) whisperTimer = setTimeout(refreshWhisper, 1000);
    }
  }).catch(() => {});
}
// Tells the app which engine is chosen: with Whisper (and its model on the phone) it loads the model now,
// in the background, so dictating is quick. Nothing downloads from here.
refreshWhisper();
/** Which dictation, and Whisper's state, in the Mac's log (once per connection). */
function logDictation() {
  native?.call({ t: 'whisper', engine: settings.dictationEngine }).then((st) => remoteLog('info', [
    `dictation: ${settings.dictationEngine}${settings.dictationEngine === 'whisper' ? ` (model ${st?.downloaded ? 'on the phone' : 'not downloaded'}, ${st?.state})` : ''}`]))
    .catch((e) => remoteLog('warn', [`dictation: the app didn’t answer (${e?.message || e})`]));
}

/** The app's own Tailscale (Settings › Connection): its state, as the app reports it. */
native?.call({ t: 'fold' }).then((f) => window.duoFold(f)).catch(() => {}); // an older app doesn't know it
window.duoTailnet = (t) => {
  tailnet = t;
  if (sheet.isOpen) sheet.update(sheetInfo());
  if (t?.state === 'running' && !link.open && !fatal) link.reconnectNow(); // its Tailscale (re)started: try now
  if (t?.state === 'running') navigator.serviceWorker?.getRegistration().then((r) => r?.update()).catch(() => {});
  if (t?.state === 'running' && pendingUpdate) requestUpdate(); // the new copy can come down now
};
native?.call({ t: 'tailnet' }).then((t) => window.duoTailnet(t)).catch(() => {});

/** Signed with a free Apple ID, the app stops opening after 7 days unless the Mac reinstalls it
 *  (tools/ios-app.sh does, whenever the iPhone is near): say so a couple of days before. */
let expiryWarned = false;
function warnExpiry() {
  if (!native || expiryWarned) return;
  native.call({ t: 'info' }).then((i) => {
    const left = (i?.expires || 0) - Date.now();
    if (!i?.expires || left > 2 * 86400e3) return;
    expiryWarned = true;
    const when = left < 86400e3 ? 'within a day' : 'in 2 days';
    showBanner(`This copy of the MacPocket app stops opening ${when}. Keep the iPhone on the Mac’s Wi-Fi (or plug it in) so the Mac can renew it.`, 'error', 12000);
  }).catch(() => {});
}

// ───── Updates: the Mac serves a newer web app than this copy ─────
// The page is kept on the phone (sw.js) and opens from there at once, even before the network is up. The Mac
// says which version it serves (welcome); if it's newer, the stored copy is replaced and the page reloads, once.
const PAGE_BUILD = document.querySelector('meta[name="duo-build"]')?.content || '';
/** The Mac serves `build`: keep the stored copy at it (in the background), and if this page is older,
 *  reload into the new one. True while reloading. */
function checkVersion(build) {
  const sw = navigator.serviceWorker?.controller;
  let stale = !!build && !!PAGE_BUILD && !PAGE_BUILD.startsWith('__') && build !== PAGE_BUILD;
  let tried = '';
  try { tried = sessionStorage.getItem('duo.updatedTo') || ''; } catch {}
  if (tried === build) stale = false; // reloaded for it already: carry on rather than go round in circles
  if (stale && sw) {
    // Into the new copy only once it's stored. The copy comes over the app's own Tailscale (the page's
    // address), which isn't up yet just after a cold launch: then carry on with this one, and try again
    // when Tailscale is up (duoTailnet) and every 20 s (2026-12-01: the page stayed old launch after launch).
    remoteLog('info', [`update: page ${PAGE_BUILD} → ${build}`]);
    pendingUpdate = build;
    requestUpdate();
    return false;
  }
  if (stale) {
    try { sessionStorage.setItem('duo.updatedTo', build); } catch {}
    remoteLog('info', [`update: page ${PAGE_BUILD} → ${build}`]);
    location.reload();
    return true;
  }
  sw?.postMessage({ t: 'update', build });
  return false;
}
let pendingUpdate = '', updateTimer = 0, updateTries = 0;
function requestUpdate() {
  clearTimeout(updateTimer);
  const sw = navigator.serviceWorker?.controller;
  if (!pendingUpdate || !sw) return;
  sw.postMessage({ t: 'update', build: pendingUpdate });
  updateTimer = setTimeout(requestUpdate, 20000); // no answer, or it failed: again later
}
navigator.serviceWorker?.addEventListener('message', (e) => {
  if (!pendingUpdate) return;
  if (e.data?.t === 'update-failed') {
    if (++updateTries <= 3) remoteLog('info', [`update: couldn't download it yet (${e.data.msg}); trying again`]);
    return;
  }
  if (e.data?.t !== 'updated' || e.data.build !== pendingUpdate) return;
  try { sessionStorage.setItem('duo.updatedTo', pendingUpdate); } catch {}
  pendingUpdate = '';
  clearTimeout(updateTimer);
  remoteLog('info', ['update: stored; switching to it']);
  // Not in the middle of typing or in Settings: then right away, else at the next quiet moment.
  const go = () => (typing() || sheet.isOpen ? setTimeout(go, 3000) : location.reload());
  go();
});

// ───── Start ─────
applyTheme();
statsEl.hidden = !settings.stats;
renderRemoteKeys(); // (it lays out the deck: not before everything above is defined)
layout();
requestAnimationFrame(layout);

setOverlay('booting', 'Looking for your Mac…');
// Local mode: where the Mac was on the local network last time (it says so in each config).
const LOCAL_KEY = 'nano.local.v1';
try { link.setLocal(JSON.parse(localStorage.getItem(LOCAL_KEY) || 'null')); } catch {}
link.connect();
findMacNearby();
// A copy of the app on this iPhone, so it opens even when Tailscale can't be reached (offline,
// abroad): it then finds the Mac on the same Wi-Fi or hotspot (sw.js).
if ('serviceWorker' in navigator && location.protocol === 'https:') navigator.serviceWorker.register('sw.js').catch(() => {});

// ───── Self-test (?autotest=1): drives the UI with synthetic touches ─────
if (params.has('autotest')) {
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const fire = (el, type, id, x, y) => el.dispatchEvent(new PointerEvent(type, {
    pointerId: id, pointerType: 'touch', isPrimary: id === 1, clientX: x, clientY: y,
    bubbles: true, cancelable: true, buttons: type === 'pointerup' ? 0 : 1,
  }));
  const tapEl = async (el, id) => {
    const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
    fire(el, 'pointerdown', id, x, y);
    await wait(50);
    fire(el, 'pointerup', id, x, y);
    await wait(60);
  };
  const run = async () => {
    while (!screen.gotFrame) await wait(100);
    if (!powered) powerOn();
    await wait(300);
    const log = (msg) => link.send({ t: 'log', level: 'test', msg });
    log('autotest: start');
    const pad = $('#padzone'), r = $('#trackpad').getBoundingClientRect();
    const cx = r.left + r.width / 2, cy = r.top + r.height / 2;
    // move
    fire(pad, 'pointerdown', 1, cx, cy);
    for (let i = 1; i <= 15; i++) { await wait(16); fire(pad, 'pointermove', 1, cx - i * 8, cy - i * 4); }
    fire(pad, 'pointerup', 1, cx - 120, cy - 60);
    await wait(400);
    // click
    fire(pad, 'pointerdown', 2, cx, cy); await wait(50); fire(pad, 'pointerup', 2, cx, cy);
    await wait(400);
    // type "Nano!" (shift latched for N, then shift held for !)
    await tapEl(keyboard.keyEl(0x38), 3);
    for (const code of [0x2D, 0x00, 0x2D, 0x1F]) await tapEl(keyboard.keyEl(code), 4);
    await tapEl(keyboard.keyEl(0x31), 5);
    for (const code of [0x12, 0x13, 0x14]) await tapEl(keyboard.keyEl(code), 6);
    // two-finger scroll
    fire(pad, 'pointerdown', 7, cx - 20, cy); fire(pad, 'pointerdown', 8, cx + 20, cy);
    for (let i = 1; i <= 10; i++) { await wait(16); fire(pad, 'pointermove', 7, cx - 20, cy - i * 6); fire(pad, 'pointermove', 8, cx + 20, cy - i * 6); }
    fire(pad, 'pointerup', 7, cx - 20, cy - 60); fire(pad, 'pointerup', 8, cx + 20, cy - 60);
    await wait(900);
    // two-finger tap
    fire(pad, 'pointerdown', 9, cx - 20, cy); fire(pad, 'pointerdown', 10, cx + 20, cy); await wait(60);
    fire(pad, 'pointerup', 9, cx - 20, cy); fire(pad, 'pointerup', 10, cx + 20, cy);
    await wait(300);
    // tap on the screen half (touchscreen click near the top-left)
    const sr = $('#screen').getBoundingClientRect();
    fire($('#screen-area'), 'pointerdown', 11, sr.left + sr.width * 0.25, sr.top + sr.height * 0.25);
    await wait(40);
    fire($('#screen-area'), 'pointerup', 11, sr.left + sr.width * 0.25, sr.top + sr.height * 0.25);
    await wait(500);
    log(`autotest: done sent=${JSON.stringify(link.sent)} frames=${screen.frames} stream=${screen.streamW}x${screen.streamH}`);
    window.__autotest = { done: true, sent: { ...link.sent }, frames: screen.frames };
  };
  run().catch((e) => console.error('autotest failed', e));
}
