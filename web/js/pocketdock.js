// MacPocket Floating Liquid Glass Control & Live Microphone Recording Indicator.
// Provides instant one-tap switching between Keyboard (Space Black MacBook keyboard + mini trackpad),
// Full Trackpad, automatic iPhone Microphone forwarding, and Settings — plus a draggable fold-seam
// Liquid Glass capsule and a live pulsing recording indicator pill whenever a Mac app is listening.

import { settings, setSetting } from './settings.js';
import { addHapticSwitch, haptic } from './haptics.js';

const SVG = (body, vb = '0 0 24 24') =>
  `<svg viewBox="${vb}" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${body}</svg>`;

export const DOCK_ICONS = {
  laptop: SVG(
    '<rect x="2.5" y="5.5" width="19" height="13" rx="2.8"/>' +
    '<path d="M6 9.5h1M9.5 9.5h1M13 9.5h1M16.5 9.5h1M6.5 12.5h1M10 12.5h1M13.5 12.5h1M16.5 12.5h1M8 15.5h8"/>'
  ),
  trackpad: SVG(
    '<rect x="3" y="4.5" width="18" height="15" rx="3.2"/>' +
    '<path d="M3 15.5h18" stroke-opacity=".4"/>' +
    '<circle cx="12" cy="10" r="2.2" fill="currentColor" fill-opacity=".22"/>'
  ),
  mic: SVG(
    '<rect x="9" y="2.8" width="6" height="10.4" rx="3"/>' +
    '<path d="M5.8 10.6a6.2 6.2 0 0 0 12.4 0M12 16.8v3.6M8.8 20.4h6.4"/>'
  ),
  settings: SVG(
    '<circle cx="12" cy="12" r="3"/>' +
    '<path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.08a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.08a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/>'
  ),
  chevron: SVG('<path d="M9.5 6.5 15 12l-5.5 5.5"/>'),
  orb: SVG(
    '<circle cx="8" cy="12" r="1.4" fill="currentColor" stroke="none"/>' +
    '<circle cx="12" cy="12" r="1.4" fill="currentColor" stroke="none"/>' +
    '<circle cx="16" cy="12" r="1.4" fill="currentColor" stroke="none"/>'
  ),
};

export class PocketDock {
  /**
   * @param {HTMLElement} dockEl - #pocket-dock container
   * @param {HTMLElement} micPillEl - #mic-live-pill recording indicator container
   * @param {object} cb - { onLayout(layout), onMicToggle(), onSettings(), onFeedback() }
   */
  constructor(dockEl, micPillEl, cb) {
    this.el = dockEl;
    this.micPill = micPillEl;
    this.cb = cb;
    this.state = {
      visible: false,
      inKeys: false, // the keyboard's top row has the controls: no floating bar
      layout: settings.layout,
      screenOnly: false,
      sideways: false,
      micEnabled: !!settings.mic,
      micLive: false,
      micStarting: false,
      micInstalled: true,
      micLevel: 0,
      collapsed: !!settings.dockCollapsed,
      align: settings.dockAlign || 'right',
      shy: false,
    };
    this.drag = null;
    this.lastLevelAt = 0;

    this.build();
    this.bindEvents();
    this.render();
  }

