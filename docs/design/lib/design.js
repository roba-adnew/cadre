// design.js: the controls of a /doc design page (design.md). Each <section class="sec" id="<name>"> is one design: its
// art on the left, its controls in a .ctl (an <aside>, or a closed <details> for a paused direction) on the right.
// The page draws; this file runs everything else. The page sets, before or after loading this file:
//
//   (window.design ||= {}).draw = (svg, v, look) => { ... }   // redraw one <svg data-draw="<section>"> from values v
//
// - Drawings: every <svg data-draw="a"> follows section a's controls. data-look="dark" (any word) is passed on as look,
//   for variants. data-fixed="<version>" pins a drawing to a saved version: comparison rows the sliders don't change.
//   <div class="tiles" data-draw="a" data-looks="light dark" data-sizes="180 60 40" [data-fixed="kept"]> expands to one
//   captioned drawing per look and size.
// - Controls: inputs and selects with a name inside the section's .ctl. An <output> in the same label shows the value
//   (data-unit="px" on the input adds a unit). Values are saved per page (localStorage) and come back on reload; a
//   default the page itself changes later (a new value= in the HTML) wins over the saved one.
// - Equals lock: <input type="checkbox" name="topEq" data-equals="top=gap">. While on, top follows gap: its slider greys
//   out and shows gap's value. Off, top gets the user's own value back.
// - Versions: <button data-version='{"gap":12,"parts":{"L":[3,0]}}' data-name="kept">Kept</button> restores that whole
//   set in one click (values it leaves out go back to the page's defaults) and shows pressed while it matches.
// - Parts: elements with data-part="<name>" in a live drawing can be dragged, in the drawing's own units. ⌘- or
//   Shift-click picks several, dragging any of them moves them together, and a plain click on one picks just it. Arrows
//   nudge the pick (Shift: 10), Esc
//   drops it. ⌘Z undoes any change, sliders too. With one part picked, handles frame it: a side handle moves that side
//   while the opposite side stays put; a corner handle scales across and down together, anchored at the opposite corner.
//   A part's change is [dx, dy] or [dx, dy, sx, sy] (x' = sx·x + dx), applied as a transform after every draw, so give
//   a part no transform of its own (wrap it in <g data-part>). They're saved with the values, so versions and Copy
//   settings carry them. Moves and resizes work in the part's own units, even inside a nested, scaled <svg>.
//   data-parts-by="device" on the section keeps the parts per value of that control ("summary.device": another
//   section's control), so each screen gets its own arrangement while the values stay shared; data-parts-same=
//   "cover=phone" makes cover use phone's. Every screen's arrangement sits in the section's data-parts-all.
// - Each section gets Undo, Reset, Copy settings (JSON for the version's settings.json) and, with parts, Reset parts and
//   Copy layout (what moved). The live settings also sit in the section's data-settings attribute, so a snapshot of the
//   page (Dispatch --look) shows exactly what's on the user's screen.
(() => {
  const KEY = 'design:' + location.pathname, design = window.design ||= {};
  const store = (() => { try { return JSON.parse(localStorage.getItem(KEY)) || {}; } catch { return {}; } })();
  const save = () => { try { localStorage.setItem(KEY, JSON.stringify(store)); } catch {} };
  const round = x => Math.round(x * 10) / 10, same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  const fmt = x => typeof x === 'number' ? String(round(x)) : x === true ? 'on' : x === false ? 'off' : String(x ?? '');
  let active = null; // the section last touched, for the keys
  const followers = {}; // section id -> renders of sections whose parts are kept per one of its controls (data-parts-by)
  const renders = [];
  design.render = () => renders.forEach(r => r());

  const css = document.createElement('style');
  css.textContent = `
    svg[data-draw]:not([data-fixed]) [data-part] { cursor: grab; touch-action: none; }
    [data-part].design-sel { filter: drop-shadow(0 0 1.2px #4c8dff) drop-shadow(0 0 1.2px #4c8dff); }
    .design-hint { font-size: 12px; color: var(--dim, #888); }
    .design-box { position: absolute; pointer-events: none; outline: 1px solid #4c8dff; z-index: 20; }
    .design-box i { position: absolute; width: 9px; height: 9px; margin: -5px 0 0 -5px; background: #fff; border: 1.5px solid #4c8dff;
      border-radius: 2px; box-sizing: border-box; pointer-events: auto; touch-action: none; }`;
  document.head.append(css);

  const read = i => i.type === 'checkbox' ? i.checked : (i.type === 'range' || i.type === 'number') ? +i.value : i.value;
  const dflt = i => i.type === 'checkbox' ? i.defaultChecked
    : (i.type === 'range' || i.type === 'number') ? +i.defaultValue
    : i.tagName === 'SELECT' ? ([...i.options].find(o => o.defaultSelected) || i.options[0])?.value : i.defaultValue;
  const write = (i, v) => { if (i.type === 'checkbox') i.checked = !!v; else i.value = v; };
  const full = d => [d?.[0] || 0, d?.[1] || 0, d?.[2] ?? 1, d?.[3] ?? 1]; // a part's change: [dx, dy] or [dx, dy, sx, sy]
  const pack = ([dx, dy, sx, sy]) => sx === 1 && sy === 1 ? [dx, dy] : [dx, dy, sx, sy]; // saved short when not scaled

  function tiles(box) { // one captioned drawing per look and size
    const looks = (box.dataset.looks || '').split(/\s+/).filter(Boolean), sizes = (box.dataset.sizes || '').split(/\s+/).filter(Boolean);
    for (const look of looks.length ? looks : ['']) for (const s of sizes) {
      const f = document.createElement('figure'); f.className = 'tile';
      const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      svg.dataset.draw = box.dataset.draw; if (look) svg.dataset.look = look; if (box.dataset.fixed) svg.dataset.fixed = box.dataset.fixed;
      svg.setAttribute('width', s); svg.setAttribute('height', s);
      f.append(svg, Object.assign(document.createElement('figcaption'), { textContent: [look, s].filter(Boolean).join(' · ') }));
      box.append(f);
    }
  }

  function setup(sec) {
    const id = sec.id, ctl = sec.querySelector('.ctl');
    if (!id || !ctl) return;
    const inputs = [...ctl.querySelectorAll('input[name], select[name]')];
    const st = store[id] ||= { v: {}, parts: {} };
    st.v ||= {}; st.parts ||= {};
    // data-parts-by="device" (or "summary.device", another section's control) keeps the parts per value of that control,
    // so each screen has its own arrangement while the values stay shared. Read from the store, not the page, so Undo
    // puts parts back under the screen they came from (it restores the values first).
    const by = sec.dataset.partsBy;
    if (by) { const [sid, name] = by.includes('.') ? by.split('.') : [id, by], pb = st.partsBy ||= {};
      // data-parts-same="cover=phone": those values share one arrangement (the first uses the second's).
      const alias = Object.fromEntries((sec.dataset.partsSame || '').split(/\s+/).filter(Boolean).map(x => x.split('=')));
      const scope = () => { const s = store[sid] || {}, k = String(s.v?.[name] ?? s.home?.[name] ?? ''); return alias[k] ?? k; };
      const old = st.parts; Object.defineProperty(st, 'parts', { get: () => pb[scope()] ||= {}, set: x => { pb[scope()] = x; }, configurable: true, enumerable: false });
      if (Object.keys(old).length && !Object.keys(pb).length) st.parts = old; // first run: the old parts belong to the screen shown
      if (sid !== id) (followers[sid] ||= []).push(() => render()); } // the other section's control changes this one's parts
    const home = Object.fromEntries(inputs.map(i => [i.name, dflt(i)]));
    for (const n in home) if (st.home && st.home[n] !== home[n]) delete st.v[n]; // the page changed this default since
    st.home = home; save();
    const eqs = inputs.filter(i => i.type === 'checkbox' && i.dataset.equals)
      .map(i => { const [a, b] = i.dataset.equals.split('=').map(s => s.trim()); return { lock: i.name, a, b }; });
    const own = (o = st.v) => ({ ...home, ...o });
    const values = o => { const v = { ...o }; for (let k = 0; k < eqs.length; k++) for (const e of eqs) if (v[e.lock]) v[e.a] = v[e.b]; return v; };
    const settings = () => ({ ...own(), parts: st.parts });
    const versions = {}, verBtns = [...ctl.querySelectorAll('[data-version]')], matching = new Map();
    for (const b of verBtns) {
      let ver = {}; try { ver = JSON.parse(b.dataset.version); } catch {}
      const { parts = {}, ...vals } = ver;
      versions[b.dataset.name || b.textContent.trim()] = { vals, parts };
      b.type = 'button';
      b.addEventListener('click', () => { active = id; change(() => { st.v = { ...vals }; st.parts = structuredClone(parts); }); });
      matching.set(b, () => same(own(), own(vals)) && same(st.parts, parts));
    }
    const live = () => [...document.querySelectorAll(`svg[data-draw="${id}"]`)];
    const sel = new Set(), undo = [];
    const snap = () => JSON.stringify({ v: st.v, parts: st.parts });

    const bar = document.createElement('div'); bar.className = 'design-bar';
    const btn = (label, title, fn) => { const b = Object.assign(document.createElement('button'), { type: 'button', textContent: label, title }); b.onclick = () => { active = id; fn(); }; bar.append(b); return b; };
    const undoB = btn('Undo', '⌘Z', () => { if (!undo.length) return; const s = JSON.parse(undo.pop()); st.v = s.v; st.parts = s.parts; save(); render(); });
    btn('Reset', "Back to the page's own settings", () => change(() => { st.v = {}; st.parts = {}; }));
    const hasParts = () => live().some(s => !s.dataset.fixed && s.querySelector('[data-part]'));
    const partsB = btn('Reset parts', 'Put every part back where the drawing has it', () => change(() => { st.parts = {}; }));
    btn('Copy settings', "JSON of these settings, for the version's settings.json", () => copy(JSON.stringify(settings(), null, 2)));
    const layoutB = btn('Copy layout', 'What moved, to paste into chat', () => copy(layout()));
    const note = Object.assign(document.createElement('span'), { className: 'design-hint' }); bar.append(note);
    const hint = Object.assign(document.createElement('p'), { className: 'design-hint', textContent: 'Drag parts of the drawing · ⌘-click picks several · arrows nudge · ⌘Z undoes' });
    (ctl.querySelector('.ctl-body') || ctl).append(bar, hint);

    function change(fn) { undo.push(snap()); if (undo.length > 200) undo.shift(); fn(); save(); render(); }
    function layout() {
      const moved = Object.entries(st.parts).map(([n, d]) => [n, full(d)]).filter(([, d]) => d[0] || d[1] || d[2] !== 1 || d[3] !== 1);
      const sign = d => (d > 0 ? '+' : '') + d;
      return `${document.title}, ${id}\n` + (moved.map(([n, d]) => `${n}: moved ${sign(d[0])} across, ${sign(d[1])} down` +
        (d[2] !== 1 || d[3] !== 1 ? `, scaled ${d[2]} across and ${d[3]} down` : '') + ' (drawing units)').join('\n') || 'No parts moved');
    }
    async function copy(text) {
      try { await navigator.clipboard.writeText(text); note.textContent = 'Copied'; } catch { note.textContent = 'Copy failed'; }
      setTimeout(() => note.textContent = '', 1500);
    }
    function render() {
      const o = own(), v = values(o);
      for (const i of inputs) {
        const locked = eqs.some(e => e.a === i.name && v[e.lock]);
        write(i, locked ? v[i.name] : o[i.name]); i.disabled = locked;
        const out = i.closest('label')?.querySelector('output');
        if (out) out.textContent = fmt(v[i.name]) + (i.type === 'checkbox' ? '' : i.dataset.unit || '');
      }
      for (const svg of live()) {
        const ver = svg.dataset.fixed && versions[svg.dataset.fixed];
        if (svg.dataset.fixed && !ver) continue; // names a version this section doesn't have
        design.draw?.(svg, ver ? values(own(ver.vals)) : v, svg.dataset.look || '', id);
        for (const p of svg.querySelectorAll('[data-part]')) {
          const [dx, dy, sx, sy] = full((ver ? ver.parts : st.parts)[p.dataset.part]);
          if (dx || dy || sx !== 1 || sy !== 1) p.setAttribute('transform', sx === 1 && sy === 1 ? `translate(${dx} ${dy})` : `matrix(${sx} 0 0 ${sy} ${dx} ${dy})`);
          else p.removeAttribute('transform');
          p.classList.toggle('design-sel', !ver && sel.has(p.dataset.part));
        }
      }
      for (const b of verBtns) b.setAttribute('aria-pressed', String(matching.get(b)()));
      const parts = hasParts(); partsB.hidden = layoutB.hidden = hint.hidden = !parts;
      undoB.disabled = !undo.length;
      sec.dataset.settings = JSON.stringify(settings());
      if (st.partsBy) sec.dataset.partsAll = JSON.stringify(st.partsBy); // every screen's arrangement, for reading the page
      handles();
      for (const f of followers[id] || []) f();
    }
    // The resize handles: on the one part picked, in the page over the drawing (redrawn drawings keep them).
    const box = document.createElement('div'); box.className = 'design-box'; box.hidden = true;
    const KINDS = { nw: [0, 0, 'nwse'], n: [.5, 0, 'ns'], ne: [1, 0, 'nesw'], e: [1, .5, 'ew'], se: [1, 1, 'nwse'], s: [.5, 1, 'ns'], sw: [0, 1, 'nesw'], w: [0, .5, 'ew'] };
    for (const [k, [fx, fy, c]] of Object.entries(KINDS)) {
      const h = document.createElement('i'); h.dataset.k = k; Object.assign(h.style, { left: fx * 100 + '%', top: fy * 100 + '%', cursor: c + '-resize' });
      h.addEventListener('pointerdown', e => resize(e, k)); box.append(h);
    }
    document.body.append(box);
    const picked = () => sel.size === 1 && live().filter(s => !s.dataset.fixed).map(s => s.querySelector(`[data-part="${[...sel][0]}"]`)).find(Boolean);
    function handles() {
      const p = picked(); box.hidden = !p; if (!p) return;
      const r = p.getBoundingClientRect();
      Object.assign(box.style, { left: r.left + scrollX + 'px', top: r.top + scrollY + 'px', width: r.width + 'px', height: r.height + 'px' });
    }
    addEventListener('resize', handles); addEventListener('scroll', handles, true); // capture: scrolling boxes too
    function resize(e, k) { // drag one handle: sides move one edge, corners scale both ways from the opposite corner
      const p = picked(); if (!p) return;
      e.preventDefault(); e.stopPropagation(); active = id;
      const name = [...sel][0], bb = p.getBBox(), [dx, dy, sx, sy] = full(st.parts[name]), m = p.parentNode.getScreenCTM();
      const X0 = sx * bb.x + dx, X1 = sx * (bb.x + bb.width) + dx, Y0 = sy * bb.y + dy, Y1 = sy * (bb.y + bb.height) + dy, W = X1 - X0, H = Y1 - Y0;
      const before = snap(); let moved = false;
      const move = ev => {
        const mx = (ev.clientX - e.clientX) / m.a, my = (ev.clientY - e.clientY) / m.d;
        let nx = sx, ny = sy, ax, ay; // the new scale, and the corner or edge that stays put (in the part's own units)
        if (k.length === 2) { // a corner: one factor for both, from the drag along the diagonal
          const ux = k.includes('e') ? 1 : -1, uy = k.includes('s') ? 1 : -1;
          const f = Math.max(0.05 / Math.min(sx, sy), 1 + (ux * mx * W + uy * my * H) / (W * W + H * H));
          nx = sx * f; ny = sy * f; ax = ux > 0 ? [X0, bb.x] : [X1, bb.x + bb.width]; ay = uy > 0 ? [Y0, bb.y] : [Y1, bb.y + bb.height];
        } else {
          if (k === 'e') { nx = Math.max(2, W + mx) / bb.width; ax = [X0, bb.x]; } if (k === 'w') { nx = Math.max(2, W - mx) / bb.width; ax = [X1, bb.x + bb.width]; }
          if (k === 's') { ny = Math.max(2, H + my) / bb.height; ay = [Y0, bb.y]; } if (k === 'n') { ny = Math.max(2, H - my) / bb.height; ay = [Y1, bb.y + bb.height]; }
        }
        const r3 = x => Math.round(x * 1000) / 1000;
        st.parts[name] = pack([round(ax ? ax[0] - nx * ax[1] : dx), round(ay ? ay[0] - ny * ay[1] : dy), r3(nx), r3(ny)]);
        moved = true; render();
      };
      const up = () => {
        removeEventListener('pointermove', move); removeEventListener('pointerup', up); removeEventListener('pointercancel', up);
        if (moved) { undo.push(before); save(); }
        render();
      };
      addEventListener('pointermove', move); addEventListener('pointerup', up); addEventListener('pointercancel', up);
    }
    renders.push(render);

    let pending = null; // a slider drag is one undo step: snapshot on its first input, keep it on change
    ctl.addEventListener('input', e => {
      const i = e.target; if (!inputs.includes(i)) return;
      active = id; pending ??= snap(); st.v[i.name] = read(i); save(); render();
    });
    ctl.addEventListener('change', () => { if (pending) { undo.push(pending); pending = null; render(); } });

    sec.addEventListener('pointerdown', e => {
      active = id;
      const p = e.target.closest?.('[data-part]'), svg = p?.closest('svg[data-draw]');
      if (!p || svg.dataset.draw !== id || svg.dataset.fixed) { if (!e.target.closest('.ctl') && sel.size) { sel.clear(); render(); } return; }
      const n = p.dataset.part;
      if (e.metaKey || e.ctrlKey || e.shiftKey) { sel.has(n) ? sel.delete(n) : sel.add(n); render(); return; }
      const narrow = sel.has(n) && sel.size > 1; // a click without a drag on one of several picked parts picks just it
      if (!sel.has(n)) { sel.clear(); sel.add(n); }
      e.preventDefault();
      const m = p.parentNode.getScreenCTM().inverse(), at = ev => new DOMPoint(ev.clientX, ev.clientY).matrixTransform(m);
      const a = at(e), start = Object.fromEntries([...sel].map(k => [k, full(st.parts[k])])), before = snap();
      let moved = false;
      const move = ev => {
        const b = at(ev);
        for (const k of sel) st.parts[k] = pack([round(start[k][0] + b.x - a.x), round(start[k][1] + b.y - a.y), start[k][2], start[k][3]]);
        moved = true; render();
      };
      const up = () => {
        removeEventListener('pointermove', move); removeEventListener('pointerup', up); removeEventListener('pointercancel', up);
        if (moved) { undo.push(before); save(); } else if (narrow) { sel.clear(); sel.add(n); }
        render();
      };
      addEventListener('pointermove', move); addEventListener('pointerup', up); addEventListener('pointercancel', up);
    });

    addEventListener('keydown', e => {
      if (active !== id || e.target.closest?.('textarea, select, [contenteditable="true"], input:not([type="range"]):not([type="checkbox"])')) return;
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'z') { e.preventDefault(); undoB.click(); return; }
      if (e.key === 'Escape' && sel.size) { sel.clear(); render(); return; }
      if (e.target.matches?.('input')) return; // arrows on a focused slider move the slider
      const s = e.shiftKey ? 10 : 1, d = { ArrowLeft: [-s, 0], ArrowRight: [s, 0], ArrowUp: [0, -s], ArrowDown: [0, s] }[e.key];
      if (d && sel.size) {
        e.preventDefault();
        change(() => { for (const k of sel) { const o = full(st.parts[k]); st.parts[k] = pack([round(o[0] + d[0]), round(o[1] + d[1]), o[2], o[3]]); } });
      }
    });
    render();
  }

  const start = () => {
    document.querySelectorAll('.tiles[data-draw]').forEach(tiles);
    document.querySelectorAll('section.sec[id]').forEach(setup);
  };
  if (document.readyState === 'loading') addEventListener('DOMContentLoaded', start); else start();
})();