  build() {
    this.el.innerHTML = `
      <div class="lg-shell" role="toolbar" aria-label="MacPocket controls">
        <div class="lg-items">
          <button type="button" class="lg-btn" data-pocket="laptop" aria-label="Keyboard and mini trackpad" title="Keyboard">
            <span class="lg-ico">${DOCK_ICONS.laptop}</span>
            <span class="lg-lbl">Keys</span>
          </button>
          <button type="button" class="lg-btn" data-pocket="trackpad" aria-label="Full-size trackpad" title="Trackpad">
            <span class="lg-ico">${DOCK_ICONS.trackpad}</span>
            <span class="lg-lbl">Pad</span>
          </button>
          <span class="lg-sep" aria-hidden="true"></span>
          <button type="button" class="lg-btn lg-mic" data-pocket="mic" aria-label="iPhone microphone" title="Microphone">
            <span class="lg-ico">${DOCK_ICONS.mic}<i class="lg-mic-dot" aria-hidden="true"></i></span>
            <span class="lg-lbl">Mic</span>
          </button>
          <button type="button" class="lg-btn" data-pocket="settings" aria-label="Settings" title="Settings">
            <span class="lg-ico">${DOCK_ICONS.settings}</span>
          </button>
        </div>
        <button type="button" class="lg-btn lg-collapse" data-pocket="collapse" aria-label="Minimize control">
          <span class="lg-ico lg-chev">${DOCK_ICONS.chevron}</span>
          <span class="lg-ico lg-orb-ico">${DOCK_ICONS.orb}</span>
          <i class="lg-orb-dot" aria-hidden="true"></i>
        </button>
      </div>`;

    for (const b of this.el.querySelectorAll('button')) addHapticSwitch(b);

    this.micPill.innerHTML = `
      <button type="button" class="mic-live-btn" aria-label="iPhone microphone is live on Mac. Tap to mute.">
        <span class="mic-live-dot" aria-hidden="true"></span>
        <span class="mic-live-bars" aria-hidden="true"><i></i><i></i><i></i><i></i></span>
        <span class="mic-live-txt">Mac Mic Live</span>
      </button>`;
    addHapticSwitch(this.micPill.querySelector('button'));

    this.btns = {
      laptop: this.el.querySelector('[data-pocket="laptop"]'),
      trackpad: this.el.querySelector('[data-pocket="trackpad"]'),
      mic: this.el.querySelector('[data-pocket="mic"]'),
      settings: this.el.querySelector('[data-pocket="settings"]'),
      collapse: this.el.querySelector('[data-pocket="collapse"]'),
    };
    this.bars = [...this.micPill.querySelectorAll('.mic-live-bars i')];
    this.micText = this.micPill.querySelector('.mic-live-txt');
  }

  bindEvents() {
    let suppressClick = false;

    // Horizontal swipe/drag on the glass shell repositions it along left / center / right of the fold.
    const shell = this.el.querySelector('.lg-shell');
    shell.addEventListener('pointerdown', (e) => {
      this.drag = { id: e.pointerId, x0: e.clientX, y0: e.clientY, dx: 0, active: false };
    });
    shell.addEventListener('pointermove', (e) => {
      if (!this.drag || e.pointerId !== this.drag.id) return;
      const dx = e.clientX - this.drag.x0;
      const dy = e.clientY - this.drag.y0;
      if (!this.drag.active && Math.abs(dx) > 16 && Math.abs(dx) > Math.abs(dy) * 1.2) {
        this.drag.active = true;
        this.el.classList.add('dragging');
        try { shell.setPointerCapture(e.pointerId); } catch {}
      }
      if (this.drag.active) {
        this.drag.dx = dx;
        this.el.style.setProperty('--drag-x', `${Math.max(-240, Math.min(240, dx))}px`);
        e.preventDefault();
      }
    });
    const endDrag = (e) => {
      if (!this.drag || e.pointerId !== this.drag.id) return;
      const wasActive = this.drag.active;
      const dx = this.drag.dx;
      this.drag = null;
      this.el.classList.remove('dragging');
      this.el.style.removeProperty('--drag-x');
      if (!wasActive) return;
      suppressClick = true;
      setTimeout(() => { suppressClick = false; }, 120);
      // Snap to left / center / right based on drag direction and final horizontal position.
      const r = this.el.getBoundingClientRect();
      const cx = (r.left + r.width / 2 + dx * 0.45) / Math.max(1, window.innerWidth);
      const next = cx < 0.34 ? 'left' : cx > 0.66 ? 'right' : 'center';
      if (next !== this.state.align) {
        this.state.align = next;
        setSetting('dockAlign', next);
        haptic('select');
        this.render();
      }
    };
    shell.addEventListener('pointerup', endDrag);
    shell.addEventListener('pointercancel', endDrag);

    this.el.addEventListener('click', (e) => {
      if (suppressClick) return;
      const btn = e.target.closest('[data-pocket]');
      if (!btn) return;
      e.preventDefault();
      e.stopPropagation();
      const act = btn.dataset.pocket;
      this.flash(btn);
      this.cb.onFeedback?.();
      if (act === 'laptop') {
        this.cb.onLayout?.('laptop');
      } else if (act === 'trackpad') {
        this.cb.onLayout?.('trackpad');
      } else if (act === 'mic') {
        this.cb.onMicToggle?.();
      } else if (act === 'settings') {
        this.cb.onSettings?.();
      } else if (act === 'collapse') {
        this.state.collapsed = !this.state.collapsed;
        setSetting('dockCollapsed', this.state.collapsed);
        this.render();
      }
    });

    this.micPill.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      this.cb.onFeedback?.();
      this.cb.onMicToggle?.();
    });
  }

  flash(btn) {
    btn.classList.remove('pop');
    void btn.offsetWidth;
    btn.classList.add('pop');
  }

  update(partial) {
    Object.assign(this.state, partial);
    this.render();
  }

  /** Smooth real-time voice level meter (0..1) while the iPhone mic is streaming to Mac. */
  setLevel(level) {
    const now = performance.now();
    if (now - this.lastLevelAt < 55) return;
    this.lastLevelAt = now;
    const clamped = Math.max(0, Math.min(1, level || 0));
    this.state.micLevel = clamped;
    if (this.micPill.hidden) return;
    // Slight phase spread across the 4 equalizer bars so speech looks natural and organic.
    const weights = [0.65, 1.0, 0.85, 0.55];
    for (let i = 0; i < this.bars.length; i++) {
      const jitter = 0.85 + 0.3 * Math.sin(now * 0.018 + i * 1.7);
      const h = Math.max(0.22, Math.min(1, 0.22 + clamped * weights[i] * jitter * 1.15));
      this.bars[i].style.transform = `scaleY(${h.toFixed(2)})`;
    }
  }

  setShy(shy) {
    if (this.state.shy === !!shy) return;
    this.state.shy = !!shy;
    this.el.classList.toggle('shy', this.state.shy);
  }

  render() {
    const s = this.state;
    const showDock = s.visible && !s.inKeys && settings.pocketDock !== false;
    this.el.hidden = !showDock;
    this.el.classList.toggle('collapsed', !!s.collapsed);
    this.el.classList.toggle('align-left', s.align === 'left');
    this.el.classList.toggle('align-center', s.align === 'center');
    this.el.classList.toggle('align-right', s.align !== 'left' && s.align !== 'center');
    const kbActive = !s.screenOnly && (s.layout === 'laptop' || s.layout === 'keyboard');
    const padActive = !s.screenOnly && s.layout === 'trackpad';
    this.el.classList.toggle('in-screen', !!s.screenOnly);
    this.el.classList.toggle('in-deck', padActive);
    this.el.classList.toggle('mic-armed', !!s.micEnabled && !s.micLive);
    this.el.classList.toggle('mic-live', !!s.micLive);
    this.el.classList.toggle('shy', !!s.shy);
    this.btns.laptop.classList.toggle('active', kbActive);
    this.btns.laptop.setAttribute('aria-pressed', String(kbActive));
    this.btns.trackpad.classList.toggle('active', padActive);
    this.btns.trackpad.setAttribute('aria-pressed', String(padActive));
    this.btns.laptop.classList.toggle('muted-mode', !!s.sideways);
    this.btns.trackpad.classList.toggle('muted-mode', !!s.sideways);

    const micOn = !!s.micEnabled;
    this.btns.mic.classList.toggle('armed', micOn && !s.micLive);
    this.btns.mic.classList.toggle('live', !!s.micLive);
    this.btns.mic.classList.toggle('missing', s.micInstalled === false);
    this.btns.mic.setAttribute('aria-pressed', String(micOn));
    this.btns.mic.setAttribute('aria-label',
      s.micLive ? 'iPhone microphone is live on Mac (tap to stop)'
        : micOn ? 'Automatic iPhone microphone ready (tap to turn off)'
          : 'Enable automatic iPhone microphone');

    this.btns.collapse.setAttribute('aria-label', s.collapsed ? 'Expand MacPocket controls' : 'Minimize MacPocket controls');

    // Visible recording indicator pill: shown whenever the iPhone mic is actively forwarding to a Mac app.
    const showMicPill = s.visible && (s.micLive || s.micStarting);
    this.micPill.hidden = !showMicPill;
    this.micPill.classList.toggle('starting', !!s.micStarting && !s.micLive);
    if (this.micText) {
      this.micText.textContent = s.micStarting && !s.micLive ? 'Starting Mic…' : 'Mac Mic Live';
    }
  }
}
