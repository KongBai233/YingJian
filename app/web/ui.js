/* 影简 · 桌面工作台界面层
 * 依赖同目录 engine.js 提供的全局 YJ（先于本文件加载）。
 * 本文件只负责界面、交互与状态，不读写文件、不联网。
 */
'use strict';
(() => {
  /* ---------- 基础工具 ---------- */
  const $ = id => document.getElementById(id);
  // 去掉控制字符、零宽字符与双向覆盖字符，防止文件名或配方名伪装显示
  const CTRL = /[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]/g;
  const clean = (s, max = 120) => String(s ?? '').replace(CTRL, '').replace(/\s+/g, ' ').trim().slice(0, max);
  const cleanName = s => clean(s, 24).replace(/[\\/:*?"<>|]/g, '').trim();
  const ESC = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;', '`': '&#96;' };
  const esc = s => String(s ?? '').replace(/[&<>"'`]/g, c => ESC[c]);
  class Raw { constructor(s) { this.s = s; } }
  const fmt = v => v instanceof Raw ? v.s : Array.isArray(v) ? v.map(fmt).join('') : (v == null || v === false) ? '' : esc(v);
  // 模板中所有插值默认转义，只有 html`` 生成的片段原样拼接
  const html = (str, ...vals) => new Raw(str.reduce((a, s, i) => a + s + (i < vals.length ? fmt(vals[i]) : ''), ''));
  const setHTML = (el, h) => { el.innerHTML = fmt(h); };
  const clone = o => o == null ? o : JSON.parse(JSON.stringify(o));
  const pad2 = n => String(n).padStart(2, '0');
  const baseName = p => String(p).split(/[\\/]/).pop();
  const dirName = p => { const s = String(p); const k = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\')); return k > 0 ? s.slice(0, k) : ''; };

  /* ---------- 引擎检查 ---------- */
  const YJ = window.YJ;
  const need = ['call', 'zero', 'render', 'estimate', 'blend', 'val', 'decode', 'layer', 'load', 'save', 'importLook', 'exportLook'];
  if (!YJ || need.some(k => typeof YJ[k] !== 'function') || !YJ.ids || !YJ.names) {
    document.body.className = 'fatal';
    setHTML(document.body, html`<div class="fatal-box"><h1>影简无法启动</h1><p>图像引擎没有正确载入（engine.js）。请重新安装应用后再试。</p></div>`);
    return;
  }

  const IDS = Array.from(YJ.ids).map(Number);
  const NAMES = Array.from(YJ.names).map(String);
  const has = i => IDS.includes(i);
  const clampV = v => {
    const z = Array.from(YJ.zero()).map(() => 0);
    IDS.forEach(i => { const x = Math.round(Number(v?.[i])); z[i] = Number.isFinite(x) ? Math.max(-100, Math.min(100, x)) : 0; });
    return z;
  };
  const GROUPS = [['基础', [0, 5, 2]], ['光线', [9, 6, 7]], ['颜色', [1, 8]]].map(([t, a]) => [t, a.filter(has)]).filter(g => g[1].length);
  const rest = IDS.filter(i => !GROUPS.some(g => g[1].includes(i)));
  if (rest.length) GROUPS.push(['其他', rest]);
  const BASIC = [0, 5, 2].filter(has);
  const SYNC = {
    light: { label: '明暗', items: IDS.filter(i => [0, 5, 9, 6, 7].includes(i)) },
    color: { label: '颜色', items: IDS.filter(i => [2, 1, 8].includes(i)) },
  };
  const RANGES = [['color', '只取颜色'], ['all', '光色一起'], ['light', '仅取明暗']];
  const RANGE_ITEMS = { color: SYNC.color.items, light: SYNC.light.items, all: IDS };
  const LOOKS = Object.entries(YJ.looks || {}).map(([name, v]) => ({ name: clean(name, 24), v: clampV(v) }));
  // 数值单位：曝光等由 YJ.val 给出显示单位（例如 EV）
  const UNIT = {};
  IDS.forEach(i => {
    const m = /^\s*(-?[\d.]+)\s*(.*)$/.exec(String(YJ.val(i, 50)));
    const f = m ? parseFloat(m[1]) / 50 : 1;
    const ok = f > 0 && Number.isFinite(f);
    UNIT[i] = { f: ok ? f : 1, u: m ? clean(m[2], 6) : '', d: ok && f !== 1 ? 2 : 0 };
  });
  const disp = (i, x) => (x * UNIT[i].f).toFixed(UNIT[i].d);
  const signed = (i, x) => { const s = disp(i, x); return (x > 0 ? '+' : '') + s + (UNIT[i].u ? ' ' + UNIT[i].u : ''); };
  const summary = (v, max = 4) => {
    const a = IDS.filter(i => v[i] !== 0).map(i => NAMES[i] + ' ' + signed(i, v[i]));
    return a.length ? a.slice(0, max).join(' · ') + (a.length > max ? ' …' : '') : '全部为 0';
  };

  /* ---------- 状态 ---------- */
  const S = {
    photos: [], curId: null, mode: 'quick', view: 'after', split: 50,
    hold: false, live: null, anchor: null,
    lib: [], libNew: new Set(), batches: [], busy: false, format: 'jpeg', icc: 'srgb', naming:null, watermark:null, printSettings:null,
  };
  let batchSeq = 0, paintTick = 0, printOrder = [];
  const photo = () => S.photos.find(p => p.id === S.curId) || null;
  const byId = id => S.photos.find(p => String(p.id) === String(id)) || null;
  const st = p => p.log[p.idx];
  const same = (a, b) => JSON.stringify([a.v, a.layer || null,a.pro||{}]) === JSON.stringify([b.v, b.layer || null,b.pro||{}]);
  const edited = p => !!Object.keys(st(p).pro||{}).length || IDS.some(i => st(p).v[i] !== 0);
  const checked = () => S.photos.filter(p => p.checked);
  const curBase = p => (st(p).layer ? st(p).layer.base : st(p).v).slice();
  const normLayer = L => L.groups ? clone(L) : ({
    title: clean(L.title, 40) || '滤镜',
    base: clampV(L.base), target: clampV(L.target),
    mix: Math.max(0, Math.min(100, Math.round(Number(L.mix)) || 0)),
  });
  const okPhoto = ph => ph && (typeof ph.id === 'string' || typeof ph.id === 'number') && typeof ph.src === 'string' && ph.src && !/^\s*javascript:/i.test(ph.src);
  const FMT = window.YJFormats;
  const listErrors = a => (Array.isArray(a) ? a : []).map(e => FMT.errorText(e)).filter(Boolean);

  function newPhoto(ph) {
    const thumb = typeof ph.thumb === 'string' && ph.thumb && !/^\s*javascript:/i.test(ph.thumb) ? ph.thumb : ph.src;
    return {
      points:[], layers:[], masks:[], versions:[], stars:0, flag:false, review:false, missing:!!ph.missing, pending:!!ph.pending,
      warnings:listErrors(ph.warnings), psdLayers:Array.isArray(ph.psdLayers)?ph.psdLayers:[],
      hasAlpha:!!ph.hasAlpha, meta:FMT.meta(ph), analysis:null, analysisKey:null, analysisP:null, analysisPKey:null, id: ph.id, name: clean(ph.name, 120) || '未命名照片',
      width: Math.max(0, Math.round(Number(ph.width)) || 0), height: Math.max(0, Math.round(Number(ph.height)) || 0),
      src: ph.src, thumb, ratio: 0,
      log: [{ name: '导入原片', v: clampV([]), layer: null, pro: {} }], idx: 0,
      checked: false, px: null, pxP: null, tpx: null, tpxP: null, el: null, tkey: '',
    };
  }

  function syncSlots(p, pro) {
    if (!p) return;
    const pr = pro || {};
    p.points = (pr.protect && Array.isArray(pr.protect.points))
      ? pr.protect.points.map(pt => Array.isArray(pt) ? pt.slice(0, 3) : [pt.x, pt.y, pt.r ?? 0.018])
      : [];
    p.layers = Array.isArray(pr.retouchLayers)
      ? pr.retouchLayers.map(l => ({ id: l.id, name: l.name, kind: l.kind, visible: l.visible !== false, opacity: l.opacity ?? 100, blend: l.blend || 'normal' }))
      : [];
    p.masks = Array.isArray(pr.retouchLayers)
      ? pr.retouchLayers.filter(l => l.mask).map(l => ({ layerId: l.id, source: l.mask.source || 'brush', invert: !!l.mask.invert, feather: l.mask.feather ?? 0 }))
      : [];
  }

  /* ---------- 编辑记录 ---------- */
  function commit(p, name, next, opts = {}) {
    if (D.broken) { toast('工程恢复失败，当前为只读状态，请先从「工程」菜单打开或新建工程。'); return false; }
    if (st(p).pro?.localResult?.lockAsset) {
      S.live=null;
      toast('这一步含持久保护区。请用本地处理继续编辑，或撤销到前一步。');
      if (!opts.quiet) refresh(false);
      return false;
    }
    const nextPro = ('pro' in next) ? (next.pro ?? {}) : (st(p).pro ?? {});
    const n = { pro: clone(nextPro), v: clampV(next.v), layer: next.layer ? normLayer(next.layer) : null };
    if (n.layer?.groups) {
      const before = st(p);
      if (!opts.colorVerified && sameValue(before.layer,n.layer) &&
          (IDS.some(i => before.v[i] !== n.v[i]) ||
           YJ.color.controlled.some(key => !sameValue(before.pro?.[key],n.pro[key])))) n.layer = null;
    } else if (n.layer) {
      // 手动改过数值后，滤镜按当前结果固定，强度从新基准重新开始
      const b = clampV(YJ.blend(n.layer));
      if (IDS.some(i => b[i] !== n.v[i])) n.layer = null;
    }
    S.live = null;
    if (same(n, st(p))) { if (!opts.quiet) refresh(); return false; }
     if (photo() === p) { window.AIUI?.leave(); clearInstructionLocal(); window.AIGenUI?.leave?.(); window.LocalTools?.invalidate(); }
    if (photo() === p) discardColor(false);
    p.log = p.log.slice(0, p.idx + 1);
    p.log.push({ name: clean(name, 60), v: n.v, layer: n.layer, pro:n.pro });
    if (p.log.length > 300) p.log.splice(1, 1);
    p.idx = p.log.length - 1;
    syncSlots(p, n.pro);
    if (!opts.quiet) refresh();
    return true;
  }
  function edit(name, fn) {
    const p = photo(); if (!p) return false;
    const n = clone(st(p)); fn(n);
    return commit(p, name, n);
  }
  function jump(j) {
    if (D.broken) { toast('工程恢复失败，当前为只读状态，请先从「工程」菜单打开或新建工程。'); return; }
    const p = photo(); if (!p || j < 0 || j >= p.log.length || j === p.idx) return;
     window.AIUI?.leave(); clearInstructionLocal(); window.AIGenUI?.leave?.(); window.LocalTools?.invalidate();
    clearNative(p);
    discardColor(false);
    const previous=p.idx;
    const changes=p.log.slice(Math.min(previous,j)+1,Math.max(previous,j)+1);
    const stickerEdit=changes.length===1&&!sameValue(window.StickersUI.list(p.log[previous].pro),window.StickersUI.list(p.log[j].pro));
    const focusCanvas=document.activeElement?.dataset.f==='sticker-canvas';
    if (stickerEdit) $('after').dataset.id='';
    p.idx = j; S.live = null; syncSlots(p, st(p).pro); refresh();
    if (focusCanvas) stickerFocus('sticker-canvas');
    if (stickerEdit) toast((j<previous?'已撤销：':'已重做：')+changes[0].name);
  }
  const undo = () => { if (colorTrial) { if (!colorTrial.applying) discardColor(); return; } const p = photo(); if (p) jump(p.idx - 1); };
  const redo = () => { if (colorTrial) { if (!colorTrial.applying) discardColor(); return; } const p = photo(); if (p) jump(p.idx + 1); };

  /* ---------- 像素缓存 ---------- */
  const lru = [];
  function touch(p) {
    const k = lru.indexOf(p.id); if (k >= 0) lru.splice(k, 1);
    lru.unshift(p.id);
    while (lru.length > 4) { const q = byId(lru.pop()); if (q && q.id !== S.curId) q.px = null; }
  }
  function ensurePx(p) {
    if (p.px) { touch(p); return Promise.resolve(p.px); }
    if (!p.pxP) {
      p.pxP = Promise.resolve().then(() => YJ.decode(p.src)).then(d => {
        if (!d || !d.width || !d.data) throw new Error('预览数据无效');
        if (S.photos.includes(p)) { p.px = d; touch(p); }
        return d;
      }).finally(() => { p.pxP = null; });
    }
    return p.pxP;
  }
  function ensureTpx(p) {
    if (p.tpx) return Promise.resolve(p.tpx);
    if (!p.tpxP) {
      p.tpxP = Promise.resolve().then(() => YJ.decode(p.thumb)).then(d => {
        if (!d || !d.width || !d.data) throw new Error('缩略图数据无效');
        p.tpx = d; return d;
      }).finally(() => { p.tpxP = null; });
    }
    return p.tpxP;
  }
  function safeRender(canvas, px, v) {
    try { YJ.render(canvas, px, clampV(v)); return true; }
    catch (e) { console.error(e); return false; }
  }

  /* ---------- 忙态、提示、对话框 ---------- */
  const busyDlg = $('busy');
  busyDlg.addEventListener('cancel', e => e.preventDefault());
  async function busy(label, fn) {
    if (S.busy) throw new Error('上一项操作还在进行，请稍候再试。');
    S.busy = true;
    document.body.classList.add('is-busy');
    $('busyText').textContent = label;
    const prev = document.activeElement;
    const t = setTimeout(() => { if (S.busy && !busyDlg.open) busyDlg.showModal(); }, 150);
    try { return await fn(); }
    finally {
      clearTimeout(t);
      S.busy = false;
      document.body.classList.remove('is-busy');
      if (busyDlg.open) busyDlg.close();
      if (prev && prev.isConnected && !dlg.open) prev.focus({ preventScroll: true });
    }
  }
  async function run(fn, what) {
    try { await fn(); }
    catch (e) { console.error(e); fail(e, what); }
  }
  function fail(e, what) {
    const msg = clean(e && e.message ? e.message : e, 300) || '发生未知错误';
    modal({
      title: what || '操作未完成',
      body: html`<p>${msg}</p><p class="muted">当前照片、编辑记录和配方库都没有改变，可以重试。</p>`,
      ok: '知道了', cancel: null,
    });
  }
  let toastT = 0;
  function toast(msg, action) {
    const t = $('toast');
    setHTML(t, html`<span>${msg}</span>${action ? html`<button type="button" class="small" id="toastAct">${action.label}</button>` : ''}`);
    t.hidden = false;
    if (action) $('toastAct').onclick = () => { hideToast(); if (!S.busy) run(action.act); };
    clearTimeout(toastT);
    toastT = setTimeout(hideToast, action ? 9000 : 4200);
  }
  function hideToast() { $('toast').hidden = true; }
  function setHint(h) { setHTML($('hint'), h); }

  const dlg = $('dlg');
  let dlgReturn = null, dlgCleanup = null;
  function modal({ title, body, ok, okClass = 'main', cancel = '取消', onOk, onOpen, wide = false }) {
    if (!dlg.open) dlgReturn = document.activeElement;
    if (dlgCleanup) { const c = dlgCleanup; dlgCleanup = null; c(); }
    setHTML(dlg, html`<form method="dialog" class="dlg-inner" novalidate>
      <h2 id="dlgTitle">${title}</h2>
      <div class="dlg-body">${body}</div>
      <div class="dlg-actions">${cancel ? html`<button type="button" data-close>${cancel}</button>` : ''}<span class="sp"></span>${ok ? html`<button type="submit" class="${okClass}" id="dlgOk">${ok}</button>` : ''}</div>
    </form>`);
    dlg.classList.toggle('wide', wide);
    const form = dlg.querySelector('form');
    form.addEventListener('submit', e => {
      e.preventDefault();
      if (S.busy) return;
      const r = onOk ? onOk() : undefined;
      if (r === false) return;
      closeDlg();
      if (typeof r === 'function') run(r);
    });
    const c = dlg.querySelector('[data-close]');
    if (c) c.addEventListener('click', closeDlg);
    if (!dlg.open) dlg.showModal();
    if (onOpen) dlgCleanup = onOpen(dlg) || null;
    if (!dlg.contains(document.activeElement)) (dlg.querySelector('#dlgOk') || dlg.querySelector('button'))?.focus();
  }
  function offerCopyDialog(title,explanation,ok,accept) {
    modal({title,body:html`<p>${explanation}</p>`,cancel:'返回',ok,
      onOk:()=>accept,onOpen:d=>{d.querySelector('[data-close]')?.focus();}});
  }
  function closeDlg() { if (dlg.open) dlg.close(); }
  dlg.addEventListener('close', () => {
    // A queued close can arrive after another dialog has already opened.
    if (dlg.open) return;
    if (dlgCleanup) { const c = dlgCleanup; dlgCleanup = null; c(); }
    setHTML(dlg, '');
    if (dlgReturn && dlgReturn.isConnected) dlgReturn.focus({ preventScroll: true });
    dlgReturn = null;
  });
  const errorsHTML = errs => html`<ul class="errors">${errs.map(e => html`<li>${e}</li>`)}</ul>`;
  function diffListHTML(a, b) {
    const rows = IDS.filter(i => a[i] !== b[i]);
    return html`<div class="difflist">${rows.map(i => html`<div><span>${NAMES[i]}</span><b>${signed(i, a[i])} → ${signed(i, b[i])}</b></div>`)}</div>`;
  }

  /* ---------- 渲染 ---------- */
  function refresh(save = true) {
    renderHeader();
    syncSource();
    renderNav();
    renderPanel();
    syncStrip(save);
    paint();
  }

  function syncSource() {
    const b = $('srcInfo'), p = photo(), m = p && !p.missing && !p.pending ? p.meta : null;
    const origin=$('tetherOrigin');
    origin.hidden=!p?.tether;
    origin.textContent=p?.tether ? [p.tether.simulated?'模拟':'联机',p.tether.deviceName].filter(Boolean).join(' · ') : '';
    origin.title=origin.textContent;
    const warnings=$('sourceWarnings'), lines=m?.format==='psd'?p.warnings:[];
    warnings.hidden=!lines.length;setHTML(warnings,lines.map(w=>html`<li>${w}</li>`));
    if (!m || !m.declared) { b.hidden = true; return; }
    const c = FMT.chip(m);
    b.hidden = false; b.textContent = c.text; b.className = 'small ghost srcchip ' + c.level;
    b.title = '查看照片来源：格式、位深、色彩空间与解码方式';
  }
  function srcInfo() {
    const p = photo(); if (!p) return;
    modal({
      title: '照片来源信息',
      body: html`<p class="tiny">${p.name}</p><dl class="srcinfo">${FMT.rows(p.meta).map(([k, v]) => html`<dt>${k}</dt><dd>${v}</dd>`)}</dl>${p.warnings.map(w=>html`<p class="notice warn">${w}</p>`)}${FMT.limits(p.meta).map(x => html`<p class="notice ${x.level === 'warn' ? 'warn' : ''}">${x.text}</p>`)}`,
      ok: '知道了', cancel: null,
    });
  }
  function renderHeader() {
    const p = photo();
    $('undo').disabled = D.broken || !p || (p.idx === 0 && !colorTrial);
    $('redo').disabled = D.broken || !p || p.idx >= p.log.length - 1;
    $('undo').title = p && p.idx > 0 ? `撤销「${st(p).name}」（⌘Z）` : '撤销（⌘Z）';
    $('redo').title = p && p.idx < p.log.length - 1 ? `重做「${p.log[p.idx + 1].name}」（⇧⌘Z）` : '重做（⇧⌘Z）';
    $('exportBtn').disabled = !S.photos.length;
    document.querySelectorAll('[data-act="view"]').forEach(b => {
      b.disabled = !p || S.mode === 'print';
      b.setAttribute('aria-pressed', String(b.dataset.v === S.view));
    });
    $('hold').disabled = !p || S.mode === 'print';
    $('watermarkBtn').disabled = !p;

    $('docTitle').textContent = p ? p.name : (S.photos.length ? '未选择照片' : '未打开照片');
    $('docTitle').title = p ? p.name : '';
    const n = S.photos.length, m = S.photos.filter(edited).length;
    const {width,height} = p ? st(p).pro?.localResult || p : {};
    $('docMeta').textContent = p
      ? `${width && height ? width + ' × ' + height + ' · ' : ''}${S.photos.indexOf(p) + 1}/${n} · 已调整 ${m} 张`
      : '';
    document.title = p ? `${p.name} · 影简` : '影简';
  }

  function renderNav() {
    document.querySelectorAll('#nav [data-act="mode"], #watermarkBtn, #tetherBtn, #printBtn').forEach(b => {
      const on = b.dataset.m === S.mode;
      b.classList.toggle('on', on);
      if (on) b.setAttribute('aria-current', 'page'); else b.removeAttribute('aria-current');
    });
  }

  // Geometry projection shared with pro.js, portrait.js and layers.js
  const GEOM = (() => {
    const clip = (n, lo, hi) => Math.max(lo, Math.min(hi, n));
    const num = (n, lo, hi, fb = 0) => Number.isFinite(n) ? clip(n, lo, hi) : fb;
    const cropOf = pro => {
      const c = pro?.crop;
      if (!Array.isArray(c) || c.length !== 4) return [0, 0, 1, 1];
      const eps = 1e-8, x = num(c[0], 0, 1 - eps), y = num(c[1], 0, 1 - eps);
      return [x, y, num(c[2], eps, 1 - x, 1 - x), num(c[3], eps, 1 - y, 1 - y)];
    };
    const stateOf = (p, pro = {}) => {
      const turn = (Math.round(num(pro.turn, 0, 3)) + 4) % 4;
      const bw = p?.px?.width || p?.width || 1, bh = p?.px?.height || p?.height || 1;
      const [w, h] = turn % 2 ? [bh, bw] : [bw, bh];
      const a = num(pro.angle, -15, 15) * Math.PI / 180;
      return { w, h, c: Math.cos(a), s: Math.sin(a), k: num(pro.tiltX, -100, 100) * .0035,
        l: num(pro.tiltY, -100, 100) * .0035, turn, flipX: !!pro.flipX, flipY: !!pro.flipY };
    };
    const forward = ([u, v], p, pro = {}) => {
      const g = stateOf(p, pro);
      for (let i = 0; i < g.turn; i++) [u, v] = [1 - v, u];
      if (g.flipX) u = 1 - u;
      if (g.flipY) v = 1 - v;
      const x = (u - .5) * g.w, y = (v - .5) * g.h;
      const px = (g.c * x - g.s * y) / g.w, py = (g.s * x + g.c * y) / g.h;
      const d = 1 + g.k * px + g.l * py;
      return d > 0 ? [.5 + px / d, .5 + py / d] : null;
    };
    const inverse = (u, v, p, pro = {}) => {
      const g = stateOf(p, pro);
      const px = u - .5, py = v - .5, t = 1 - g.k * px - g.l * py;
      if (t <= 0) return null;
      const x = px * g.w / t, y = py * g.h / t;
      u = .5 + (g.c * x + g.s * y) / g.w;
      v = .5 + (-g.s * x + g.c * y) / g.h;
      if (g.flipX) u = 1 - u;
      if (g.flipY) v = 1 - v;
      for (let i = 0; i < g.turn; i++) [u, v] = [v, 1 - u];
      return [u, v];
    };
    return { cropOf, forward, inverse };
  })();

  let backdropMode = 'none';
  function setBackdrop(mode) {
    backdropMode = ['checker', 'black', 'white'].includes(mode) ? mode : 'none';
    const el = $('photo');
    el.classList.remove('bg-checker', 'bg-black', 'bg-white');
    if (backdropMode !== 'none') el.classList.add('bg-' + backdropMode);
  }
  function isCutoutTransparent(p) {
    const c = p ? st(p).pro?.cutout : null;
    return !!(c && c.enabled && (c.bgMode || 'transparent') === 'transparent');
  }
  function isTransparentPhoto(p) {
    return !!(p && (p.hasAlpha || isCutoutTransparent(p)));
  }
  const analysisLru = [];
  function compactAnalysis(a) {
    return {
      id: a.id,
      hasPersonMask: !!a.hasPersonMask,
      hasAlpha: !!a.hasAlpha,
      personBox: a.personBox || null,
      faces: (a.faces || []).map(f => ({ index: f.index, label: f.label, confidence: f.confidence, box: f.box })),
      _compact: true,
    };
  }
  function touchAnalysis(p) {
    if (!p || !p.analysis || p.analysis._compact) return;
    const k = analysisLru.indexOf(p.id);
    if (k >= 0) analysisLru.splice(k, 1);
    analysisLru.unshift(p.id);
    for (let i = analysisLru.length - 1; i >= 0; i--) {
      const q = byId(analysisLru[i]);
      if (!q || !q.analysis || q.analysis._compact) analysisLru.splice(i, 1);
    }
    for (let i = analysisLru.length - 1; i >= 0 && analysisLru.length > 24; i--) {
      const id = analysisLru[i];
      if (id === S.curId) continue;
      analysisLru.splice(i, 1);
      const old = byId(id);
      if (old && old.analysis && !old.analysis._compact) {
        old.analysis = compactAnalysis(old.analysis);
      }
    }
  }
  function analyzePhoto(p, opts = {}) {
    if (!p || p.missing || p.pending) return Promise.resolve({ id: p?.id || '', faces: [], hasPersonMask: false, hasAlpha: !!p?.hasAlpha });
    const generated = st(p)?.pro?.generated;
    const local=st(p)?.pro?.localResult;
    const key = local ? JSON.stringify([projectGen,p.id,p.idx,st(p).pro,st(p).v]) :
      generated ? JSON.stringify([generated.asset?.id || '', generated.asset?.sha256 || '', generated.task || '']) : 'original';
    if (p.analysis && p.analysisKey === key && (opts.compact || !p.analysis._compact)) { touchAnalysis(p); return Promise.resolve(p.analysis); }
    if (p.analysisP && p.analysisPKey === key) return p.analysisP;
    p.analysisPKey = key;
    let request;
    request = YJ.call('analyzePortrait', { id: p.id, ...(generated || local ? {pro: st(p).pro} : {}) }).then(res => {
      if (S.photos.includes(p) && p.analysisPKey === key) {
        p.analysis = res;
        p.analysisKey = key;
        if (res.hasAlpha === true) p.hasAlpha = true;
        touchAnalysis(p);
      }
      return res;
    }).finally(() => { if (p.analysisP === request) { p.analysisP = null; p.analysisPKey = null; } });
    p.analysisP = request;
    return request;
  }

  // 背景图源由原生授权管理。这里只保留当前工程的显示信息。
  const backgrounds = new Map(), missingBackgrounds = new Map(), stickerAssets = new Map();
  function imageAsset(pro) {
    const cut = pro?.cutout;
    return cut?.enabled && cut.bgMode === 'image' ? cut.bgAsset : null;
  }
  function outfitAsset(pro) {
    const o = pro?.outfit;
    return o?.enabled && o.bgAsset ? o.bgAsset : null;
  }
  function missingRefFor(pro) {
    const cut = imageAsset(pro);
    const out = outfitAsset(pro);
    return (cut && missingBackgrounds.has(cut.id)) || (out && missingBackgrounds.has(out.id));
  }
  function trackBackground(pro, res) {
    const cutAsset = imageAsset(pro);
    const outAsset = outfitAsset(pro);
    let cutChanged = false, outChanged = false;
    if (cutAsset) {
      const wasMissing = missingBackgrounds.has(cutAsset.id);
      const listMiss = Array.isArray(res.missingAssets) && res.missingAssets.find(a => a?.id === cutAsset.id);
      const isCutMissing = !!listMiss || (!!res.bgMissing && (!res.outfitMissing || res.bgMissingAsset?.id === cutAsset.id));
      if (isCutMissing) {
        backgrounds.delete(cutAsset.id);
        missingBackgrounds.set(cutAsset.id, listMiss || res.bgMissingAsset || cutAsset);
      } else {
        missingBackgrounds.delete(cutAsset.id);
        if (!backgrounds.has(cutAsset.id)) backgrounds.set(cutAsset.id, cutAsset);
      }
      cutChanged = wasMissing !== isCutMissing;
    }
    if (outAsset) {
      const wasMissing = missingBackgrounds.has(outAsset.id);
      const listMiss = Array.isArray(res.missingAssets) && res.missingAssets.find(a => a?.id === outAsset.id);
      const isOutMissing = !!listMiss || !!res.outfitMissing;
      if (isOutMissing) {
        backgrounds.delete(outAsset.id);
        missingBackgrounds.set(outAsset.id, listMiss || res.outfitMissingAsset || outAsset);
      } else {
        missingBackgrounds.delete(outAsset.id);
        if (!backgrounds.has(outAsset.id)) backgrounds.set(outAsset.id, outAsset);
      }
      outChanged = wasMissing !== isOutMissing;
    }
    if (cutChanged && S.mode === 'layers') window.LayersUI?.backgroundChanged?.();
    if (outChanged && S.mode === 'extend') renderPanel();
  }
  async function pickBackground(ref, label='背景图') {
    if (D.broken) throw Error('工程为只读，请先恢复工程。');
    const gen = projectGen;
    const res = await busy(ref ? `核对${label}…` : `读取${label}…`, () => ref
      ? YJ.call('relinkBackground', {id:ref.id, sha256:ref.sha256})
      : YJ.call('importBackground', {}));
    if (res.cancelled || gen !== projectGen) return null;
    const a = res.asset;
    if (!a?.id || !a.sha256 || (ref && (a.id !== ref.id || a.sha256 !== ref.sha256)))
      throw Error(label+'与工程不符，请重新选择。');
    backgrounds.set(a.id, a);
    missingBackgrounds.delete(a.id);
    if (ref) { paint(); toast('已重新定位'+label); }
    return a;
  }

  // 试用只占用画布。与试用前的已提交画面比较，拒绝、切换和撤销都使迟到的渲染失效。
  let styleTrial = null, styleMount = 0, profileCache = null, profileVersion = undefined;
  function clearTrial() {
    if (!styleTrial) return;
    const {p, view} = styleTrial;
    styleTrial = null;
    $('effect').classList.add('stale');
    if (S.photos.includes(p)) S.view = view;
    if (photo() === p) {
      clearNative(p);
      renderHeader();
      paint();
    }
  }
  async function mountStyles(panel, p, top) {
    const mount = styleMount, step = st(p);
    const isCurrent = () => mount === styleMount && S.mode === 'style' && photo() === p && st(p) === step;
    const check = () => { if (!isCurrent()) throw Error('当前编辑已切换，请重新试用。'); };
    try {
      if (!window.StyleUI || !window.StyleEngine) throw Error('个人风格组件未载入，请检查应用是否完整。');
      if (!profileCache) {
        panel.textContent = '正在读取本机风格…';
        const {profiles, version} = await YJ.call('loadStyles');
        if (!isCurrent()) return;
        if (!Array.isArray(profiles)) throw Error('风格列表格式无效，原文件已保留。');
        profileCache = profiles;
        profileVersion = version === undefined ? null : version;
      }
      window.StyleUI.mount({
        panel, stage:$('stage'), photoEl:$('photo'), p, photos:S.photos, baseIdx:p.idx,
        state:clone({...step, pro:step.pro || {}}), builtinLooks:clone(LOOKS),
        profiles:clone(profileCache), dirty, toast, isCurrent, broken:()=>!!D.broken,
        ensurePhotoData:q=>YJ.decode(q.src, 800),
        pickLocalImage:async()=>{
          check();
          const r = await busy('读取本地样片…',()=>YJ.call('reference'));
          if (r.cancelled || !isCurrent()) return null;
          const img = r.photos?.[0];
          if (!img?.src) throw Error(r.errors?.join('、') || '样片读取失败');
          const imageData = await YJ.decode(img.src,800);
          check();
          return {...img, imageData};
        },
        refreshProfiles:async()=>{
          check();
          const {profiles, version} = await busy('刷新本机风格…',()=>YJ.call('loadStyles'));
          check();
          if (!Array.isArray(profiles)) throw Error('风格列表格式无效，原文件已保留。');
          profileCache = profiles;
          profileVersion = version === undefined ? null : version;
          return clone(profileCache);
        },
        saveProfiles:async list=>{
          check();
          if (D.broken) throw Error('工程为只读，不能更改档案。');
          const profiles = window.StyleEngine.sanitizeProfiles(list);
          if (!Array.isArray(profiles) || profiles.length !== list.length) throw Error('档案内容不完整，未保存。');
          const payload = profileVersion === undefined ? {profiles} : {profiles, expectedVersion:profileVersion};
          const res = await busy('保存本机风格…',()=>YJ.call('saveStyles',payload));
          profileCache = clone(profiles);
          if (res && Object.prototype.hasOwnProperty.call(res,'version')) profileVersion = res.version;
          return clone(profileCache);
        },
        previewStyle:async(v,pro)=>{
          check();
          const previous = styleTrial;
          const trial = styleTrial = {p,view:previous?.view ?? S.view};
          const options=usePreviewOptions(step.pro)?previewOptions():{};
          const assertTrial=()=>{check();if(styleTrial!==trial)throw Error('风格预览已更新或取消。');};
          cancelAnimationFrame(paintTick);
          ++paintSeq; pendingFrame=null; frameKey='';clearTimeout(nativeTimer);nativeTimer=0;
          try {
            const before=await requestPreview({id:p.id,v:step.v,pro:step.pro||{},...options},assertTrial);
            const res=await requestPreview({id:p.id,v:clampV(v),pro:pro||{},...options},assertTrial);
            const image = new Image(); image.src = res.src; await image.decode();
            check();
            if (styleTrial !== trial) throw Error('风格预览已更新或取消。');
            trackBackground(pro,res);
            if (res.bgMissing || before.bgMissing) throw Error('请先在「图层」重新定位背景图，再试用风格。');
            const c = $('after');
            c.width = image.naturalWidth; c.height = image.naturalHeight;
            c.getContext('2d').drawImage(image,0,0); c.dataset.id = p.id;
            $('base').src = before.src; $('base').dataset.geometry = 'trial';
            $('effect').classList.remove('stale');
            p.outputRatio = c.width/c.height;
            trial.ready = true;
            if (!previous || S.view === 'orig') S.view = 'dual';
            renderHeader(); paint();
            window.StyleUI?.painted?.(c);
            return res;
          } catch (e) {
            if (styleTrial === trial) clearTrial();
            throw e;
          }
        },
        clearPreview:()=>{ if (isCurrent()) clearTrial(); },
        commit:(label,pro,v,layer)=>{
          if (!isCurrent() || D.broken || !styleTrial?.ready) return false;
          clearTrial();
          return commit(p,label,{pro,v,layer});
        }
      });
      panel.scrollTop = top;
    } catch(e) {
      if (isCurrent()) setHTML(panel,html`<h2>个人风格暂不可用</h2><p>${clean(e.message)}</p><button data-act="mode" data-m="style">重新读取</button>`);
    }
  }

  const COORD_MODES = ['pro', 'portrait', 'layers', 'ai', 'ai-gen'];
  const COORD_MODE_NAMES = { pro: '专业', portrait: '人像精修', layers: '图层与抠图', ai: 'AI 中文指令', 'ai-gen': '生成式修图' };
  const expandGuardOn = p => !!(p && !p.missing && !p.pending && st(p)?.pro?.expand?.enabled && S.mode !== 'ai-gen' && COORD_MODES.includes(S.mode));
  const hpOn = p => !!(p && !p.missing && !p.pending && p.meta?.highPrecision);
  const hpGuardOn = p => hpOn(p) && ((S.mode !== 'ai-gen' && COORD_MODES.includes(S.mode)) || S.mode === 'extend');
  const guardOn = p => expandGuardOn(p) || hpGuardOn(p);
  const hpNotice = p => hpOn(p) ? html`<p class="notice hp">高精度照片（HEIC / TIFF / RAW）：调整后的画面由原生按高精度链路重新生成，会有短暂等待；滤镜缩略图只是 8 位示意。</p>` : '';
  let watermarkError='', previewTarget=null;
  const watermarkMissing = w => w?.kind==='image' && missingBackgrounds.has(w.assetId);
  const stagesWithDamage = () => S.photos.some(p=>p.localDamage?.has(st(p)));
  function syncLocalDamage(p) {
    const damaged=!!p?.localDamage?.has(st(p));
    $('photo').classList.toggle('local-result-damaged',damaged);
    if (damaged) $('photo').setAttribute('aria-label','这一步的本地结果文件损坏，可回到之前的步骤继续编辑。');
    else $('photo').removeAttribute('aria-label');
  }
  let localRevision=0, instructionLocal=null, refinement=null;
  const copyLocalText='请另存副本保留原工程。旧版 0.8.0/0.8.1 无法编辑新版历史。';
  function localTargetFacts(p) {
    const analysis=p.analysis;
    const valid=label=>typeof label==='string' && /^(?:0[1-9]|[12][0-9]|3[0-2]|m[1-9][0-9]?)$/.test(label);
    const faces=(analysis?.faces??[]).filter(f=>valid(f.label));
    const manual=Object.entries(st(p).pro?.portrait?.people??{}).flatMap(([label,f])=>
      valid(label) && label.startsWith('m') && f.manual && Array.isArray(f.box) ? [{label,box:f.box}] : []);
    const unique=Array.from(new Map([...faces,...manual].map(f=>[f.label,f])).values());
    const background=analysis?.hasPersonMask===true && Array.isArray(analysis.personBox);
    const subject=background && faces.length===1 ? faces[0]:null;
    const persons=subject?[subject,...manual.filter(f=>{
      const [x,y,w,h]=f.box, [u,v,a,b]=subject.box??[];
      return x+w/2>=u && x+w/2<u+a && y+h/2>=v && y+h/2<v+b;
    })]:[];
    // Portrait analysis gives candidates. The native plan still verifies the final rendered scope.
    return {faces:unique,persons,background};
  }
  function localTransaction(p,history,baseIdx,projectEpoch,mode) {
    const tools=window.LocalTools;
    const isCurrent=()=>photo()===p && p.idx===baseIdx && st(p)===history && projectGen===projectEpoch && S.mode===mode;
    const readOnly=()=>!D.ready || D.broken || D.legacy || !!p.localDamage?.has(history);
    const binding=()=>({photoId:p.id,baseIdx,projectEpoch,revision:++localRevision,requestId:crypto.randomUUID()});
    async function prepare() {
      if (!isCurrent() || readOnly() || S.busy || activeWork || materialTxn || S.live || styleTrial) throw Error('当前画面尚未就绪。');
      await flush();
      if (!isCurrent() || readOnly()) throw Error('当前画面已改变。');
    }
    function offerCopy() {
      if (!isCurrent() || readOnly() || S.busy) return;
      offerCopyDialog('另存工程副本',copyLocalText,'另存副本…',async()=>{
          if (!isCurrent() || readOnly()) return;
          clearTimeout(saveTimer);
          await busy('正在另存副本…',async()=>{
            if (saving) await saving;
            if (!await tools.release() || !isCurrent()) throw Error('当前预览已改变，请重新预览。');
            // Pass pending edits straight to the copy. Do not flush to the source.
            const state=snapshot();
            const res=await YJ.call('saveProjectAs',{state});
            if (res?.cancelled) return;
            if (!res?.key || res.key===D.key) throw Error('未能创建不同位置的副本。');
            window.AIUI?.invalidate();
            tools.invalidate();
            refinement=null;
            projectGen++;
            D.ready=true;D.name=res.name;D.key=res.key;written=revision;savedState=state;
            printUI.update();renderPanel();status('已另存工程');
            toast('已另存副本，请在副本中重新预览。');
          });
        });
    }
    async function recover(b,idx,resultDigest) {
      try {
        const ack=await YJ.call('localCancel',b);
        if (ack?.ok!==true || !tools.sameBinding(b,ack) || !D.key) throw Error('无法核对提交状态。');
        const res=await YJ.call('openProject',{key:D.key});
        if (res?.cancelled || !res?.state) throw Error('无法读取活动工程。');
        const row=res.state.photos?.find(q=>q.id===p.id);
        if (row?.idx===idx && row.log?.[idx]?.pro?.localResult?.resultDigest===resultDigest) return true;
        restore(res);
        toast('已从工程重新读取记录，请核对当前步骤。');
      } catch {
        D.broken=true;clearTimeout(saveTimer);
        status('本地结果保存状态待确认',true);renderHeader();
        toast('请重新打开工程核对本地结果的保存状态。');
      }
      return false;
    }
    async function apply(ticket,beforeInstall) {
      const replyError=reply=>tools.checkedError(reply,ticket.binding);
      try {
        return await busy('正在保存本地结果…',async()=>{
          await flush();
          if (!isCurrent() || readOnly()) return tools.error('STALE');
          const b=ticket.binding;
          const reply=await YJ.call('localApply',{...b,previewId:ticket.previewId});
          if (reply?.ok!==true) return replyError(reply);
          const receipt=tools.uuid(reply.receipt) && tools.sameBinding(b,reply) ? {...b,receipt:reply.receipt} : null;
          if (!receipt || !isCurrent() || reply.label!==ticket.label || !tools.checkedResult(reply.localResult,ticket)) {
            if (receipt) await YJ.call('localFinish',{...receipt,accept:false});
            return tools.error('INVALID');
          }
          const {localResult,label}=reply;
          let state,idx;
          try {
            const position=savedState?.photos.findIndex(q=>q.id===p.id)??-1;
            const row=savedState?.photos[position];
            if (!row || savedState.curId!==p.id || row.idx!==baseIdx) throw Error('工程保存状态已改变。');
            const log=[...row.log.slice(0,baseIdx+1),{v:YJ.zero(),layer:null,pro:{localResult},name:label}];
            if (log.length>300) log.splice(1,1);
            idx=log.length-1;
            // Native compares the complete saved state, including inactive photos and view settings.
            const photos=savedState.photos.slice();
            photos[position]={...row,log,idx,points:[],layers:[],masks:[]};
            state={...savedState,photos};
          } catch {
            await YJ.call('localFinish',{...receipt,accept:false});
            return tools.error('INVALID');
          }
          const resultDigest=localResult.resultDigest;
          const request={...receipt,accept:true,state};
          const valid=ack=>ack?.ok===true && tools.sameBinding(b,ack) && ack.accepted===true &&
            ack.idx===idx && ack.resultDigest===resultDigest;
          let ack;
          for (let attempt=0;attempt<2;attempt++) {
            let deadline;
            try {
              ack=await Promise.race([YJ.call('localFinish',request),new Promise((_,reject)=>{
                deadline=setTimeout(()=>reject(Error('local receipt timeout')),8000);
              })]);
              if (valid(ack) || ack?.ok===false && tools.sameBinding(b,ack)) break;
            } catch {} finally {clearTimeout(deadline);}
          }
          if (!valid(ack)) {
            if (ack?.ok===false && tools.sameBinding(b,ack)) return replyError(ack);
            if (!await recover(b,idx,resultDigest) || !isCurrent()) return tools.error('STALE');
            ack={...b,ok:true,accepted:true,idx,resultDigest};
          }
          const next={v:YJ.zero(),layer:null,pro:{localResult:clone(localResult)},name:label};
          const log=[...p.log.slice(0,p.idx+1),next];
          if (log.length>300) log.splice(1,1);
          p.log=log;p.idx=log.length-1;syncSlots(p,next.pro);
          refinement=mode==='ai' && ticket.planId && tools.uuid(ack.refineId) ?
            {id:ack.refineId,plan:ticket.plan,p,projectEpoch,history:next,until:Date.now()+120000,
              anchor:ticket.anchor??{v:history.v,pro:history.pro??{}}} : null;
          // The receipt has been consumed. Clear the preview before re-mounting the new history.
          beforeInstall?.();
          p.analysis=p.analysisP=p.analysisKey=p.analysisPKey=null;
          p.tpx=null;p.tkey='';S.live=null;S.hold=false;S.view='after';
          written=revision;savedState=state;clearNative(p);invalidateEffect();refresh(false);
          status('已自动保存');toast('已应用。按 ⌘Z 可撤销。');
          return ack;
        });
      } catch { return tools.error('INVALID'); }
    }
    return {isCurrent,readOnly,binding,prepare,offerCopy,apply};
  }

  function clearInstructionLocal() {
    instructionLocal?.drop();
    instructionLocal=null;
    refinement=null;
  }
  function localInstruction(p,history,baseIdx,epoch) {
    if (instructionLocal?.matches(p,history,epoch)) return instructionLocal.api;
    const tools=window.LocalTools;
    if (!tools) return;
    instructionLocal?.drop();
    const tx=localTransaction(p,history,baseIdx,epoch,'ai');
    const {isCurrent}=tx;
    const stage=$('photo'), effect=$('effect'), split=$('split');
    const view=document.createElement('div'), faceLayer=tools.faceOverlay(stage);
    view.className='yj-local-compare yj-instruction-compare';view.hidden=true;view.setAttribute('aria-hidden','true');
    stage.querySelector('#line').before(view);
    let job, preview, diagnostic=[], applying=false, deadline, regionSeq=0, alive=true;
    const matches=(q,step,gen)=>alive && q===p && step===history && gen===epoch;
    const active=()=>alive && isCurrent();
    const validRefinement=()=>refinement?.p===p && refinement.history===history &&
      refinement.projectEpoch===epoch && Date.now()<refinement.until ? refinement : null;
    const sync=()=>{
      if (!preview) return;
      const original=S.hold || S.view==='orig';
      const dual=!S.hold && S.view==='dual';
      const {beforeImage,afterImage}=preview;
      beforeImage.hidden=!original && !dual;afterImage.hidden=original;
      afterImage.style.clipPath=dual?effect.style.clipPath:'';
      beforeImage.style.clipPath=dual?'inset(0 '+(100-Number(split.value))+'% 0 0)':'';
    };
    const observer=new MutationObserver(sync);
    observer.observe(effect,{attributes:true,attributeFilter:['style','class']});
    split.addEventListener('input',sync);
    function clearView() {
      ++regionSeq;preview=null;clearTimeout(deadline);
      view.hidden=true;view.replaceChildren();diagnostic=[];faceLayer.show([]);
    }
    function cancel() {
      if (applying) return Promise.resolve(tools.error('BUSY'));
      const old=job;
      job=null;clearView();
      if (!old?.sent) return Promise.resolve({ok:true,cancelled:true});
      return tools.cancelNative(old.binding).then(ok=>ok?{...old.binding,ok:true,cancelled:true}:tools.error('RELEASE'));
    }
    const expire=()=>{
      clearTimeout(deadline);deadline=setTimeout(()=>void cancel(),120000);
    };
    const current=a=>active() && a===job;
    const context=()=>{
      const previous=job?.ready?.plan && !applying ? job.ready.plan : validRefinement()?.plan;
      const anchor=job?.anchor ?? validRefinement()?.anchor;
      const facts=localTargetFacts(p);
      const mask=tools.planMask(p,history,epoch);
      return clone({v:anchor?.v??history.v,pro:anchor?.pro??history.pro??{},faces:facts.faces.map(f=>f.label),
        persons:facts.persons.map(f=>f.label),background:facts.background,...mask,...(previous?{previous}:{})});
    };
    function showCopy(result) {
      if (result.code==='COPY_REQUIRED' && active()) tx.offerCopy();
      return result;
    }
    async function preparePlan(input,refine) {
      if (!active() || applying || tx.readOnly() || !tools.localSpec()) return tools.error('STALE');
      if (tools.isHigh(p.meta)) return tools.error('HIGH_DEPTH');
      const {text,candidate,focusStep}=input??{};
      if (typeof text!=='string' || !text.trim() || text.length>1000 || Array.from(text).length>500) return tools.error('INVALID');
      const prior=refine && job?.ready ? job : null;
      const saved=refine && !prior ? validRefinement() : null;
      const old=job;
      const released=prior ? Promise.resolve({ok:true,cancelled:true}) : cancel();
      const b=tx.binding();
      const next={binding:b,anchor:prior?.anchor??saved?.anchor??{v:history.v,pro:history.pro??{}},sent:false};
      job=next;clearView();
      try {
        if (!(await released).cancelled || !prior && !await tools.release()) {
          if (current(next)) job=null;
          return tools.error('RELEASE');
        }
        if (!current(next)) return tools.error('STALE');
        await tx.prepare();
        if (!current(next)) return tools.error('STALE');
        const pixels=candidate?.steps?.filter(step=>step.task==='denoise'||step.task==='restore')??[];
        const mask=pixels.length ? tools.planMask(p,history,epoch) : null;
        const opts=prior?{priorPlanId:prior.ready.planId}:saved?{refineId:saved.id}:mask?{
          ...mask,selection:pixels.some(step=>step.params.scope==='selection')?mask.selection:{},
          featherPx:pixels.some(step=>step.params.scope==='selection')?mask.featherPx:0,
        }:{};
        if ((prior || saved) && Number.isInteger(focusStep)) opts.focusStep=focusStep;
        next.a={...b,v:history.v,pro:history.pro??{}};next.sent=true;
        const reply=await YJ.call('localPlan',{...next.a,text,candidate:candidate??{},...opts});
        if (!current(next)) return tools.error('STALE');
        if (saved) refinement=null;
        if (reply?.ok!==true) {
          const failure=tools.checkedError(reply,b);
          await cancel();return showCopy(failure);
        }
        if (!tools.sameBinding(b,reply)) {await cancel();return tools.error('INVALID');}
        if (reply.status==='ready' && tools.uuid(reply.planId) && comparable(reply.plan)===comparable(candidate)) {
          next.ready=reply;expire();return reply;
        }
        await cancel();
        return ['clarify','empty','conflict','unsupported'].includes(reply.status) &&
          Array.isArray(reply.steps) && !reply.steps.length && !Object.hasOwn(reply,'planId') ?
          reply:tools.error('INVALID');
      } catch {
        if (current(next)) {
          if (!next.sent && old?.sent) void tools.cancelNative(old.binding);
          await cancel();
        }
        return tools.error('INVALID');
      }
    }
    async function startPreview(planId) {
      const run=job;
      if (!current(run) || !run?.ready || run.started || applying || run.ready.planId!==planId) return tools.error('STALE');
      run.started=true;clearTimeout(deadline);
      try {
        const {plan}=run.ready, b=run.binding;
        const reply=await YJ.call('localPreview',{...run.a,planId,plan});
        if (!current(run)) return tools.error('STALE');
        if (reply?.ok!==true) {
          const failure=tools.checkedError(reply,b);
          if (failure.code==='COPY_REQUIRED') {await cancel();return showCopy(failure);}
          const markers=failure.details?.autoFaceOverlapPixels && !failure.details.editable?[failure.details]:[];
          await cancel();if (active() && !job) {diagnostic=markers;faceLayer.show(markers);}
          return failure;
        }
        if (comparable(reply.plan)!==comparable(plan)) throw Error('different plan');
        const decoded=await tools.checkedPreview(reply,b,plan.steps,planId);
        if (!current(run)) return tools.error('STALE');
        preview={...decoded,binding:b,steps:plan.steps,anchor:run.anchor};
        view.replaceChildren(decoded.beforeImage,decoded.afterImage);view.hidden=false;
        S.view='dual';S.hold=false;renderHeader();paint();sync();expire();
        return reply;
      } catch {
        if (current(run)) await cancel();
        return tools.error('INVALID');
      }
    }
    async function region(previewId,rect) {
      const ticket=preview, seq=++regionSeq;
      if (!active() || !ticket || ticket.previewId!==previewId || applying || !Array.isArray(rect) ||
          rect.length!==4 || !rect.every(Number.isInteger)) return tools.error('STALE');
      const [x,y,w,h]=rect;
      if (x<0 || y<0 || w<1 || h<1 || w>1024 || h>1024 || x+w>ticket.width || y+h>ticket.height)
        return tools.error('INVALID');
      try {
        const res=await YJ.call('localPreview',{...ticket.binding,previewId,region:rect});
        if (res?.ok!==true) return tools.checkedError(res,ticket.binding);
        if (!tools.sameBinding({...ticket.binding,previewId},res) || comparable(res.region)!==comparable(rect)) throw Error('region');
        const imgs=await Promise.all([tools.image(res.before),tools.image(res.after)]);
        if (imgs.some(img=>img.naturalWidth!==w || img.naturalHeight!==h)) throw Error('region size');
        return active() && ticket===preview && seq===regionSeq ? res:tools.error('STALE');
      } catch {return tools.error('INVALID');}
    }
    async function apply(previewId) {
      if (!active() || applying || !preview || preview.previewId!==previewId) return tools.error('STALE');
      const ticket=preview;
      applying=true;clearTimeout(deadline);
      try {
        const result=await tx.apply(ticket,()=>{job=null;clearView();});
        if (!result.ok && active()) {
          applying=false;
          await cancel();
          return showCopy(result);
        }
        return result;
      } finally { applying=false; }
    }
    function historySummary() {
      const r=history.pro?.localResult;
      return active() && p.idx>0 && r?.version===2 && r.kind==='enhance' &&
        p.log[p.idx-1]?.pro?.localResult?.resultDigest!==r.resultDigest ?
        {idx:p.idx,label:history.name,steps:clone(r.steps)}:null;
    }
    async function requestUndo() {
      if (!historySummary() || applying || tx.readOnly()) return {ok:false};
      if (!(await cancel()).cancelled || !historySummary()) return {ok:false};
      jump(p.idx-1);return {ok:true};
    }
    function drop() {
      if (!alive) return;
      void cancel();alive=false;
      observer.disconnect();split.removeEventListener('input',sync);
      view.remove();faceLayer.remove();
    }
    const refine=(input)=>preparePlan(input,true);
    const api={context,plan:input=>preferLocalRefinement(input?.text)?refine(input):preparePlan(input,false),
      preview:startPreview,region,apply,cancel,undo:requestUndo,history:historySummary,
      showProtection:(show=true)=>{
        if (active()) faceLayer.show(show?(preview?.details??diagnostic):[]);
      }};
    instructionLocal={matches,drop,api};
    return api;
  }
  const preferLocalRefinement = text => /^(?:再?(?:弱|强|轻|重)一点|改成[+−-]?\d+(?:\.\d+)?|和刚才一样|只处理右(?:边|侧|面)那个人)$/.test(
    String(text??'').normalize('NFKC').replace(/\s+/g,'').replace(/[。!?]+$/,''));
  function mountLocal(panel,p,top) {
    const history=st(p), baseIdx=p.idx, projectEpoch=projectGen;
    const transaction=localTransaction(p,history,baseIdx,projectEpoch,'local');
    window.LocalTools.mount({
      p,history,baseIdx,projectEpoch,panel,photoEl:$('photo'),hintEl:$('hint'),isCurrent:transaction.isCurrent,setHint,toast,transaction,
      view:()=>S.hold?'orig':S.view, restoreView:()=>paint(),
      exclusive:(label,fn)=>busy(label,async()=>{await flush();return fn();}),
      showAfter:()=>{S.view='after';S.hold=false;renderHeader();paint();},
      showOriginal:show=>{if (show || S.view==='orig') {S.view=show?'orig':'after';S.hold=false;renderHeader();paint();}},
      watermark:()=>!!S.watermark,readOnly:transaction.readOnly,prepare:transaction.prepare,
      jump:mode=>{S.mode=mode;renderHeader();renderNav();renderPanel(true);paint();},
      async identify() {await analyzePhoto(p);return localTargetFacts(p);},
    });
    panel.scrollTop=top;
  }
  let stickerNoticeObserver;
  function panelStickerNotice(panel,text) {
    const notice=document.createElement('p');
    notice.className='notice';
    notice.textContent=text;
    const insert=()=>{if (!panel.contains(notice)) panel.prepend(notice);};
    insert();
    stickerNoticeObserver=new MutationObserver(insert);
    stickerNoticeObserver.observe(panel,{childList:true});
  }
  function renderPanel(resetScroll) {
    stickerNoticeObserver?.disconnect();
    ++styleMount;
    if (colorTrial && !colorCurrent(colorTrial)) discardColor(false);
    if (!styleTrial?.color) clearTrial();
    if (S.mode !== 'style' || !photo() || photo().missing || photo().pending) window.StyleUI?.leave?.();
    const panel = $('panel');
    const a = document.activeElement;
    const key = a && panel.contains(a) ? a.dataset.f : null;
    const top = resetScroll ? 0 : panel.scrollTop;
    const p = photo();
    const guarded = guardOn(p);
    watermarkError='';
    if (guarded || S.mode !== 'pro' || !p || p.missing || p.pending) window.ProUI?.leave();
    if (guarded || S.mode !== 'portrait' || !p || p.missing || p.pending) window.PortraitUI?.leave();
    if (S.mode !== 'layers' || !p || p.missing || p.pending) window.LayersUI?.leave();
    if (guarded || S.mode !== 'extend' || !p || p.missing || p.pending) window.ExtendUI?.leave?.();
    if (guarded || (S.mode !== 'layers' && S.mode !== 'extend') || !p || p.missing || p.pending) setBackdrop('none');
    if (guarded || S.mode !== 'ai' || !p || p.missing || p.pending) window.AIUI?.leave();
    if (guarded || S.mode !== 'ai' || !p || p.missing || p.pending) clearInstructionLocal();
    if (guarded || S.mode !== 'ai-gen' || !p || p.missing || p.pending) window.AIGenUI?.leave?.();
    if (S.mode !== 'local' || !p || p.missing || p.pending) window.LocalTools?.leave();
    syncLocalDamage(p);
    if (S.mode !== 'tether') tetherUI.leave();
    if (S.mode !== 'print') printUI.leave();
    $('printStage').parentElement.classList.toggle('print-mode', S.mode === 'print');
    if (S.mode === 'tether' || S.mode === 'print') {
      if (S.mode === 'tether') tetherUI.mount(panel);
      else printUI.mount(panel,S.printSettings);
      panel.scrollTop = top;
      paint();
      return;
    }
    setHTML(panel, panelHTML());
    if (guarded && S.mode !== 'layers') {
      panel.scrollTop = top;
      paint();
      return;
    }
    if (S.mode==='watermark' && p && !p.missing && !p.pending) {
      window.WatermarkUI.mount({panel,html,setHTML,saved:S.watermark,broken:D.broken,missing:id=>missingBackgrounds.has(id),
        importImage:ref=>pickBackground(ref,'水印图片'),
        change:(mark,error)=>{
          watermarkError=error;
          if(!error) { S.watermark=mark;dirty(); }
          paint();
        }});
      panel.scrollTop=top;paint();return;
    }
    if (S.mode === 'style' && p && !p.missing && !p.pending) {
      mountStyles(panel,p,top);
      return;
    }
    if (S.mode === 'pro' && p && !p.missing && !p.pending) {
      window.ProUI.mount({panel,p,state:clone({...st(p),pro:st(p).pro||{}}),dirty,toast,
        live:(pro,v)=>{ if(photo()===p) scheduleNative(p,v||st(p).v,pro); },
        commit:(label,pro,v)=>{
          if(photo()!==p) return;
          commit(p,label,{...st(p),v:v||st(p).v,pro:clone(pro||{})});
        }
      });
      panel.scrollTop = top;
      paint();
      return;
    }
    if (S.mode === 'portrait' && p && !p.missing && !p.pending && window.PortraitUI) {
      window.PortraitUI.mount({
        panel, stage: $('stage'), photoEl: $('photo'), p,
        state: clone({ ...st(p), pro: st(p).pro || {} }),
        analysis: (p.analysis && !p.analysis._compact) ? p.analysis : null,
        analyze: () => analyzePhoto(p),
        live: (pro, v) => { if (photo() === p) scheduleNative(p, v || st(p).v, pro); },
        commit: (label, pro, v) => { if (photo() === p) commit(p, label, { ...st(p), v: v || st(p).v, pro }); },
        dirty, toast, geometry: GEOM,
      });
      panel.scrollTop = top;
      paint();
      return;
    }
    if (S.mode === 'layers' && p && !p.missing && !p.pending && window.LayersUI) {
      window.LayersUI.mount({
        panel, stage: $('stage'), photoEl: $('photo'), p,
        state: clone({ ...st(p), pro: st(p).pro || {} }),
        analysis: (p.analysis && !p.analysis._compact) ? p.analysis : null,
        analyze: () => analyzePhoto(p),
        live: (pro, v) => { if (photo() === p) scheduleNative(p, v || st(p).v, pro); },
        commit: (label, pro, v) => { if (photo() === p) commit(p, label, { ...st(p), v: v || st(p).v, pro }); },
        dirty, toast, geometry: GEOM, setBackdrop,
        backgrounds, missingBackgrounds, broken:()=>!!D.broken,
        importBackground:()=>pickBackground(null), relinkBackground:asset=>pickBackground(asset),
        openMaterials:()=>openMaterials('background'), initialCutout: materialCutout === p,
        restricted:guarded?(hpGuardOn(p)?'高精度照片（HEIC、TIFF 或 RAW）可添加贴纸。局部图层和抠图换底暂不可用，也不会悄悄降为 8 位。':
          '扩图后可编辑贴纸。请先关闭扩图，再使用局部图层或抠图换底。'):'',
        stickers:stickerContext(p),initialSticker:materialStickerSelection,
      });
      materialCutout = null;
      materialStickerSelection = null;
      panel.scrollTop = top;
      paint();
      return;
    }
    if (S.mode === 'extend' && p && !p.missing && !p.pending && window.ExtendUI) {
      window.ExtendUI.mount({
        panel, stage: $('stage'), photoEl: $('photo'), p,
        state: clone({ ...st(p), pro: st(p).pro || {} }),
        analysis: (p.analysis && !p.analysis._compact) ? p.analysis : null,
        analyze: () => analyzePhoto(p),
        live: (pro, v) => { if (photo() === p) scheduleNative(p, v || st(p).v, pro); },
        commit: (label, pro, v) => {
          if (photo() !== p) return false;
          return commit(p, label, { ...st(p), v: v || st(p).v, pro: clone(pro || {}) });
        },
        dirty, toast, broken: () => !!D.broken,
        isCurrent: () => photo() === p && S.mode === 'extend',
        setBackdrop, backgrounds, missingBackgrounds,
        importBackground: () => pickBackground(null),
        relinkBackground: asset => pickBackground(asset),
        undo, geometry: GEOM,
        previewExpand: async () => null,
      });
      panel.scrollTop = top;
      paint();
      return;
    }
    if (S.mode === 'ai' && p && !p.missing && !p.pending && window.AIUI) {
      const mountedIdx = p.idx, history = st(p), mountedEpoch = projectGen;
      window.AIUI.mount({
        panel, stage: $('stage'), photoEl: $('photo'), p,
        state: clone({ ...st(p), pro: st(p).pro || {} }),
        local: localInstruction(p,history,mountedIdx,mountedEpoch),
        baseIdx: mountedIdx, history, projectEpoch:mountedEpoch, openCenter:openAICenter,
        analysis: (p.analysis && !p.analysis._compact) ? p.analysis : null,
        analyze: () => analyzePhoto(p),
        previewStep: (v, pro) => requestPreview({ id:p.id,v:clampV(v||st(p).v),pro:pro||{},...(usePreviewOptions(pro)?previewOptions():{}) },()=>{if(photo()!==p)throw Error('照片已切换');}),
        previewInpaint: (req) => YJ.call('previewInpaint', {
          id: p.id,
          v: clampV(req.v || st(p).v),
          pro: req.pro || {},
          target: req.target || [],
          protect: req.protect || [],
          protectPoints: req.protectPoints || [],
          allowFaces: req.allowFaces || [],
          usePersonMask: !!req.usePersonMask,
        }),
        commit: (label, pro, v) => {
          if (photo() !== p || st(p) !== history || projectGen !== mountedEpoch) return false;
          return commit(p, label, { ...st(p), v: v || st(p).v, pro: clone(pro || {}) });
        },
        jumpMode: (mode) => {
          if (!['quick','color','pro','portrait','layers','extend','ai','filter','history'].includes(mode)) return;
          S.mode = mode;
          refresh();
        },
        isCurrent: () => photo() === p && p.idx === mountedIdx && st(p) === history && projectGen === mountedEpoch && S.mode === 'ai',
        broken: () => !!D.broken,
        dirty, toast, geometry: GEOM,
      });
      panel.scrollTop = top;
      paint();
      return;
    }
    if (S.mode === 'local' && p && !p.missing && !p.pending && window.LocalTools) {
      mountLocal(panel,p,top);
      if (window.StickersUI.list(st(p).pro).length)
        panelStickerNotice(panel,'应用本地处理后，贴纸保留在处理前的历史步骤。可按 ⌘Z 返回。');
      paint();
      return;
    }
    if (S.mode === 'ai-gen' && p && !p.missing && !p.pending && window.AIGenUI) {
      const mountedIdx = p.idx, history = st(p), mountedEpoch = projectGen;
      const stickers=window.StickersUI.list(history.pro);
      invalidateEffect();
      frameKey = '';
      window.AIGenUI.mount({
        panel, stage: $('stage'), photoEl: $('photo'), p,
        state: clone({...history,pro:window.StickersUI.withList(history.pro,[])}),
        baseIdx: mountedIdx, history, projectEpoch: mountedEpoch,
        openMaterials:()=>openMaterials('reference',true),
        analyze: () => analyzePhoto(p),
        commit: (label, pro, v) => {
          if (photo() !== p || p.idx !== mountedIdx || st(p) !== history || projectGen !== mountedEpoch) return false;
          const generated = pro?.generated;
          if (!generated) return false;
          p.analysis = null;
          p.analysisKey = null;
          p.analysisP = null;
          p.analysisPKey = null;
          return commit(p, label, { ...st(p), v: v || YJ.zero(), pro: window.StickersUI.withList({generated:clone(generated)},stickers) });
        },
        isCurrent: () => photo() === p && p.idx === mountedIdx && st(p) === history && projectGen === mountedEpoch && S.mode === 'ai-gen',
      });
      if (stickers.length)
        panelStickerNotice(panel,'贴纸会保留为独立图层。发送给生成模型的图像不含贴纸。');
      panel.scrollTop = top;
      paint();
      return;
    }
    panel.scrollTop = top;
    if (key) {
      const el = panel.querySelector(`[data-f="${CSS.escape(key)}"]`);
      if (el && !el.disabled) el.focus({ preventScroll: true });
    }
    updateColorBar();
    watchPresetThumbnails(p);
    drawPanelCanvases();
  }

  function panelHTML() {
    const p = photo();
    if(p?.missing) return html`<h2>原件缺失</h2><p class="lead">${p.name} 已移动、改名或内容变更。找到相同内容的文件才能继续。</p><button class="main" data-act="relink">重新定位原件…</button>`;
    if(p?.pending) return html`<h2>正在载入原片</h2><p class="lead">照片数量较多，正在后台分批载入「${p.name}」的预览。</p>`;
    if(hpGuardOn(p)) return html`<h2>${S.mode === 'extend' ? '扩图与换装' : COORD_MODE_NAMES[S.mode]}</h2><div class="panel-empty"><p class="notice warn">这张是高精度照片（HEIC、TIFF 或 RAW）。本版高精度链路只支持基础调整，此工具暂不可用，也不会悄悄降为 8 位代替。可以在快修、调色、滤镜里继续调整；需要此功能请改用 JPEG 或 PNG 版本。</p><button type="button" class="main" data-act="mode" data-m="quick">回到快修</button></div>`;
    if(expandGuardOn(p)) return html`<h2>${COORD_MODE_NAMES[S.mode] || '工具'}</h2><div class="panel-empty"><p class="notice warn">当前照片已启用扩图，为避免画笔与保护点错位，请先关闭扩图或放弃扩图后再使用本工具。</p><button type="button" class="main" data-act="mode" data-m="extend">前往扩图</button></div>`;
    if(S.mode==='pro') return p?'':needPhoto('专业');
    if(S.mode==='portrait') return p?'':needPhoto('人像精修');
    if(S.mode==='layers') return p?'':needPhoto('图层与抠图');
    if(S.mode==='watermark') return p?'':needPhoto('水印');
    if(S.mode==='extend') return p?'':needPhoto('扩图与换装');
    if(S.mode==='style') return p?'':needPhoto('个人风格');
    if(S.mode==='ai') return p?'':needPhoto('AI 中文指令');
    if(S.mode==='ai-gen') return p?'':needPhoto('生成式修图');
    if(S.mode==='local') return p?'':needPhoto('本地AI');
    if (S.mode === 'color') return html`${hpNotice(p)}${colorHTML(p)}`;
    if (S.mode === 'filter') return html`${hpNotice(p)}${filterHTML(p)}`;
    if (S.mode === 'history') return historyHTML(p);
    return html`${hpNotice(p)}${quickHTML(p)}`;
  }
  const needPhoto = title => html`<h2>${title}</h2><div class="panel-empty"><p>先打开照片，再在这里调整。</p><button type="button" class="main" data-act="open">打开照片…</button></div>`;

  function sliderHTML(i, v) {
    const x = v[i], U = UNIT[i], name = NAMES[i], pos = (x + 100) / 2;
    return html`<div class="slider${x !== 0 ? ' changed' : ''}">
      <div class="slabel"><label for="s${i}">${name}</label><span class="sp"></span>
        <input class="num" type="number" id="n${i}" data-f="n${i}" data-num="${i}" aria-label="${name}数值" inputmode="decimal"
          min="${(-100 * U.f).toFixed(U.d)}" max="${(100 * U.f).toFixed(U.d)}" step="${U.f}" value="${disp(i, x)}">${U.u ? html`<span class="unit">${U.u}</span>` : ''}
        <button type="button" class="reset" data-act="reset" data-i="${i}" data-f="r${i}" title="${name}归零" aria-label="${name}归零">↺</button>
      </div>
      <input type="range" id="s${i}" data-f="s${i}" data-s="${i}" min="-100" max="100" step="1" value="${x}" style="--lo:${Math.min(50, pos)}%;--hi:${Math.max(50, pos)}%" aria-valuetext="${signed(i, x)}">
    </div>`;
  }
  function layerHTML(L) {
    return html`<div class="activefx">
      <div class="row"><span class="fx-title" title="${L.title}">滤镜 · ${L.title}</span><span class="sp"></span><button type="button" class="small ghost" data-act="remove-layer" data-f="rmlayer">移除滤镜</button></div>
      <div class="slabel"><label for="mix">强度</label><span class="sp"></span><output id="mixOut" for="mix">${L.mix}%</output></div>
      <input type="range" id="mix" data-f="mix" min="0" max="100" step="1" value="${L.mix}" style="--lo:0%;--hi:${L.mix}%">
      <p class="tiny" style="margin-top:6px">0% 回到套用前，100% 为滤镜目标值。切换滤镜从同一基准开始，不会叠加。</p>
    </div>`;
  }
  function presetsHTML(p, s) {
    return html`<div class="presets">${LOOKS.map((L, k) => {
      const on = !!s.layer && s.layer.title === L.name;
      return html`<button type="button" class="preset${on ? ' on' : ''}" data-act="preset" data-n="${k}" data-f="preset${k}" aria-pressed="${String(on)}">
        <span class="pv"><img src="${p.thumb}" alt=""><canvas data-look="${k}"></canvas></span><span>${L.name}</span></button>`;
    })}</div>`;
  }

  function quickHTML(p) {
    if (!p) return needPhoto('一键快修');
    const s = st(p);
    return html`<h2>一键快修</h2>
      <p class="lead">选一种风格，再按需要调强度或微调。</p>
      <div id="colorTrialHost"></div>
      ${presetsHTML(p, s)}
      <button type="button" class="wide" data-act="more-presets">更多专业预设 →</button>
      <div class="committed-layer">${s.layer ? layerHTML(s.layer) : ''}</div>
      <h3>基础调整</h3>
      ${BASIC.map(i => sliderHTML(i, s.v))}
      <hr>
      <button type="button" class="wide" data-act="mode" data-m="color">更多光线与颜色 →</button>
      <div class="notice">快修与调色共用同一套数值。拖动滑杆从按下到松手只记一步。</div>`;
  }

  function colorHTML(p) {
    if (!p) return needPhoto('调色');
    const s = st(p);
    return html`<div class="row"><h2>调色</h2><span class="sp"></span><button type="button" class="small" data-act="reset-all" data-f="resetall" ${IDS.some(i => s.v[i] !== 0) ? '' : 'disabled'}>全部归零</button></div>
      <p class="lead">可直接输入数值。双击滑杆或点 ↺ 单项归零。</p>
      ${s.layer ? html`<div class="notice">当前有滤镜「${s.layer.title}」，强度 ${s.layer.mix}%。在这里手动改数值后，滤镜会按当前结果固定，可撤销恢复。</div>` : ''}
      ${GROUPS.map(([t, a]) => html`<h3>${t}</h3>${a.map(i => sliderHTML(i, s.v))}`)}`;
  }

  function professionalHTML(p) {
    const all = window.YJPresets || [];
    const names = ['全部',...new Set(all.map(x=>x.category)),'收藏'];
    const q = presetQuery.trim().toLowerCase();
    const visible = all.filter(x => (presetCategory === '全部' || x.category === presetCategory ||
      (presetCategory === '收藏' && D.meta.favorites.includes(x.look.name))) &&
      (!q || [x.look.name,x.category,x.purpose].some(v=>v.toLowerCase().includes(q))));
    return html`<h3>专业预设</h3>
      <input type="search" id="presetSearch" data-f="presetSearch" maxlength="64" placeholder="搜索预设" aria-label="搜索预设" value="${presetQuery}">
      <div class="chips">${names.map(name=>html`<button type="button" class="chip" aria-pressed="${presetCategory === name}" data-act="preset-category" data-category="${name}">${name}</button>`)}</div>
      ${precisionColor(p) ? html`<p class="notice">高精度照片可使用基础风格。专业预设需 8 位照片。</p>` : ''}
      <div class="pro-preset-grid">${visible.map(({id,look,purpose})=>html`<div class="pro-preset-card">
        <button type="button" data-act="professional-preset" data-id="${id}" data-f="${id}"
          title="${purpose}" ${!eligible(p) || precisionColor(p) ? 'disabled' : ''}>
          ${p ? html`<img alt="" src="${p.thumb}" data-preset-thumb="${id}">` : ''}
          <span class="pro-preset-label">${look.name}</span><small data-preset-status="${id}"></small>
        </button>
        <button type="button" class="pro-preset-star" data-act="preset-star" data-id="${id}" data-f="star-${id}"
          aria-label="收藏${look.name}" aria-pressed="${D.meta.favorites.includes(look.name)}">${D.meta.favorites.includes(look.name) ? '★' : '☆'}</button>
      </div>`)}</div>
      ${visible.length ? '' : html`<p class="tiny">没有符合条件的预设。</p>`}`;
  }
  function filterHTML(p) {
    const s = p ? st(p) : null;
    const lib = S.lib;
    return html`<h2>滤镜</h2><div id="colorTrialHost"></div>
      <button class="wide" style="margin-top:10px" data-act="library">预设库与 LUT…</button>
      <button class="wide" data-act="materials" data-kind="recipe">从本地素材中心选…</button>
      <p class="lead">从参考图估算光色，或套用保存好的配方。</p>
      <button type="button" class="main wide" data-act="reference" data-f="ref" ${p ? '' : 'disabled'}>选择参考图提取…</button>
      <div class="row deepRow"><button class="small" data-act="pair" ${p?'':'disabled'}>前后双图反推…</button><button class="small" data-act="adapt" ${p?'':'disabled'}>自适应追色…</button></div>
      ${s && s.layer ? layerHTML(s.layer) : html`<p class="tiny" style="margin-top:8px">${p ? '套用后可以调强度，再次套用不会叠加。' : '打开照片后才能提取和套用。'}</p>`}
      ${professionalHTML(p)}
      ${LOOKS.length ? html`<h3>基础风格</h3><div class="chips">${LOOKS.map((L, k) => html`<button type="button" class="chip${s && s.layer && s.layer.title === L.name ? ' on' : ''}" data-act="preset" data-n="${k}" data-f="chip${k}" ${p ? '' : 'disabled'}>${L.name}</button>`)}</div>` : ''}
      <hr>
      <div class="row"><h3 style="margin:0">我的配方 · ${lib.length}</h3><span class="sp"></span><button type="button" class="small" data-act="lib-import" data-f="libimport">导入配方…</button></div>
      <button type="button" class="wide" style="margin-top:10px" data-act="lib-save" data-f="libsave" ${p ? '' : 'disabled'}>保存当前配方…</button>
      ${lib.length ? lib.map((L, j) => html`<div class="libitem${S.libNew.has(L.name) ? ' new' : ''}">
          <button type="button" class="apply" data-act="lib-apply" data-n="${j}" data-f="lib${j}" title="套用「${L.name}」" ${p ? '' : 'disabled'}><span class="lname">${L.name}</span><span class="lsum">${L.record ? Object.keys(L.record.params).map(k=>colorLabels[k]).join(' · ') : summary(L.v,3)}</span></button>
          <button type="button" class="small" data-act="lib-export" data-n="${j}" data-f="libx${j}" aria-label="导出配方「${L.name}」">导出…</button>
        </div>`)
        : html`<p class="tiny" style="margin-top:10px">还没有配方。调好一张照片后点「保存当前配方」，或导入配方文件。</p>`}
      <div class="notice">配方可保存基础光色、曲线、HSL、细节和色表。只保存勾选的调色组。</div>`;
  }

  function historyHTML(p) {
    const fmtTime = d => pad2(d.getHours()) + ':' + pad2(d.getMinutes());
    return html`<h2>记录</h2>${p?versionsHTML(p):''}
      ${p ? html`<p class="lead">「${p.name}」的编辑步骤。点任意一步回看；回退后再编辑会替换之后的步骤。</p>
        <ol class="history">${p.log.map((s, j) => {
          const lr = s.pro?.localResult;
          const showEdgeStrategy = lr?.kind === 'upscale' && lr.engine === 'model' &&
            lr.algorithm === 'espcn-3x-fp16' && p.log[j - 1]?.pro?.localResult?.resultDigest !== lr.resultDigest;
          const showSteps=lr?.kind==='enhance' && lr.version===2 && Array.isArray(lr.steps) && lr.steps.length>1 &&
            p.log[j-1]?.pro?.localResult?.resultDigest!==lr.resultDigest;
          const stepSummary=showSteps?lr.steps.map(step=>step.task==='adjust'?
            (step.kind.startsWith('portrait-')?'内置人像调整':'内置调色'):window.LocalTools?.labelFor(step)).filter(Boolean).join(' → '):'';
          return html`<li><button type="button" class="step${j === p.idx ? ' on' : ''}${j > p.idx ? ' future' : ''}" data-act="jump" data-n="${j}" data-f="step${j}" ${j === p.idx ? 'aria-current="step"' : ''}><span class="no">${pad2(j + 1)}</span><span>${p.localDamage?.has(s) ? '⚠ ' : ''}${s.name}${showEdgeStrategy ? html`<small class="tiny" style="display:block;white-space:normal">透明边缘使用经典插值</small>` : ''}${stepSummary ? html`<small class="tiny" style="display:block;white-space:normal">${stepSummary}</small>` : ''}</span></button></li>`;
        }).reverse()}</ol>`
        : html`<p class="lead">打开照片后，这里会列出每一步编辑。</p>`}
      <h3>批量同步 · ${S.batches.length}</h3>
      ${S.batches.length ? S.batches.map(b => html`<div class="batch"><div><b>第 ${b.no} 批 · ${b.entries.length} 张 · ${b.label}</b><small title="${b.src}">样片「${b.src}」 · ${fmtTime(b.at)}</small></div>
          ${b.undone ? html`<span class="tag">已撤销</span>` : html`<button type="button" class="small" data-act="batch-undo" data-n="${b.no}" data-f="bu${b.no}">撤销整批</button>`}</div>`)
        : html`<p class="tiny">还没有批量同步。在胶片条勾选照片后点「同步到所选」。</p>`}`;
  }

  async function drawPanelCanvases() {
    const p = photo(); if (!p) return;
    if (!$('panel').querySelector('canvas[data-look]')) return;
    let t;
    try { t = await ensureTpx(p); } catch (e) { return; }
    if (photo() !== p) return;
    const base = curBase(p);
    $('panel').querySelectorAll('canvas[data-look]').forEach(c => {
      const L = LOOKS[Number(c.dataset.look)]; if (!L) return;
      try {
        const lay = YJ.layer(L.name, L.v.slice(), 'all', base.slice());
        if (safeRender(c, t, YJ.blend({ ...lay, mix: 100 }))) c.classList.add('ready');
      } catch (e) { console.error(e); }
    });
  }

  /* ---------- 画布 ---------- */
  function fit() {
    const p = photo(); if (!p) return;
    const box = $('stage'), W = box.clientWidth - 28, H = box.clientHeight - 20;
    if (W <= 0 || H <= 0) return;
    const r = p.outputRatio || p.ratio || (p.width && p.height ? p.width / p.height : 1);
    let w = W, h = w / r;
    if (h > H) { h = H; w = h * r; }
    $('photo').style.width = Math.max(1, Math.floor(w)) + 'px';
    $('photo').style.height = Math.max(1, Math.floor(h)) + 'px';
  }

  function paint() {
    if (S.mode === 'print') {
      $('empty').hidden = $('stage').hidden = true;
      printUI.update();
      return;
    }
    const p = photo();
    $('empty').hidden = !!p || S.photos.length > 0 && false;
    $('stage').hidden = !p;
    if (!p) {
      $('empty').hidden = false;
      setHint(S.photos.length ? '在下方胶片条选择一张照片' : '');
      return;
    }
    if(p.missing) { $('stage').hidden=true; setHint('原件缺失，请在右侧重新定位。'); return; }
    if(p.pending) { $('stage').hidden=true; setHint('正在分批载入原片预览…'); loadPending([p.id]); return; }
    const img = $('base');
    if (img.dataset.id !== String(p.id)) {
      img.dataset.id = String(p.id);
      img.dataset.geometry = '';
      img.alt = p.name;
      img.src = p.src;
      $('effect').classList.add('stale');
      $('after').dataset.id = '';
    }
    fit();
    const orig = S.hold || S.view === 'orig';
    const dual = S.view === 'dual' && !S.hold;
    const cutTrans = isTransparentPhoto(p) || missingBackgrounds.has(imageAsset(st(p).pro)?.id);
    $('effect').style.clipPath = dual ? `inset(0 0 0 ${S.split}%)` : orig ? 'inset(0 0 0 100%)' : 'none';
    $('base').style.visibility = (!orig && !dual && cutTrans && !$('effect').classList.contains('stale')) ? 'hidden' : '';
    $('base').style.clipPath = (dual && cutTrans && !$('effect').classList.contains('stale')) ? `inset(0 ${100 - S.split}% 0 0)` : '';
    $('line').hidden = $('split').hidden = !dual;
    $('line').style.left = S.split + '%';
    $('split').value = String(S.split);
    $('split').style.setProperty('--divider', S.split + '%');
    setHTML($('labels'), S.hold ? html`<span>原图 · 松开返回</span>`
      : dual ? html`<span>原图</span><span>修后</span>`
      : html`<span>${orig ? '原图' : '修后'}</span>`);
    $('hold').classList.toggle('on', S.hold);
    if (styleTrial?.p === p) {
      if (styleTrial.ready) {
        setHTML($('labels'), dual ? html`<span>试用前</span><span>风格预览</span>` : html`<span>${orig ? '试用前' : '风格预览'}</span>`);
        setHint('仅预览 · 应用后才会写入记录和成片');
      } else setHint('正在生成风格预览…');
      return;
    }
    if (watermarkError || usePreviewOptions(st(p).pro)) {
      scheduleNative(p,S.live || st(p).v,st(p).pro || {});return;
    }
    if (p.px) {
      const pro = st(p).pro || {};
      if (Object.keys(pro).length) {
        cancelAnimationFrame(paintTick);
        scheduleNative(p,S.live || st(p).v,pro);
        return;
      }
      if (hpOn(p)) {
        const hv = S.live || st(p).v;
        if (IDS.some(i => hv[i] !== 0)) { cancelAnimationFrame(paintTick); scheduleNative(p, hv, pro); return; }
      }
      clearNative(p);
      cancelAnimationFrame(paintTick);
      paintTick = requestAnimationFrame(() => {
        if (photo() !== p || !p.px) return;
        if (safeRender($('after'), p.px, S.live || st(p).v)) {
          $('after').dataset.id = String(p.id);
          if(S.mode==='pro') window.ProUI?.painted($('after'));
          if(S.mode==='portrait') window.PortraitUI?.painted($('after'));
          if(S.mode==='layers') window.LayersUI?.painted($('after'));
          if(S.mode==='ai') window.AIUI?.painted($('after'));
          if(S.mode==='style') window.StyleUI?.painted?.($('after'));
          $('effect').classList.remove('stale');
          const origNow = S.hold || S.view === 'orig', dualNow = S.view === 'dual' && !S.hold, transNow = isTransparentPhoto(p);
          $('base').style.visibility = (!origNow && !dualNow && transNow) ? 'hidden' : '';
          $('base').style.clipPath = (dualNow && transNow) ? `inset(0 ${100 - S.split}% 0 0)` : '';
        } else {
          setHint('预览渲染失败，可以撤销上一步或重新选择这张照片。');
        }
      });
      if (!$('hint').dataset.err) setHint(stageHint(p));
    } else {
      clearNative(p);
      invalidateEffect();
    }
  }
  function stageHint(p) {
    const s = st(p);
    const missing = missingBackgrounds.get(imageAsset(s.pro)?.id);
    if (missing) return '背景图「'+clean(missing.name,60)+'」缺失，暂显透明底。请在「图层 → 抠图换底」重新定位或替换。';
    if (p.localDamage?.has(s)) return '这一步的本地结果文件损坏，可回到之前的步骤继续编辑。';
    const lead = `第 ${p.idx + 1} 步 · ${s.name}`;
    if (S.hold || S.view === 'orig') return `${lead} · 正在查看原图`;
    if (S.view === 'dual') return `${lead} · 左右拖动白线对比`;
    return `${lead} · 按住「按住看原图」或 \\ 键查看原图`;
  }

  async function loadPx(p) {
    if(p.missing) return;
    if(p.pending) { loadPending([p.id]); return; }
    if (p.px) { touch(p); paint(); return; }
    $('hint').dataset.err = '';
    if (!S.watermark && !st(p).pro?.psdLayers) setHint('正在载入预览…');
    try {
      await ensurePx(p);
      if (photo() === p) paint();
    } catch (e) {
      if (photo() !== p) return;
      if (usePreviewOptions(st(p).pro)) return;
      $('hint').dataset.err = '1';
      setHint(html`预览载入失败：${clean(e.message, 120)}<button type="button" class="small" data-act="retry-px">重试</button>`);
    }
  }

  function select(p,save=true) {
    if (!p) return;
    if (S.curId !== p.id) {
      window.LocalTools?.invalidate();
      clearInstructionLocal();
      window.AIUI?.leave();
      discardColor(false);
      clearTrial();
      clearNative(p);
      invalidateEffect();
      S.curId = p.id; S.live = null; S.hold = false; $('hint').dataset.err = '';
    }
    refresh(save);
    if (p.el) p.el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    loadPx(p);
  }

  /* ---------- 胶片条 ---------- */
  function makeFrame(p) {
    const el = document.createElement('div');
    el.className = 'frame'; el.setAttribute('role', 'listitem'); el.dataset.id = String(p.id);
    const btn = document.createElement('button');
    btn.type = 'button'; btn.className = 'pick'; btn.dataset.act = 'pick'; btn.dataset.id = String(p.id);
    btn.title = p.name; btn.setAttribute('aria-label', p.name);
    const img = document.createElement('img'); img.src = p.thumb; img.alt = ''; img.draggable = false;
    const cv = document.createElement('canvas'); cv.hidden = true;
    const num = document.createElement('span'); num.className = 'num-tag';
    const badge = document.createElement('span'); badge.className = 'badge';
    const fmtTag = document.createElement('span'); fmtTag.className = 'fmt-tag';
    btn.append(img, cv, num, badge, fmtTag);
    const lab = document.createElement('label'); lab.className = 'chk'; lab.title = '勾选（批量同步或导出）';
    const cb = document.createElement('input'); cb.type = 'checkbox'; cb.dataset.check = String(p.id);
    cb.setAttribute('aria-label', '勾选 ' + p.name);
    lab.append(cb);
    const nm = document.createElement('div'); nm.className = 'fname'; nm.textContent = p.name;
    el.append(btn, lab, nm);
    p.el = el; p.ui = { btn, cv, num, badge, cb, fmt: fmtTag };
    return el;
  }
  function updateFrame(p, k) {
    const u = p.ui, cur = p.id === S.curId, e = edited(p);
    p.el.classList.toggle('cur', cur);
    p.el.classList.toggle('checked', p.checked);
    if (cur) u.btn.setAttribute('aria-current', 'true'); else u.btn.removeAttribute('aria-current');
    u.num.textContent = pad2(k + 1);
    p.el.hidden=!visible(p);
    u.badge.textContent = [p.missing?'缺失':p.pending?'载入中':p.failed?'失败':p.review?'待查':e?'已调':'',p.stars?'★'+p.stars:'',p.flag?'⚑':''].filter(Boolean).join(' ');
    u.cb.checked = p.checked;
    const tg = p.missing || p.pending ? '' : FMT.tag(p.meta);
    u.fmt.textContent = p.tether?.simulated ? ['模拟',tg].filter(Boolean).join(' · ') : tg;
    u.fmt.classList.toggle('warn', !!p.tether?.simulated || FMT.isRawPreview(p.meta));
    if (p.tether) {
      u.btn.title = [p.name,p.tether.simulated?'模拟联机':'联机',p.tether.deviceName].filter(Boolean).join(' · ');
      u.btn.setAttribute('aria-label', u.btn.title);
    }
    if(p.missing || p.pending) return;
    const key = e ? JSON.stringify(st(p).v) : '';
    if (key === p.tkey) return;
    p.tkey = key;
    if (!e || hpOn(p)) { u.cv.hidden = true; return; }
    ensureTpx(p).then(t => {
      if (p.tkey !== key) return;
      if (safeRender(u.cv, t, st(p).v)) u.cv.hidden = false;
    }).catch(() => { u.cv.hidden = true; });
  }
  function syncStrip(save = true) {
    const strip = $('strip');
    if (!S.photos.length) {
      setHTML(strip, html`<span class="strip-empty">还没有照片。点「打开照片」导入一张或多张。</span>`);
    } else {
      const empty = strip.querySelector('.strip-empty'); if (empty) empty.remove();
      S.photos.forEach((p, k) => {
        if (!p.el) makeFrame(p);
        if (strip.children[k] !== p.el) strip.insertBefore(p.el, strip.children[k] || null);
        updateFrame(p, k);
      });
      while (strip.children.length > S.photos.length) strip.lastElementChild.remove();
    }
    const sel = checked(), p = photo(), others = sel.filter(q => q !== p).length;
    $('selCount').textContent = sel.length ? `已勾选 ${sel.length} 张` : (S.photos.length ? `共 ${S.photos.length} 张 · 未勾选` : '未勾选');
    $('syncBtn').textContent = `同步到所选 ${others} 张`;
    $('syncBtn').disabled = !p || !others;
    $('syncBtn').title = !p ? '先选择样片' : others ? `把当前照片的光色数值同步到勾选的 ${others} 张` : '在胶片条勾选其他照片后可用';
    const shown=S.photos.filter(visible);
    $('selAll').disabled = shown.every(x=>x.checked);
    $('stars').disabled=$('flag').disabled=$('review').disabled=!p;
    $('stars').value=String(p?.stars || 0);
    for(const k of ['flag','review']) $(k).setAttribute('aria-pressed',String(!!p?.[k]));
    $('tasks').hidden=!D.jobs.length;
    $('tasks').textContent='续做 '+D.jobs.reduce((n,j)=>n+j.rows.filter(x=>!x.done).length,0);
    if(save)dirty();
    $('selNone').disabled = !sel.length;
    const ids = new Set(sel.map(q=>q.id));
    printOrder = printOrder.filter(id=>ids.delete(id)).concat([...ids]);
    if (S.mode === 'print') printUI.update();
  }
  function rangeCheck(p, val) {
    const shown = S.photos.filter(visible);
    const a = shown.findIndex(q => q.id === S.anchor), b = shown.indexOf(p);
    if (a < 0 || b < 0) { if (visible(p)) p.checked = val; }
    else { const lo = Math.min(a, b), hi = Math.max(a, b); for (let k = lo; k <= hi; k++) shown[k].checked = val; }
    S.anchor = p.id;
    syncStrip();
  }

  /* ---------- 导入照片 ---------- */
  function mergePhotos(res,tether=false) {
    const errs = listErrors(res.errors);
    const added = []; let dup = Array.isArray(res.duplicates) ? res.duplicates.length : 0;
    for (const ph of Array.isArray(res.photos) ? res.photos : []) {
      if (!okPhoto(ph)) { errs.push(`「${clean(ph && ph.name, 80) || '未命名'}」数据不完整，已跳过`); continue; }
      if (S.photos.some(q => String(q.id) === String(ph.id)) || added.some(q => String(q.id) === String(ph.id))) { dup++; continue; }
      const p = newPhoto(ph);
      if (tether) p.tether = {deviceName:clean(ph.tether?.deviceName),simulated:ph.tether?.simulated === true || res.simulated === true};
      added.push(p);
    }
    S.photos.push(...added);
    return {added,dup,errs};
  }
  async function openPhotos() {
    if (D.broken) { toast('工程恢复失败，请先从「工程」菜单打开或新建工程。'); return; }
    const res = await busy('正在导入照片…', () => YJ.call('open', {}));
    if (!res || res.cancelled) { toast('已取消导入'); return; }
    const {added, dup, errs} = mergePhotos(res);
    if (added.length) {
      select(added[0]);
      toast(`已导入 ${added.length} 张${dup ? `，${dup} 张已在列表中` : ''}`);
    } else if (dup && !errs.length) {
      toast(`所选照片已在列表中（${dup} 张）`);
    }
    if (errs.length) {
      modal({
        title: added.length ? `已导入 ${added.length} 张，${errs.length} 项未导入` : '照片未能导入',
        body: html`${errorsHTML(errs)}<p class="muted">${FMT.importHint}。其他照片不受影响，可以重新打开。</p>`,
        ok: '知道了', cancel: null,
      });
    }
    refresh();
  }

  /* ---------- 快修与滤镜 ---------- */
  /* ---------- 预设会话 ---------- */
  let colorTrial = null, colorRevision = 0, materialTxn = false, retryColor = null;
  let presetCategory = '全部', presetQuery = '';
  const colorLabels = {basic:'基础光色',tone:'专业光色',curves:'曲线',hsl:'HSL 八色段',detail:'细节质感',lut:'3D LUT'};
  const precisionColor = p => hpOn(p) || !!(p && p.meta?.bitDepth > 8);
  const eligible = p => p && !p.missing && !p.pending && !D.broken;
  const bindingFor = p => ({photoId:p.id,baseIdx:p.idx,projectEpoch:projectGen});
  const colorModes = ['quick','filter'];
  const colorBound = t => t && photo() === t.p && !t.p.missing && !t.p.pending && !D.broken &&
    t.p.idx === t.binding.baseIdx && t.p.log === t.log && st(t.p) === t.step && t.binding.projectEpoch === projectGen;
  const colorCurrent = t => !!t && colorTrial === t && colorBound(t) && colorModes.includes(S.mode);
  const colorOp = async (op,data) => {
    const result = await YJ.call(op,data);
    if (result?.cancelled || result?.ok !== true) throw Error(result?.message || '操作未完成，请重试。');
    return result;
  };
  const comparable = value => JSON.stringify(value,(_, x) =>
    x && typeof x === 'object' && !Array.isArray(x) ? Object.fromEntries(Object.keys(x).sort().map(k => [k,x[k]])) : x);
  const sameValue = (a,b) => a === b || comparable(a) === comparable(b);
  const sameLook = (a,b) => !!a && !!b && sameValue(YJ.color.paramsOf(a),YJ.color.paramsOf(b));
  const sameEdits = (a,b) => sameValue(a.v,b.v) && sameValue(a.pro || {},b.pro || {});
  function discardColor(redraw = true) {
    const t = colorTrial;
    if (!t) { retryColor = null;return; }
    colorTrial = null;
    clearTimeout(t.timer);
    S.split = t.split;
    if (styleTrial?.color) clearTrial();
    if (redraw) renderPanel();
  }
  function updateColorBar() {
    const host = $('colorTrialHost');
    if (!host) return;
    const t = colorTrial;
    const p = photo();
    for (const badge of $('panel').querySelectorAll('[data-preset-status]')) {
      const look = window.YJPresets.find(x=>x.id === badge.dataset.presetStatus).look;
      const active = p && st(p).layer?.groups ? YJ.color.layerRecipe(st(p).layer) : null;
      const previewing = t?.look.name === look.name && sameLook(t.look,look);
      badge.textContent = previewing ? '预览中' : precisionColor(p) ? '高精度不可用' :
        active?.name === look.name && sameLook(active,look) ? '✓ 已应用' : '';
      badge.closest('button').classList.toggle('on',previewing);
    }
    if (!t) {
      if (retryColor && colorBound(retryColor)) {
        setHTML(host,html`<div class="notice" role="status">
          ${retryColor.message} <button type="button" class="small" data-act="retry-color">重试</button>
        </div>`);
      } else host.replaceChildren();
      return;
    }
    if (!$('colorTrialMix')) {
      setHTML(host,html`<section class="color-trial" aria-label="滤镜预览">
        <div class="row"><strong id="colorTrialName"></strong><span class="sp"></span><output id="colorTrialPercent" for="colorTrialMix"></output></div>
        <input id="colorTrialMix" type="range" min="0" max="100" step="1" aria-label="滤镜预览强度">
        <p id="colorTrialStatus" role="status"></p>
        <div class="row"><button type="button" data-act="color-cancel">取消</button><span class="sp"></span><button id="colorTrialApply" class="main" type="button" data-act="color-apply">应用</button></div>
      </section>`);
      $('colorTrialMix').oninput = e => changeColorMix(Number(e.target.value));
    }
    $('colorTrialName').textContent = t.look.name;
    $('colorTrialMix').value = t.mix;
    $('colorTrialMix').setAttribute('aria-valuetext',`强度 ${t.mix}%`);
    $('colorTrialMix').disabled = t.applying;
    $('colorTrialPercent').textContent = t.mix + '%';
    $('colorTrialStatus').textContent = t.applying ? '正在核对并应用…' : t.result
      ? !colorCanApply(t) ? '当前有效调色值相同。' : colorDiff(t).length ? '应用时需要确认将被覆盖的手动调整。' : '预览就绪 · 尚未写入记录'
      : '正在生成预览…';
    $('colorTrialApply').disabled = !colorCanApply(t) || t.applying;
    host.querySelector('[data-act="color-cancel"]').disabled = t.applying;
  }
  const colorCanApply = t => !!t.result && (!sameEdits(t.step,t.result) || (t.mix === 0 && !!t.step.layer));
  function beginColor(look,{source=null,mix,auto=false}={}) {
    const p = photo();
    if (!eligible(p) || S.busy || materialTxn || colorTrial?.applying) return false;
    retryColor = null;
    const params = YJ.color.paramsOf(look);
    if (precisionColor(p) && Object.keys(params).some(k => k !== 'basic')) {
      toast('高精度照片仅支持基础光色。专业预设、扩展配方和色表请用于 8 位 JPEG 或 PNG。');
      return false;
    }
    const existing = colorCurrent(colorTrial) ? colorTrial : null;
    if (!existing) {
      clearTrial();
      const step = st(p);
      const active = step.layer?.groups ? YJ.color.layerRecipe(step.layer) : null;
      const initial = mix ?? (sameLook(active,look) ? step.layer.mix : 100);
      colorTrial = {p,step,log:p.log,binding:bindingFor(p),look,source,mix:initial,split:S.split,view:S.view,
        running:false,result:null,applying:false,auto};
      styleTrial = {p,view:S.view,color:true,ready:false};
      ++paintSeq;pendingFrame=null;frameKey='';clearTimeout(nativeTimer);nativeTimer=0;
      cancelAnimationFrame(paintTick);
      if (!colorModes.includes(S.mode)) { S.mode = 'filter';renderNav(); }
      if (S.view === 'orig') S.view='after';
      paint();renderHeader();
      if (!$('colorTrialHost')) renderPanel();
    } else {
      existing.look = look;
      existing.source = source;
      existing.auto = auto;
      if (mix !== undefined) existing.mix = mix;
    }
    enqueueColor(colorTrial);
    return true;
  }
  function enqueueColor(t) {
    t.rev = ++colorRevision;
    t.result = null;
    if (styleTrial?.color) styleTrial.ready = false;
    clearTimeout(t.timer);
    t.timer = setTimeout(() => runColor(t),45);
    updateColorBar();
  }
  function changeColorMix(mix) {
    const t = colorTrial;
    if (!colorCurrent(t) || t.applying || !Number.isInteger(mix) || mix < 0 || mix > 100 || t.mix === mix) return;
    t.mix = mix;enqueueColor(t);
  }
  // One active native render and one newest draft, including across photo changes.
  let colorRendering = false, latestColor = null;
  let presetObserver, presetThumbs = null, thumbQueue = [];
  function watchPresetThumbnails(p) {
    presetObserver?.disconnect();
    thumbQueue = [];
    if (!eligible(p) || precisionColor(p) || S.mode !== 'filter') return;
    const step = st(p);
    if (presetThumbs?.p !== p || presetThumbs.step !== step || presetThumbs.epoch !== projectGen) {
      presetThumbs = {p,step,epoch:projectGen,images:new Map()};
    }
    const cache = presetThumbs;
    presetObserver = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        presetObserver.unobserve(entry.target);
        thumbQueue.push({node:entry.target,cache});
      }
      void renderPresetThumbnail();
    },{root:$('panel')});
    for (const node of $('panel').querySelectorAll('[data-preset-thumb]')) {
      const src = cache.images.get(node.dataset.presetThumb);
      if (src) node.src = src;
      else presetObserver.observe(node);
    }
  }
  async function renderPresetThumbnail() {
    if (colorRendering || colorTrial || S.busy || materialTxn || S.mode !== 'filter') return;
    const next = thumbQueue.shift();
    if (!next) return;
    const {node,cache} = next, {p,step,epoch} = cache;
    const current = () => cache === presetThumbs && S.mode === 'filter' &&
      photo() === p && st(p) === step && projectGen === epoch;
    if (!node.isConnected || !current()) { void renderPresetThumbnail();return; }
    colorRendering = true;
    try {
      const id = node.dataset.presetThumb, look = window.YJPresets.find(x=>x.id === id).look;
      const binding = bindingFor(p), revision = ++colorRevision;
      const result = await colorOp('colorPreview',{...binding,revision,v:step.v,pro:step.pro || {},
        layer:step.layer || null,look,mix:100,format:'png',bg:null,watermark:null});
      if (!current() || result.revision !== revision || !Object.keys(binding).every(k=>binding[k] === result[k]) ||
          !window.MaterialsUI.png(result.src)) return;
      const img = new Image();
      img.src = result.src;
      await img.decode();
      if (!current()) return;
      const thumb = document.createElement('canvas');
      const scale = Math.min(1,160 / Math.max(img.naturalWidth,img.naturalHeight));
      thumb.width = Math.max(1,Math.round(img.naturalWidth * scale));
      thumb.height = Math.max(1,Math.round(img.naturalHeight * scale));
      thumb.getContext('2d').drawImage(img,0,0,thumb.width,thumb.height);
      const src = thumb.toDataURL('image/png');
      cache.images.set(id,src);
      if (node.isConnected) node.src = src;
    } catch {
      if (current() && node.isConnected) node.title = '预设缩略图暂不可用，仍可打开预览';
    } finally {
      colorRendering = false;
      const queued = latestColor;
      latestColor = null;
      if (queued && colorCurrent(queued)) { clearTimeout(queued.timer);void runColor(queued); }
      else void renderPresetThumbnail();
    }
  }
  async function runColor(t) {
    if (!colorCurrent(t)) return;
    if (colorRendering) { latestColor = t;return; }
    colorRendering = true;
    const rev = t.rev;
    const current = () => colorCurrent(t) && t.rev === rev;
    try {
      const {step,binding,look,mix,p} = t;
      const format = S.format === 'jpeg' && (!isTransparentPhoto(p) || S.bg) ? 'jpeg' : 'png';
      const result = await colorOp('colorPreview',{...binding,revision:rev,v:step.v,pro:step.pro || {},
        layer:step.layer || null,look,mix,format,bg:format === 'jpeg' ? S.bg || null : null,watermark:S.watermark || null});
      if (!current()) return;
      if (result.revision !== rev || !Object.keys(binding).every(k => binding[k] === result[k]) ||
          !Array.isArray(result.v) || result.v.length !== 10 || !result.pro || !Object.hasOwn(result,'layer') ||
          !window.MaterialsUI.png(result.src)) throw Error('预览与当前照片不匹配，请重新预览。');
      const image = new Image();
      image.src = result.src;
      await image.decode();
      if (!current()) return;
      if (image.naturalWidth !== result.width || image.naturalHeight !== result.height) throw Error('预览尺寸不匹配。');
      const geometry = Object.fromEntries(['turn','flipX','flipY','tiltX','tiltY','angle','crop']
        .filter(k => step.pro?.[k] != null).map(k => [k,step.pro[k]]));
      const geometryKey = JSON.stringify(geometry);
      let original = p.src;
      if (Object.keys(geometry).length) {
        original = p.geometry === geometryKey && p.geomSrc ? p.geomSrc :
          (await requestPreview({id:p.id,v:YJ.zero(),pro:geometry},() => {
            if (!current()) throw Error('预览已过期。');
          })).src;
        if (!current()) return;
        const baseImage = new Image();baseImage.src = original;await baseImage.decode();
        if (!current()) return;
      }
      const c = $('after');
      c.width=image.naturalWidth;c.height=image.naturalHeight;
      c.getContext('2d').drawImage(image,0,0);c.dataset.id=p.id;
      $('base').src=original;$('base').dataset.geometry='color-trial';
      $('effect').classList.remove('stale');
      p.outputRatio = c.width / c.height;
      styleTrial.ready = true;t.result = {v:result.v,pro:result.pro,layer:result.layer};
      paint();updateColorBar();
      if (t.auto && !t.adjusting) await applyColor();
    } catch (error) {
      if (current()) {
        const {look,source,mix,step,p,binding,log} = t;
        retryColor = {look,source,mix,step,p,binding,log,message:error.message || '预览失败，已恢复原效果。'};
        discardColor();
      }
    } finally {
      colorRendering = false;
      const queued = latestColor;latestColor = null;
      if (queued && colorCurrent(queued) && (queued !== t || queued.rev !== rev)) {
        clearTimeout(queued.timer);
        void runColor(queued);
      }
    }
  }
  function colorDiff(t) {
    if (!t.result || t.step.layer) return [];
    const changes = [];
    for (const group of Object.keys(YJ.color.paramsOf(t.look))) {
      const a = YJ.color.projectGroup(t.step,group), b = YJ.color.projectGroup(t.result,group);
      const neutral = YJ.color.projectGroup({v:YJ.zero(),pro:{}},group);
      const names = group === 'curves' ? ['总曲线','红曲线','绿曲线','蓝曲线'] :
        group === 'hsl' ? ['红','橙','黄','绿','青','蓝','紫','洋红'] : null;
      if (group === 'lut') {
        if (a && !sameValue(a,b)) changes.push(['3D LUT',a.size+'³',b ? b.size+'³（替换色表）' : '无']);
        continue;
      }
      for (const key of Object.keys(a)) {
        if (sameValue(a[key],neutral[key]) || sameValue(a[key],b[key])) continue;
        changes.push([(names?.[key] || key),String(a[key]),String(b[key])]);
      }
    }
    return changes;
  }
  async function applyColor(confirmed = null) {
    const t = colorTrial;
    if (!colorCurrent(t) || !colorCanApply(t) || t.applying) return;
    const rev = t.rev;
    const differences = colorDiff(t);
    if (differences.length && confirmed !== rev) {
      modal({title:'覆盖手动调整？',
        body:html`<p>以下非默认手调会被替换。可以返回预览调整强度。</p><div class="difflist">${differences.map(([name,a,b]) =>
          html`<div><span>${name}</span><b>${a} → ${b}</b></div>`)}</div>`,
        ok:'确认应用',cancel:'返回预览',onOk:()=>() => applyColor(rev)});
      return;
    }
    t.applying = true;updateColorBar();
    const valid = () => colorCurrent(t) && t.rev === rev;
    try {
      if (t.source) {
        const current = await materialLook(t.source);
        if (!valid()) return;
        if (current.name !== t.look.name || !sameLook(current,t.look)) throw Error('素材已变化，请重新选择。');
      }
      const label = t.auto ? `滤镜强度 ${t.mix}%` : t.mix === 0 ? '移除滤镜' : `套用「${t.look.name}」`;
      await colorOp('checkColorState',{state:snapshot({candidate:{p:t.p,next:t.result,label}})});
      if (!valid()) return;
      const {p,result,look,source} = t;
      discardColor(false);
      if (commit(p,label,result,{colorVerified:true}) && !source && result.layer) rememberLook(look.name);
    } catch (error) {
      if (valid()) { discardColor();toast(error.message || '未能应用配方。'); }
    } finally {
      t.applying = false;
      if (colorCurrent(t)) updateColorBar();
    }
  }
  function applyLook(entry) {
    if (entry) beginColor(YJ.color.pack(entry));
  }
  function beginStrength(p,mix,commitAtRelease) {
    const layer = st(p).layer, look = YJ.color.layerRecipe(layer);
    if (colorCurrent(colorTrial) && colorTrial.auto && colorTrial.mix === mix && sameLook(colorTrial.look,look)) {
      colorTrial.adjusting = !commitAtRelease;
      if (commitAtRelease && colorTrial.result) void applyColor();
      return;
    }
    if (!beginColor(look,{mix,auto:true})) return;
    colorTrial.adjusting = !commitAtRelease;
  }

  async function pickReference() {
    const p = photo(); if (!p) return;
    const res = await busy('正在打开参考图…', () => YJ.call('reference', {}));
    if (!res || res.cancelled) { toast('已取消选择参考图'); return; }
    const errs = listErrors(res.errors);
    const refs = (Array.isArray(res.photos) ? res.photos : []).filter(okPhoto)
      .map(r => ({ name: clean(r.name, 80) || '参考图', src: r.src, px: null }));
    if (!refs.length) {
      if (errs.length) modal({ title: '参考图未能读取', body: html`${errorsHTML(errs)}<p class="muted">当前照片没有改变。</p>`, ok: '知道了', cancel: null });
      else toast('没有可用的参考图');
      return;
    }
    await busy('正在分析参考图…', async () => {
      await ensurePx(p);
      refs[0].px = await YJ.decode(refs[0].src);
    });
    if (photo() !== p || !p.px) return;
    refDialog(p, refs, errs);
  }

  function refDialog(p, refs, errs) {
    const R = { k: 0, range: 'color', mix: 100, L: null, cache: {}, raf: 0, token: 0 };
    const base = curBase(p);
    modal({
      wide: true,
      title: '从参考图提取光色',
      body: html`<div class="triple">
          <figure><figcaption>当前原图</figcaption><img src="${p.src}" alt="当前原图"></figure>
          <figure><figcaption>参考图</figcaption><img id="refImg" src="${refs[0].src}" alt="参考图"></figure>
          <figure><figcaption>套用预览</figcaption><canvas id="refOut" aria-label="套用预览"></canvas></figure>
        </div>
        ${refs.length > 1
          ? html`<div class="chips" role="radiogroup" aria-label="选择参考图">${refs.map((r, j) => html`<button type="button" role="radio" class="chip${j === 0 ? ' on' : ''}" aria-checked="${String(j === 0)}" data-ref="${j}" title="${r.name}">${r.name}</button>`)}</div>`
          : html`<p class="tiny" style="margin-top:6px" title="${refs[0].name}">参考图：${refs[0].name}</p>`}
        ${errs.length ? errorsHTML(errs) : ''}
        <div class="seg" role="radiogroup" aria-label="提取范围">${RANGES.map(([v, t]) => html`<label class="segbtn"><input type="radio" name="range" value="${v}" ${v === R.range ? 'checked' : ''}><span>${t}</span></label>`)}</div>
        <div class="slabel"><label for="refMix">强度</label><span class="sp"></span><output id="refMixOut" for="refMix">100%</output></div>
        <input type="range" id="refMix" min="0" max="100" step="1" value="100" style="--lo:0%;--hi:100%">
        <div id="refDiff" class="diff" aria-live="polite"></div>
        <p class="muted">根据两张图的明暗、冷暖和色彩浓度估算近似配方，无法还原原作者的具体滤镜。参考图不会加入胶片条，也不会替换当前照片。</p>`,
      ok: '套用到当前照片',
      onOk: () => {
        if (!R.L) return false;
        const L = R.L;
        return () => {
          if (photo() !== p) return;
          edit(`套用「${L.title}」`, n => { n.layer = L; n.v = clampV(YJ.blend(L)); });
        };
      },
      onOpen: d => {
        const ok = d.querySelector('#dlgOk'), out = d.querySelector('#refOut'), diff = d.querySelector('#refDiff');
        const update = () => {
          const ref = refs[R.k];
          if (!ref.px) { R.L = null; ok.disabled = true; setHTML(diff, html`<span>正在载入参考图…</span>`); return; }
          try {
            const key = R.k + ':' + R.range;
            if (!R.cache[key]) R.cache[key] = clampV(YJ.estimate(p.px, ref.px, R.range));
            const v = R.cache[key];
            const title = '参考 · ' + (clean(ref.name, 24).replace(/\.[a-z0-9]{2,5}$/i, '') || '参考图');
            R.L = normLayer({ ...YJ.layer(title, v.slice(), R.range, base.slice()), mix: R.mix });
            const now = clampV(YJ.blend(R.L));
            const items = RANGE_ITEMS[R.range].filter(i => now[i] !== base[i]);
            setHTML(diff, items.length ? items.map(i => html`<span>${NAMES[i]} ${signed(i, base[i])} → ${signed(i, now[i])}</span>`) : html`<span>与当前数值相同，没有可套用的变化</span>`);
            ok.disabled = false;
            cancelAnimationFrame(R.raf);
            R.raf = requestAnimationFrame(() => { if (out.isConnected) safeRender(out, p.px, now); });
          } catch (e) {
            R.L = null; ok.disabled = true;
            setHTML(diff, html`<span class="err">${clean(e.message, 160) || '无法估算这张参考图'}</span>`);
          }
        };
        d.querySelectorAll('input[name="range"]').forEach(r => r.addEventListener('change', () => { R.range = r.value; update(); }));
        const mix = d.querySelector('#refMix');
        mix.addEventListener('input', () => {
          R.mix = Number(mix.value);
          d.querySelector('#refMixOut').textContent = R.mix + '%';
          mix.style.setProperty('--hi', R.mix + '%');
          update();
        });
        d.querySelectorAll('[data-ref]').forEach(b => b.addEventListener('click', async () => {
          const k = Number(b.dataset.ref); if (k === R.k) return;
          R.k = k;
          d.querySelectorAll('[data-ref]').forEach(x => { const on = Number(x.dataset.ref) === k; x.classList.toggle('on', on); x.setAttribute('aria-checked', String(on)); });
          d.querySelector('#refImg').src = refs[k].src;
          const tok = ++R.token;
          update();
          if (!refs[k].px) {
            try { const px = await YJ.decode(refs[k].src); refs[k].px = px; }
            catch (e) { if (tok === R.token) setHTML(diff, html`<span class="err">参考图载入失败：${clean(e.message, 120)}</span>`); return; }
            if (tok === R.token && d.open) update();
          }
        }));
        update();
        return () => { cancelAnimationFrame(R.raf); R.token++; };
      },
    });
  }

  /* ---------- 配方库 ---------- */
  function normLib(a) {
    if (!Array.isArray(a)) throw Error('配方库数据无效');
    return a.map(item => YJ.color.unpack(YJ.color.pack(item)));
  }
  function saveLook() {
    const p = photo(); if (!eligible(p)) return;
    const step = st(p);
    let n = S.lib.length + 1;
    while (S.lib.some(x => x.name === `我的配方 ${n}`)) n++;
    const groups = YJ.color.groups.filter(k => k !== 'lut' || step.pro?.lut);
    const enabled = group => group !== 'lut' && !sameValue(
      YJ.color.projectGroup(step,group),YJ.color.projectGroup({v:YJ.zero(),pro:{}},group));
    modal({title:'保存当前配方',
      body:html`<label class="field">名称<input type="text" id="lookName" maxlength="24" value="我的配方 ${n}" autocomplete="off"></label>
        <div class="recipe-options">${groups.map(group=>html`<label><input type="checkbox" data-recipe-group="${group}" ${enabled(group) ? 'checked' : ''}>${colorLabels[group]}
          ${group === 'lut' ? html`<small>${step.pro.lut.size}³ · 仅加入获准分享的色表</small>` : ''}</label>`)}</div>
        <p id="recipeCount" role="status"></p>
        <p class="tiny">仅保存已提交的调色值。排除构图、人像、保护点、局部、换底、生成结果、水印与文件路径。</p>
        <p id="lookErr" class="err" role="alert"></p>`,
      ok:'保存',
      onOpen:d => {
        const update = () => {
          const selected = [...d.querySelectorAll('[data-recipe-group]:checked')];
          $('recipeCount').textContent = selected.length + ' 组' + (selected.length ? ' · ' + selected.map(el=>colorLabels[el.dataset.recipeGroup]).join('、') : '');
          $('dlgOk').disabled = selected.length === 0;
        };
        d.querySelectorAll('[data-recipe-group]').forEach(i => i.onchange = update);
        update();$('lookName').focus();$('lookName').select();
      },
      onOk:() => {
        let record;
        try {
          const selection = [...dlg.querySelectorAll('[data-recipe-group]:checked')].map(el=>el.dataset.recipeGroup);
          record = YJ.color.recipe($('lookName').value,step,selection);
        } catch (error) { $('lookErr').textContent = error.message;return false; }
        return async () => {
          const lib = await busy('正在保存配方…',()=>YJ.color.saveRecord(record));
          S.lib = normLib(lib);
          S.libNew = new Set([lib[0].name]);
          renderPanel();toast(`已保存配方「${lib[0].name}」`);
        };
      },
    });
  }
  async function importLook() {
    const before = new Set(S.lib.map(x => x.name + JSON.stringify(YJ.color.pack(x))));
    const lib = await busy('正在导入配方…', () => YJ.importLook());
    if (lib == null) { toast('已取消导入配方'); return; }
    S.lib = normLib(lib);
    const added = S.lib.filter(x => !before.has(x.name + JSON.stringify(YJ.color.pack(x))));
    S.libNew = new Set(added.map(x => x.name));
    S.mode = 'filter';
    refresh();
    toast(added.length ? `已导入 ${added.length} 个配方：${added.map(x => x.name).join('、')}` : '配方库没有变化');
  }
  async function exportLook(j) {
    const L = S.lib[j]; if (!L) return;
    const r = await busy('正在导出配方…', () => YJ.exportLook(L));
    if (!r || r.cancelled) { toast('已取消导出配方'); return; }
    toast(`已导出配方到 ${clean(r.path, 300)}`);
  }

  /* ---------- 批量同步（含 B03 人像安全规则） ---------- */
  function portablePortrait(p) {
    const pt = st(p).pro?.portrait;
    if (!pt || !pt.people) return null;
    const key = pt.selected && pt.people[pt.selected] ? pt.selected : Object.keys(pt.people)[0];
    const person = key ? pt.people[key] : null;
    if (!person || person.enabled === false) return null;
    const pick = (src, keys) => {
      const out = {};
      for (const k of keys) {
        const val = src?.[k];
        if (typeof val === 'number' && Number.isFinite(val) && val !== 0) out[k] = Math.round(val);
      }
      return out;
    };
    const skin = pick(person.skin, ['smooth', 'blemish', 'darkCircle', 'teeth', 'eyeBright', 'skinTone']);
    // B03: 严禁跨图复制几何变形（reshape）、人物编号、皮肤坐标、保护区、局部补丁与裁剪
    const makeup = pick(person.makeup, ['lipColor', 'lipHue', 'blush', 'hairTidy', 'clothSmooth']);
    if (!Object.keys(skin).length && !Object.keys(makeup).length) return null;
    return { skin, makeup };
  }
  function portraitSummary(patch) {
    if (!patch) return '';
    const map = { smooth:'磨皮', blemish:'祛痘', darkCircle:'淡黑眼圈', teeth:'牙齿提亮', eyeBright:'眼周提亮', skinTone:'肤色均匀',
      lipColor:'唇色', lipHue:'唇调', blush:'腮红', hairTidy:'发丝', clothSmooth:'衣物去皱' };
    const out = [];
    for (const grp of [patch.skin, patch.makeup]) {
      for (const [k, val] of Object.entries(grp || {})) if (map[k] && val) out.push(`${map[k]} ${val > 0 ? '+' : ''}${val}`);
    }
    return out.join(' · ');
  }
  function applyPortraitPatch(pro, patch, faceLabel, faceBox) {
    const next = clone(pro || {});
    if (!next.portrait) next.portrait = { selected: faceLabel, people: {} };
    if (!next.portrait.people) next.portrait.people = {};
    const cur = next.portrait.people[faceLabel] || { box: faceBox || [0.25, 0.2, 0.5, 0.5], manual: false, enabled: true, skin: {}, reshape: { linkLR: true }, makeup: {} };
    cur.enabled = true;
    if (faceBox && (!cur.box || !cur.manual)) cur.box = faceBox;
    const cleanSkin = {}, cleanMakeup = {};
    for (const k of ['smooth', 'blemish', 'darkCircle', 'teeth', 'eyeBright', 'skinTone']) {
      if (typeof patch?.skin?.[k] === 'number' && Number.isFinite(patch.skin[k])) cleanSkin[k] = Math.round(patch.skin[k]);
    }
    for (const k of ['lipColor', 'lipHue', 'blush', 'hairTidy', 'clothSmooth']) {
      if (typeof patch?.makeup?.[k] === 'number' && Number.isFinite(patch.makeup[k])) cleanMakeup[k] = Math.round(patch.makeup[k]);
    }
    cur.skin = { ...(cur.skin || {}), ...cleanSkin };
    // 保留目标图自身的几何变形，绝不从源图 patch 复制 reshape
    cur.makeup = { ...(cur.makeup || {}), ...cleanMakeup };
    next.portrait.people[faceLabel] = cur;
    if (!next.portrait.selected) next.portrait.selected = faceLabel;
    return next;
  }
  function openSync() {
    const p = photo(); if (!p) return;
    const targets = checked().filter(q => q !== p && !q.missing);
    if (!targets.length) { toast('先在胶片条勾选要同步的其他照片'); return; }
    const sv = st(p).v.slice();
    const hasColor = IDS.some(i => sv[i] !== 0);
    const pPatch = portablePortrait(p);
    if (!hasColor && !pPatch) {
      modal({
        title: '样片还没有调整',
        body: html`<p>「${p.name}」的光色与人像数值都是 0。先调好这张，再同步到其他照片。</p>`,
        ok: '去快修', onOk: () => () => { S.mode = 'quick'; refresh(); },
      });
      return;
    }
    const Q = {
      light: hasColor && SYNC.light.items.length > 0,
      color: hasColor && SYNC.color.items.length > 0,
      portrait: false, // B03: 默认仅同步光色，人像参数须主动勾选
      analyzed: false,
      analyzing: false,
      ex: new Set(),
      perMode: {},     // id -> 'both' | 'colorOnly'
      faceChoice: {},  // id -> '01' | '02' ...
      bucket: {},      // id -> 'ready' | 'group' | 'noface' | 'edited'
    };
    const keysOf = () => [...(Q.light ? SYNC.light.items : []), ...(Q.color ? SYNC.color.items : [])];
    const isReliableFace = f => f && typeof f.label === 'string' && /^(0[1-9]|1[0-6])$/.test(f.label)
      && Array.isArray(f.box) && f.box.length === 4
      && f.box.every(n => typeof n === 'number' && Number.isFinite(n))
      && f.box[0] >= -1e-7 && f.box[1] >= -1e-7 && f.box[2] > 0 && f.box[3] > 0
      && f.box[0] + f.box[2] <= 1 + 1e-7 && f.box[1] + f.box[3] <= 1 + 1e-7
      && typeof f.confidence === 'number' && Number.isFinite(f.confidence) && f.confidence >= 0.6;
    modal({
      wide: true,
      title: '同步到所选照片',
      body: html`<p class="lead">把样片「${p.name}」的已选参数复制到下面的照片。每张新增一步记录，之后可在「记录」里整批撤销。</p>
        ${st(p).pro?.localResult ? html`<p class="tiny">本地处理结果不会同步到其他照片。</p>` : ''}
        <div class="opts">
          ${Object.entries(SYNC).filter(([, g]) => g.items.length).map(([k, g]) => html`<label class="opt"><input type="checkbox" data-group="${k}" ${Q[k] ? 'checked' : ''} ${hasColor ? '' : 'disabled'}><span><b>${g.label}</b><small>${g.items.map(i => NAMES[i]).join('、')}</small></span></label>`)}
          <label class="opt"><input type="checkbox" data-group="portrait" ${pPatch ? '' : 'disabled'}><span><b>人像强度（皮肤 / 轻妆，默认不勾选）</b><small>${pPatch ? portraitSummary(pPatch) : '样片未调整可迁移的人像强度'} · 严禁复制人物编号、皮肤坐标、保护区、局部补丁、裁剪与几何变形</small></span></label>
        </div>
        <div id="syncVals" class="diff"></div>
        <div id="syncSum" class="sync-summary" aria-live="polite"></div>
        <p class="tiny" id="syncThumbNote">下方缩略小样仅预览光色变化；勾选人像时将按每张照片独立定位人脸后应用皮肤与轻妆强度。</p>
        <div class="synclist" id="syncList">${targets.map(q => html`<div class="syncrow" data-row="${q.id}">
            <input type="checkbox" checked data-inc="${q.id}" aria-label="同步到 ${q.name}">
            <canvas data-before="${q.id}" aria-hidden="true"></canvas><span class="arrow" aria-hidden="true">→</span><canvas data-after="${q.id}" aria-hidden="true"></canvas>
            <div class="sname" title="${q.name}"><span>${q.name}</span><span class="sync-badge" data-badge="${q.id}"></span><small data-warn="${q.id}"></small><div class="sync-ctrl" data-ctrl="${q.id}"></div></div>
          </div>`)}</div>
        <p class="tiny">只同步光色时不会因合影或无人脸拦截。同步人像时自动按单人 / 合影 / 无人脸 / 已有手修分类，合影与无人脸默认暂停待检查，已有手修默认跳过并在覆盖前自动存版本。</p>`,
      ok: `同步到 ${targets.length} 张`,
      onOk: () => {
        const keys = keysOf();
        const inc = targets.filter(q => !Q.ex.has(String(q.id)) && S.photos.includes(q));
        if ((!keys.length && !Q.portrait) || !inc.length) return false;
        const plan = inc.map(q => {
          const id = String(q.id);
          const wantPortrait = Q.portrait && Q.perMode[id] !== 'colorOnly';
          const faces = (q.analysis?.faces || []).filter(isReliableFace);
          const faceObj = faces.find(f => f.label === Q.faceChoice[id]) || faces[0] || null;
          const applyPortrait = !!(wantPortrait && faceObj);
          return {
            q,
            keys,
            portraitPatch: applyPortrait ? pPatch : null,
            targetFace: applyPortrait ? faceObj.label : null,
            targetBox: applyPortrait ? faceObj.box : null,
            autoVersion: Q.bucket[id] === 'edited',
          };
        }).filter(x => x.keys.length || x.portraitPatch);
        if (!plan.length) return false;
        const pendingReviewIds = Q.portrait ? targets.filter(q => Q.ex.has(String(q.id)) && (Q.bucket[String(q.id)] === 'group' || Q.bucket[String(q.id)] === 'noface')).map(q => q.id) : [];
        return () => syncJob(p, sv, plan, keys, Q.portrait, pendingReviewIds);
      },
      onOpen: d => {
        let alive = true;
        const ok = d.querySelector('#dlgOk');
        const classifyTargets = () => {
          for (const q of targets) {
            const id = String(q.id);
            const cur = st(q).v;
            const keys = keysOf();
            const colorClash = keys.some(i => cur[i] !== 0 && cur[i] !== sv[i]);
            const hasManual = edited(q) || colorClash;
            if (!Q.portrait) {
              Q.bucket[id] = colorClash ? 'edited' : 'ready';
              if (colorClash) Q.ex.add(id); else Q.ex.delete(id);
              Q.perMode[id] = 'colorOnly';
              continue;
            }
            const faces = q.analysis?.faces || [];
            const reliable = faces.filter(isReliableFace);
            if (hasManual) {
              Q.bucket[id] = 'edited';
              Q.ex.add(id);
              if (faces.length === 1 && reliable.length === 1) { Q.perMode[id] = 'both'; Q.faceChoice[id] = reliable[0].label; }
              else { Q.perMode[id] = 'colorOnly'; if (reliable.length >= 2 && !Q.faceChoice[id]) Q.faceChoice[id] = reliable[0].label; }
            } else if (faces.length === 1 && reliable.length === 1) {
              Q.bucket[id] = 'ready';
              Q.ex.delete(id);
              Q.perMode[id] = 'both';
              Q.faceChoice[id] = reliable[0].label;
            } else if (faces.length >= 2 && reliable.length > 0) {
              Q.bucket[id] = 'group';
              Q.ex.add(id);
              Q.perMode[id] = 'both';
              if (!Q.faceChoice[id]) Q.faceChoice[id] = reliable[0].label;
            } else {
              Q.bucket[id] = 'noface';
              Q.ex.add(id);
              Q.perMode[id] = 'colorOnly';
            }
          }
        };
        const update = (reset = false) => {
          const keys = keysOf();
          if (reset) classifyTargets();
          const inc = targets.filter(q => !Q.ex.has(String(q.id)));
          const reviewN = Q.portrait ? targets.filter(q => Q.ex.has(String(q.id)) && (Q.bucket[String(q.id)] === 'group' || Q.bucket[String(q.id)] === 'noface')).length : 0;
          const skipN = targets.length - inc.length - reviewN;
          d.querySelector('#syncSum').textContent = Q.analyzing
            ? '正在离线检测目标照片的人脸数量，请稍候…'
            : `将同步 ${inc.length} 张，${reviewN} 张待检查，${skipN} 张跳过`;
          ok.textContent = `同步到 ${inc.length} 张`;
          ok.disabled = Q.analyzing || (!keys.length && !Q.portrait) || !inc.length;
          const valTags = keys.map(i => html`<span>${NAMES[i]} ${signed(i, sv[i])}</span>`);
          if (Q.portrait && pPatch) valTags.push(html`<span>人像：${portraitSummary(pPatch)}</span>`);
          setHTML(d.querySelector('#syncVals'), valTags.length ? valTags : html`<span class="err">至少选择一类同步项</span>`);
          targets.forEach(q => {
            const id = String(q.id);
            const cur = st(q).v, row = d.querySelector(`[data-row="${CSS.escape(id)}"]`);
            if (!row) return;
            const excluded = Q.ex.has(id);
            const bkt = Q.bucket[id] || 'ready';
            const faces = q.analysis?.faces || [];
            const reliable = faces.filter(isReliableFace);
            row.classList.toggle('off', excluded);
            row.querySelector('[data-inc]').checked = !excluded;
            const badge = row.querySelector(`[data-badge="${CSS.escape(id)}"]`);
            badge.className = 'sync-badge ' + (bkt === 'ready' ? 'ok' : bkt === 'edited' ? 'skip' : 'warn');
            badge.textContent = !Q.portrait ? (bkt === 'edited' ? '已有调整' : '仅同步光色')
              : bkt === 'ready' ? '单人 · 将同步'
              : bkt === 'group' ? `合影(${faces.length}人) · 待检查`
              : bkt === 'noface' ? (faces.length ? '人脸置信度偏低 · 待检查' : '未找到脸 · 待检查')
              : '已有手修 · 默认跳过';
            const clash = keys.filter(i => cur[i] !== 0 && cur[i] !== sv[i]);
            let warnText = '';
            if (Q.portrait && bkt === 'group') warnText = excluded ? '默认暂停整张：可点选可靠目标人物或改为仅同步调色' : (Q.perMode[id] === 'colorOnly' ? '将仅同步光色' : `将应用到人物 ${Q.faceChoice[id] || reliable[0]?.label || '01'}`);
            else if (Q.portrait && bkt === 'noface') warnText = excluded ? (faces.length ? '仅检测到低置信度人脸，默认暂停；可改为仅同步调色或跳过' : '未检测到人脸，默认暂停；可改为仅同步调色或跳过') : '将仅同步光色（不套用人像）';
            else if (bkt === 'edited') warnText = excluded ? `默认跳过，勾选将先另存版本再覆盖${clash.length ? '：' + clash.map(i => NAMES[i]).join('、') : ''}` : '覆盖前将自动保存版本备份';
            else if (Q.portrait && bkt === 'ready') warnText = '将重新定位本张单人皮肤后应用人像强度';
            row.querySelector(`[data-warn="${CSS.escape(id)}"]`).textContent = warnText;
            const ctrl = row.querySelector(`[data-ctrl="${CSS.escape(id)}"]`);
            if (Q.portrait && (bkt === 'group' || bkt === 'noface' || (bkt === 'edited' && reliable.length >= 2))) {
              setHTML(ctrl, html`
                ${reliable.length >= 2 ? html`<select data-face-sel="${id}" aria-label="选择目标人物">${reliable.map(f => html`<option value="${f.label}" ${Q.faceChoice[id] === f.label ? 'selected' : ''}>人物 ${f.label}</option>`)}</select>` : ''}
                ${keys.length ? html`<button type="button" class="small" data-color-only="${id}">${Q.perMode[id] === 'colorOnly' && !excluded ? '已设仅调色' : '仅同步调色'}</button>` : ''}`);
              const fs = ctrl.querySelector('[data-face-sel]');
              if (fs) fs.onchange = () => { Q.faceChoice[id] = fs.value; Q.perMode[id] = 'both'; Q.ex.delete(id); update(); };
              const co = ctrl.querySelector('[data-color-only]');
              if (co) co.onclick = e => { e.preventDefault(); Q.perMode[id] = 'colorOnly'; Q.ex.delete(id); update(); };
            } else {
              setHTML(ctrl, '');
            }
            const after = cur.slice(); keys.forEach(i => { after[i] = sv[i]; });
            ensureTpx(q).then(t => {
              if (!alive || !row.isConnected) return;
              safeRender(row.querySelector('[data-before]'), t, cur);
              safeRender(row.querySelector('[data-after]'), t, after);
            }).catch(() => {});
          });
        };
        d.querySelectorAll('[data-group]').forEach(c => c.addEventListener('change', async () => {
          Q[c.dataset.group] = c.checked;
          if (Q.portrait && !Q.analyzed) {
            Q.analyzing = true; update(false);
            const pendIds = targets.filter(q => q.pending).map(q => q.id);
            if (pendIds.length) { try { await loadPending(pendIds); } catch {} }
            for (const q of targets) {
              if (!alive) return;
              try { await analyzePhoto(q, { compact: true }); } catch {}
            }
            if (!alive) return;
            Q.analyzed = true; Q.analyzing = false;
          }
          update(true);
        }));
        d.querySelectorAll('[data-inc]').forEach(c => c.addEventListener('change', () => {
          const id = c.dataset.inc;
          if (c.checked) {
            if (Q.portrait && (Q.bucket[id] === 'noface' || (Q.bucket[id] === 'edited' && Q.perMode[id] === 'colorOnly')) && !keysOf().length) { toast('未找到可用人脸且未选光色项，无法同步人像参数'); c.checked = false; return; }
            Q.ex.delete(id);
          } else Q.ex.add(id);
          update();
        }));
        update(true);
        return () => { alive = false; };
      },
    });
  }
  function oldApplySync(src, sv, list, keys) {
    const no = ++batchSeq, entries = [];
    for (const item of list) {
      const q = item.q || item;
      const before = clone(st(q)), n = clone(before);
      (item.keys || keys).forEach(i => { n.v[i] = sv[i]; });
      if (item.portraitPatch) n.pro = applyPortraitPatch(n.pro, item.portraitPatch, item.targetFace || '01', item.targetBox);
      if (commit(q, `批量同步 · 第 ${no} 批`, n, { quiet: true })) entries.push({ id: q.id, before, after: clone(st(q)) });
    }
    if (!entries.length) { batchSeq--; refresh(); toast('所选照片的数值已与样片一致，没有改动'); return; }
    const label = [SYNC.light, SYNC.color].filter(g => g.items.some(i => keys.includes(i))).map(g => g.label).join('+') || '人像';
    S.batches.unshift({ no, label, src: src.name, at: new Date(), entries, undone: false });
    refresh();
    toast(`已同步 ${entries.length} 张（第 ${no} 批）`, { label: '撤销整批', act: () => undoBatch(no) });
  }
  function undoBatch(no) {
    const b = S.batches.find(x => x.no === no); if (!b || b.undone) return;
    const live = b.entries.map(e => ({ e, q: byId(e.id) })).filter(x => x.q);
    const later = live.filter(({ e, q }) => !same(st(q), e.after));
    const keep = new Set(later.map(x => x.q.id));
    const selected = () => live.filter(x => !keep.has(x.q.id));
    modal({
      title: `撤销第 ${no} 批同步`,
      body: html`<p>将照片恢复到同步前的数值。每张新增一条记录，稍后仍可找回。</p>
        ${later.length ? html`<div class="notice warn">以下照片同步后又改过，默认保留新修改。勾选的照片会连同后续修改一起撤销。</div>
          ${later.map(({q},j) => html`<label class="opt"><input type="checkbox" data-rollback="${j}"><span>${q.name}</span></label>`)}` : ''}`,
      ok: '撤销整批',
      onOpen: d => {
        const btn = d.querySelector('#dlgOk');
        const update = () => {
          const count = selected().length;
          btn.disabled = count === 0;
          btn.textContent = count === live.length ? '撤销整批' : `撤销 ${count} 张`;
        };
        d.querySelectorAll('[data-rollback]').forEach(c => c.addEventListener('change', () => {
          const id = later[Number(c.dataset.rollback)].q.id;
          if (c.checked) keep.delete(id); else keep.add(id);
          update();
        }));
        update();
      },
      onOk: () => {
        const chosen = selected();
        if (b.undone || !chosen.length) return false;
        return () => {
          let allRestored = true;
          chosen.forEach(({ e, q }) => {
            if (!S.photos.includes(q)) return;
            const target = { ...clone(e.before), pro: clone(e.before.pro ?? {}) };
            commit(q, `撤销第 ${no} 批同步`, target, { quiet: true });
            if (!same(st(q), target)) allRestored = false;
          });
          if (!allRestored) {
            refresh();
            toast(`第 ${no} 批同步未能完全撤回，请检查当前工程状态`);
            return;
          }
          b.undone = true;
          D.jobs = D.jobs.filter(j => !(j.kind === 'sync' && j.no === no));
          S.photos.forEach(q => { q.failed = D.jobs.some(j => j.rows.some(x => x.id === q.id && x.error && !x.done)); });
          refresh();
          toast(`已撤销第 ${no} 批，恢复 ${chosen.length} 张` + (keep.size ? `，保留 ${keep.size} 张新修改` : ''));
        };
      },
    });
  }

  /* ---------- 导出（含 B04 透明底色确认规则） ---------- */
  const BG_SWATCHES = [['#ffffff', '纯白'], ['#000000', '纯黑'], ['#2b6cb0', '证件蓝'], ['#c53030', '证件红'], ['#e5e7eb', '浅灰']];
  function openExport() {
    if (!S.photos.length || D.broken || activeWork) return;
    if (styleTrial) { toast('请先应用或放弃风格预览，再导出。'); return; }
    window.LocalTools?.cancel();
    const p = photo(), sel = checked();
    const E = {scope:sel.length?'selected':'current',bg:S.bg||null,icc:S.icc,format:S.format,ack:false,only8:false,flatten:false};
    const defaults=S.naming||{};
    const getList=()=>E.scope==='current'?(p?[p]:[]):checked();
    const issueFor=q=>exportPhotoIssue(q,st(q).pro,E.format,E.icc);
    const eligiblePhotos=list=>list.filter(q=>!issueFor(q) && (!E.only8 || !FMT.needs8BitConfirmation(q.meta,E.format)));
    const requiresFlatten=list=>E.format==='psd' && list.some(q=>FMT.psdNeedsFlatten(q,st(q)));
    const ackReset=()=>{E.ack=false;E.only8=false;E.flatten=false;};
    if (!p) E.scope = 'selected';
    modal({
      title: '导出副本',
      body: html`<div class="opts" role="radiogroup" aria-label="导出范围">
          <label class="opt"><input type="radio" name="scope" value="current" ${E.scope === 'current' ? 'checked' : ''} ${p ? '' : 'disabled'}><span><b>当前照片</b><small title="${p ? p.name : ''}">${p ? p.name : '未选择照片'}</small></span></label>
          <label class="opt"><input type="radio" name="scope" value="selected" ${E.scope === 'selected' ? 'checked' : ''} ${sel.length ? '' : 'disabled'}><span><b>勾选的 ${sel.length} 张</b><small>${sel.length ? '每张使用各自的当前数值' : '在胶片条勾选照片后可用'}</small></span></label>
        </div>
        <div class="seg" role="radiogroup" aria-label="格式">
          ${FMT.KINDS.map(k=>html`<label class="segbtn"><input type="radio" name="format" value="${k.key}" ${E.format===k.key?'checked':''}><span>${k.label}</span></label>`)}
        </div>
        <div id="expLocalResults"></div>
        <div id="expNote" class="notice"></div>
        <div class="icc-pick"><label for="expIcc"><b>目标色彩空间</b></label>
          <select id="expIcc" data-f="export-icc" aria-label="导出目标色彩空间">${FMT.ICC_TARGETS.map(t => html`<option value="${t.key}" ${t.key === E.icc ? 'selected' : ''}>${t.label} · ${t.hint}</option>`)}</select></div>
        <div id="expFmtNotes" aria-live="polite"></div>
        <label id="expAckBox" class="ack" hidden><input type="checkbox" id="expAck" data-f="export-ack"><span id="expAckText"></span></label>
        <label id="expOnly8Box" class="ack" hidden><input type="checkbox" id="expOnly8">仅导出无需降位项</label>
        <label id="expFlattenBox" class="ack" hidden><input type="checkbox" id="expFlatten">我确认合并 PSD 源层为一个成片像素层</label>
        <details class="export-naming" ${S.naming?'open':''}><summary>批量命名</summary>
          <label class="wm-field">前缀<input id="namePrefix" value="${defaults.prefix??''}"></label>
          <label class="wm-field">后缀<input id="nameSuffix" value="${defaults.suffix??''}"></label>
          <label class="wm-field">起始序号<input id="nameStart" inputmode="numeric" value="${defaults.start??''}" placeholder="留空则不编号"></label>
          <label class="wm-field">序号位数<input id="nameDigits" inputmode="numeric" value="${defaults.digits??3}"></label>
        </details>
        <p id="expExample" class="tiny" role="status"></p>
        <div id="expBgBox" class="bg-pick" hidden>
          <div class="row"><b id="expBgTitle">JPEG 透明区域填充底色</b><span class="sp"></span><button type="button" class="small" id="usePngBtn">改用 PNG（推荐）</button></div>
          <div class="swatches">
            ${BG_SWATCHES.map(([hex, label]) => html`<button type="button" class="swatch" data-bg="${hex}"><span class="dot" style="background:${hex}"></span>${label}</button>`)}
            <label class="swatch"><input type="color" id="bgCustom" value="#ffffff" aria-label="自定义底色">自定义</label>
          </div>
          <p class="tiny" id="bgChosen" style="margin-top:6px">请先选择一种填充底色，确认后方可导出 JPEG。</p>
        </div>
        <p class="muted" id="expSum"></p>
        <p class="tiny">按原图像素和构图范围渲染并另存为副本，不会覆盖或修改原片。下一步选择保存位置。</p>`,
      ok: '导出',
      onOk: () => {
        const list=getList();
        const eligible=eligiblePhotos(list);
        if (!eligible.length || (D.legacy && list.some(issueFor)) || E.namingError || watermarkError || watermarkMissing(S.watermark)) return false;
        if(E.format==='jpeg' && eligible.some(isTransparentPhoto) && !E.bg)return false;
        const plan=FMT.exportPlan(list.filter(q=>!issueFor(q)),E.format,E.icc);
        if((plan.needAck8&&!E.ack&&!E.only8) || (requiresFlatten(eligible)&&!E.flatten))return false;
        const items=list.map(q=>({id:q.id,v:clampV(st(q).v),pro:st(q).pro||{},...(E.format==='jpeg'&&E.bg?{bg:E.bg}:{})}));
        const format=E.format,bg=format==='jpeg'?E.bg:null;
        S.icc=E.icc;S.format=format;S.naming=E.naming;S.bg=bg;dirty();
        const approved=E.ack?eligible.filter(q=>FMT.needs8BitConfirmation(q.meta,format)).map(q=>q.id):[];
        const opts=clone({icc:E.icc,confirm8bit:approved.length>0,approved,only8:E.only8,naming:E.naming,watermark:S.watermark,flattenPSD:E.flatten});
        return ()=>startExport(clone(items),format,bg,format==='jpeg',opts);
      },
      onOpen: d => {
        let alive = true, checkingPending = false, pendingFailed = false;
        const ok = d.querySelector('#dlgOk'), bgBox = d.querySelector('#expBgBox');
        const update = () => {
          const list=getList();
          const containsLocal=list.some(q=>st(q).pro?.localResult);
          const formatReason=k=>containsLocal?FMT.localExportIssue(k,'srgb'):'';
          if(formatReason(E.format))E.format='png';
          if(containsLocal)E.icc='srgb';
          d.querySelectorAll('[name=format]').forEach(input=>{
            input.disabled=!!formatReason(input.value);
            input.checked=input.value===E.format;
            input.parentElement.title=formatReason(input.value);
          });
          const icc=d.querySelector('#expIcc');icc.disabled=containsLocal;icc.value=E.icc;
          const results=list.flatMap(q=>q.log.slice(0,q.idx+1).flatMap((step,i)=>{
            const r=step.pro?.localResult;
            return r && r.resultDigest!==q.log[i-1]?.pro?.localResult?.resultDigest?[r]:[];
          }));
          const descriptions=results.map(r=>{
            const label=window.LocalTools?.labelFor(r);
            const task=window.LocalTools?.taskLabel(window.LocalTools.resultTask(r),r.scale);
            return task && label?`${task}（${label}）`:label;
          }).filter(Boolean);
          setHTML(d.querySelector('#expLocalResults'),containsLocal?html`<p class="tiny">含本地处理：${descriptions.slice(0,3).join('、')}${descriptions.length>3?' 等 '+descriptions.length+' 项':''}。仅可导出 sRGB PNG 或 JPEG。</p>
            ${descriptions.length>3?html`<details><summary>查看全部本地处理</summary><ul>${descriptions.map(x=>html`<li>${x}</li>`)}</ul></details>`:''}
            <p class="tiny">${FMT.localExportIssue('psd','srgb')} ${FMT.localExportIssue('tiff16','srgb')}</p>`:null);
          const namingInputs=['namePrefix','nameSuffix','nameStart','nameDigits'].map(id=>d.querySelector('#'+id));
          E.namingError='';
          try { E.naming=FMT.naming(...namingInputs.map(el=>el.value)); }
          catch(e) { E.namingError=e.message; }
          namingInputs[3].disabled=namingInputs[2].value==='';
          const example=d.querySelector('#expExample');
          example.textContent=E.namingError || (list.length?'示例文件名：'+FMT.exportExample(list[0].name,E.format,E.naming):'');
          example.classList.toggle('warn',!!E.namingError);
          const pendingIds = list.filter(q => q.pending).map(q => q.id);
          if (pendingIds.length && !checkingPending && !pendingFailed) {
            checkingPending = true;
            const before = pendingIds.length;
            loadPending(pendingIds).then(res => {
              const after = list.filter(q => q.pending).length;
              if (res?.failed || (after > 0 && after >= before)) pendingFailed = true;
            }, () => { pendingFailed = true; }).finally(() => { checkingPending = false; if (alive && d.isConnected) update(); });
          }
          const available=list.filter(q=>!issueFor(q));
          const blocked=list.filter(issueFor);
          const plan=FMT.exportPlan(available,E.format,E.icc);
          const mixed=plan.needAck8&&plan.down.length<available.length&&!D.legacy;
          if(!mixed)E.only8=false;
          const eligible=eligiblePhotos(list);
          const flatten=requiresFlatten(eligible);
          if(!flatten)E.flatten=false;
          const wasPSD=(previewTarget||S).format==='psd';
          previewTarget={format:E.format,icc:E.icc,bg:E.format==='jpeg'?E.bg:null,flattenPSD:E.flatten};
          if(wasPSD || usePreviewOptions(p && st(p).pro))paint();
          d.querySelector('#expOnly8Box').hidden=!mixed;
          d.querySelector('#expOnly8').checked=E.only8;
          d.querySelector('#expFlattenBox').hidden=!flatten;
          d.querySelector('#expFlatten').checked=E.flatten;
          const srgbCopy = ['jpeg','png'].includes(E.format) && E.icc==='srgb';
          const plain = srgbCopy && !plan.needAck8 && !S.watermark
            ? eligible.filter(q=>q.meta?.space.key==='srgb' && !q.meta.space.assumed && !edited(q)).length : 0;
          const converted = srgbCopy
            ? eligible.filter(({meta})=>meta?.space.label && !meta.space.assumed && meta.space.key!=='srgb').length : 0;
          const hasTrans = eligible.some(isTransparentPhoto);
          const needBg = E.format === 'jpeg' && hasTrans;
          const mayBeTransparent=E.format==='jpeg'&&eligible.some(q=>st(q).pro?.psdLayers);
          bgBox.hidden = !needBg&&!mayBeTransparent;
          d.querySelector('#expBgTitle').textContent=needBg?'JPEG 透明区域填充底色（必填）':'JPEG 透明区域填充底色（可选）';
          const noteEl = d.querySelector('#expNote');
          noteEl.classList.toggle('warn', needBg || (pendingIds.length > 0 && pendingFailed));
          setHTML(noteEl, pendingIds.length
            ? (pendingFailed
              ? html`<b>仍有 ${pendingIds.length} 张待载入原片检查失败，暂无法核对透明度。</b> <button type="button" class="small" id="retryPendingBtn">重试载入</button>`
              : html`<b>正在核对 ${pendingIds.length} 张待载入原片的透明度…</b>`)
            : needBg
              ? html`<b>检测到透明背景或透明抠图：推荐使用 PNG 保留透明通道。</b>若导出 JPEG，必须先选择下方的填充底色，避免静默填错颜色。`
              : E.format === 'jpeg'
                ? html`<b>JPEG 不支持透明。</b>如需保留透明请改选 PNG。`
                : E.format === 'tiff16'
                  ? html`<b>TIFF 16 位</b>从原片重新计算基础调整，并写入所选色彩空间的描述文件。含专业调整或局部图层的照片会被拒绝导出。`
                  : E.format==='psd'
                    ? html`<b>PSD 输出为 8 位 RGB。</b> ${flatten?'当前调整无法保留为独立 PSD 图层。可撤销相关调整，或明确选择合并导出。':'PSD 源层可保留；普通照片导出为成片像素层。'}
                        ${list.some(q=>q.meta?.format==='psd' && (q.meta.space.key||(q.meta.space.assumed?'srgb':''))!==E.icc)
                          ?'目标色彩空间与 PSD 来源不同，图层像素可能转换。':''}`
                    : html`<b>PNG 输出为 8 位，保留透明区域</b>，适合透明抠图与无损成片。`);
          const retryBtn = noteEl.querySelector('#retryPendingBtn');
          if (retryBtn) retryBtn.addEventListener('click', () => { pendingFailed = false; update(); });
          d.querySelectorAll('[data-bg]').forEach(b => b.classList.toggle('on', b.dataset.bg === E.bg));
          if (!bgBox.hidden) {
            d.querySelector('#bgChosen').textContent=E.bg?`已确认填充底色：${E.bg.toUpperCase()}`
              :needBg?'请先选择一种填充底色，确认后方可导出 JPEG。'
              :'PSD 源层编辑可能产生透明区域。可以先选择底色，或改用 PNG。';
          }
          const detail=eligible.length<list.length?`，其余 ${list.length-eligible.length} 张将标记原因，可在续做中处理`:'';
          const colorSummary = (plain ? `，其中 ${plain} 张没有调整，色彩与原片相同` : '')
            + (converted ? `，${converted} 张将转换为 sRGB` : '');
          d.querySelector('#expSum').textContent=`本轮导出 ${eligible.length} 张${colorSummary}${detail}。`;
          ok.textContent = pendingIds.length && !pendingFailed ? '正在检查原片…' : (needBg && !E.bg ? '请先确认底色' : `导出 ${eligible.length} 张`);
          ok.disabled = !eligible.length || (D.legacy && blocked.length > 0)
            || (pendingIds.length > 0 && !pendingFailed) || (needBg && !E.bg);
          const rawNotes=FMT.exportPlan(blocked,E.format,E.icc).notes.filter(x=>x.id==='raw');
          const blockedNotes=blocked.filter(q=>!FMT.isRawPreview(q.meta)&&!q.pending)
            .map(q=>({level:'warn',text:q.name+' · '+issueFor(q)}));
          const stickers=eligible.reduce((total,q)=>total+window.StickersUI.list(st(q).pro).length,0);
          const stickerNote=!stickers?'':E.format==='psd'?
            `${stickers} 张贴纸各自保留为独立像素层，隐藏层仍保持隐藏，超出画面的部分不写入。`:
            E.format==='tiff16'?'可见贴纸按 16 位与目标色彩空间合成。':
              E.format==='jpeg'?'可见贴纸随成片合成，半透明边缘会与下方图像或填充底色混合。':'可见贴纸随成片合成，PNG 保留透明通道。';
          setHTML(d.querySelector('#expFmtNotes'),[
            ...[...plan.notes,...rawNotes,...blockedNotes].map(x=>html`<p class="fmt-note ${x.level}">${x.text}</p>`),
            ...(stickerNote?[html`<p class="fmt-note">${stickerNote}</p>`]:[]),
          ]);
          const ackBox = d.querySelector('#expAckBox');
          const reveal = ackBox.hidden && plan.needAck8;
          ackBox.hidden = !plan.needAck8;
          if (reveal) ackBox.scrollIntoView({ block: 'nearest' });
          if (!plan.needAck8) E.ack=false;
          d.querySelector('#expAck').checked = E.ack;
          d.querySelector('#expAckText').textContent = `我已了解：这些照片将导出为 8 位 ${plan.kind.label}，目标色彩空间 ${plan.icc.label}。`;
          if (watermarkError || watermarkMissing(S.watermark)) {
            ok.disabled=true;ok.textContent='请检查水印图片或参数';
            noteEl.textContent=watermarkError||'水印原件缺失，请在「水印」中重新定位。';
          } else if(E.namingError){ok.disabled=true;ok.textContent='请修正文件名';}
          else if(flatten&&!E.flatten){ok.disabled=true;ok.textContent='请确认 PSD 合并导出';}
          else if (blocked.length && (!available.length || D.legacy) && !pendingIds.length) {
            const raw=blocked.some(q=>FMT.isRawPreview(q.meta));
            const refs=blocked.some(q=>missingRefFor(st(q).pro));
            ok.textContent=raw?'RAW 未确认解码':refs?'引用图片缺失':'原件缺失';
            if(refs){noteEl.classList.add('warn');noteEl.textContent='缺少背景图或换装参考图。请在「工程」重新定位，或更换图片后再导出。';}
          }
          else if (plan.needAck8 && !E.ack && !E.only8 && !ok.disabled) { ok.disabled = true; ok.textContent = '请先确认降为 8 位'; }
        };
        d.querySelector('#expIcc').addEventListener('change', e => { E.icc = e.target.value; ackReset(); update(); });
        d.querySelector('#expAck').addEventListener('change', e => { E.ack = e.target.checked;if(E.ack)E.only8=false; update(); });
        d.querySelectorAll('[data-bg]').forEach(b => b.addEventListener('click', () => { E.bg = b.dataset.bg; update(); }));
        d.querySelector('#bgCustom').addEventListener('input', e => { E.bg = e.target.value.toLowerCase(); update(); });
        d.querySelector('#usePngBtn').addEventListener('click', () => {
          E.format = 'png';
          ackReset();
          d.querySelector('input[name="format"][value="png"]').checked = true;
          update();
        });
        d.querySelectorAll('input[name="scope"]').forEach(r => r.addEventListener('change', () => { E.scope = r.value; ackReset(); pendingFailed = false; update(); }));
        d.querySelectorAll('input[name="format"]').forEach(r => r.addEventListener('change', () => { E.format = r.value; ackReset(); update(); }));
        d.querySelector('#expOnly8').onchange=e=>{E.only8=e.target.checked;if(E.only8)E.ack=false;E.flatten=false;update();};
        d.querySelector('#expFlatten').onchange=e=>{E.flatten=e.target.checked;update();};
        d.querySelectorAll('.export-naming input').forEach(el=>el.oninput=update);
        update();
        return () => { alive=false;previewTarget=null;paint(); };
      },
    });
  }
  function exportPhotoIssue(p,pro,format,icc) {
    if(!p||p.missing)return '原件缺失，请重新定位后重试。';
    if(p.pending)return '原片尚未载入，请重试载入后再导出。';
    if(FMT.isRawPreview(p.meta))return 'RAW 解码状态未确认，请重新导入原件。';
    if(missingRefFor(pro))return '背景图或换装参考图缺失，请重新定位后重试。';
    if(pro?.localResult && [...(p.localDamage||[])].some(s=>s.pro?.localResult?.resultDigest===pro.localResult.resultDigest))
      return '本地结果文件损坏，请回到之前的有效步骤。';
    return pro?.localResult && format ? FMT.localExportIssue(format,icc) : '';
  }
  const exportPlanForIds = (ids, format, icc) => FMT.exportPlan(ids.map(byId).filter(Boolean), format, icc);
  // 普通 8 位 JPEG/PNG 默认沿用原请求；需确认位深、TIFF16 或非默认空间时显式传 icc。
  const iccField = (format, icc, needsAck8) => (icc && (icc !== 'srgb' || format === 'tiff16' || needsAck8)) ? icc : null;
  const exportLine = (format, icc) => `${FMT.kindOf(format).label} · 目标色彩空间 ${(FMT.ICC_TARGETS.find(t => t.key === (icc || 'srgb')) || FMT.ICC_TARGETS[0]).label}`;
  async function doExport(items, format, bg = null, requireBg = format === 'jpeg', opts = {}) {
    const n = items.length;
    const req = { items, format,...FMT.outputFields(opts) };
    if (bg) req.bg = bg;
    if (requireBg || format === 'jpeg') req.requireBg = true;
    const plan = exportPlanForIds(items.map(i => i.id), format, opts.icc);
    if (plan.needAck8 && opts.confirm8bit !== true && (await confirm8Export(plan))!=='yes') return;
    const field = iccField(format, opts.icc, plan.needAck8);
    if (field) req.icc = field;
    if (plan.needAck8) req.confirm8bit = true;
    const res = await busy(`正在导出 ${n} 张原尺寸副本…`, () => YJ.call('export', req));
    if (!res || res.cancelled) { toast('已取消导出，编辑没有改变'); return; }
    const files = (Array.isArray(res.files) ? res.files : []).map(f => clean(f, 600)).filter(Boolean);
    const errs = listErrors(res.errors);
    const allFailed = !files.length && errs.length > 0;
    modal({
      title: allFailed ? '导出未完成' : errs.length ? '部分照片已导出' : '导出完成',
      body: html`<p>成功 ${files.length} 张${errs.length ? `，失败 ${errs.length} 项` : ''}${files.length && format === 'jpeg' ? `。JPEG 透明区域已按${bg ? '选定底色 ' + bg.toUpperCase() : '白色'}填充` : ''}。</p>
        ${files.length ? html`<p class="tiny">${exportLine(format, opts.icc)}${plan.needAck8 ? ' · 已按确认输出为 8 位' : ''}</p>` : ''}
        ${files.length ? html`<ul class="paths">${files.map(f => html`<li title="${f}"><b>${baseName(f)}</b><small>${dirName(f)}</small></li>`)}</ul>` : ''}
        ${errs.length ? errorsHTML(errs) : ''}
        ${allFailed ? html`<p class="muted">编辑没有改变，可以重试或更换保存位置。</p>` : ''}`,
      ok: allFailed ? '重试' : '完成',
      cancel: allFailed ? '关闭' : null,
      onOk: () => allFailed ? () => doExport(items, format, bg, requireBg, { ...opts, confirm8bit: false }) : undefined,
    });
  }

  // Project snapshots carry edit data, never preview bytes or filesystem permissions.
  const D={ready:false,legacy:false,broken:false,name:'自动保存',key:null,jobs:[],scope:'all',meta:{favorites:[],recent:[]}};
  let saving=null, revision=0,written=0,saveTimer=0,metaWrite=Promise.resolve(),metaOk=true,pause=false,activeWork=null,projectGen=0,pendingTask=null;
  let savedState=null;
  const hasPro = p=>Object.keys(p||{}).length>0;
  const visible = p=>D.scope==='all'||(D.scope==='edited'?edited(p):D.scope==='star'?p.stars>=4:D.scope==='failed'?p.failed||p.missing:!!p[D.scope]);
  function status(msg,warn=false){
    const b=$('saveStatus'); b.textContent=msg;b.title=D.name+' · '+msg;b.classList.toggle('warn',warn);
  }
  function dirty(){
    if(!D.ready||D.legacy||(!S.photos.length&&!S.printSettings))return;
    revision++;status('正在保存…');
    clearTimeout(saveTimer);saveTimer=setTimeout(()=>flush().catch(()=>{}),240);
  }
  function packProjectTable(lut) {
    if (lut.name !== undefined || lut.size < 33) return lut;
    const {size,values} = lut;
    const use32 = values.every(x=>Math.fround(x) === x), stride=use32 ? 4 : 8;
    const buffer = new DataView(new ArrayBuffer(values.length*stride));
    values.forEach((number,i)=>use32 ? buffer.setFloat32(i*stride,number,true) : buffer.setFloat64(i*stride,number,true));
    const bytes = new Uint8Array(buffer.buffer);
    let text = '';
    for (let i=0;i<bytes.length;i+=16384) text += String.fromCharCode(...bytes.subarray(i,i+16384));
    return {size,rgb:(use32?'f32.':'f64.')+btoa(text)};
  }
  function unpackProjectTable(table) {
    if (!table || !Number.isInteger(table.size) || table.size < 2 || table.size > 65) throw Error('工程色表尺寸无效。');
    const {size,rgb,values,name} = table;
    if (rgb === undefined) {
      if (!YJ.color.validLut({size,values})) throw Error('工程色表数值无效。');
      return name === undefined ? {size,values} : {size,values,name};
    }
    if (typeof rgb !== 'string') throw Error('工程色表编码无效。');
    const stride = rgb.startsWith('f32.') ? 4 : rgb.startsWith('f64.') ? 8 : 0;
    const base64 = rgb.slice(4), count = 3*size**3, expected = count*stride;
    if (!stride || size < 33 || Object.keys(table).length !== 2 || base64.length !== 4*Math.ceil(expected/3)) throw Error('工程色表长度无效。');
    const text = atob(base64);
    if (text.length !== expected || btoa(text) !== base64) throw Error('工程色表编码无效。');
    const view = new DataView(Uint8Array.from(text,byte=>byte.charCodeAt(0)).buffer);
    const decoded = Array.from({length:count},(_,i)=>stride === 4 ? view.getFloat32(i*stride,true) : view.getFloat64(i*stride,true));
    if (!YJ.color.validLut({size,values:decoded})) throw Error('工程色表数值无效。');
    return {size,values:decoded};
  }

  function snapshot(opts={}){
    const photos=S.photos.map(p=>{
      const {id,name,width,height,log,idx,checked,stars,flag,review,failed,points,layers,masks,versions}=p;
      const row={id,name,width,height,log,idx,checked,stars,flag,review,failed:!!failed,points,layers,masks,versions};
      if (opts.candidate?.p === p) {
        const {next,label} = opts.candidate;
        row.log = log.slice(0,idx+1);
        row.log.push({...next,name:label});
        if (row.log.length > 300) row.log.splice(1,1);
        row.idx = row.log.length-1;
        syncSlots(row,next.pro);
      }
      return row;
    });
    const jobs=D.jobs.map(j=>{
      const copy={...j,rows:j.rows.map(r=>{
        const row={...r};
        if(row.file){if(!row.fileName)row.fileName=baseName(row.file);delete row.file;}
        return row;
      })};
      if(opts.portable && copy.kind==='export') delete copy.token;
      delete copy.confirm8bit;
      return copy;
    });
    const tables=[],index=new Map();
    const DROP_SNAP = new Set(['analysis', 'analysisP', 'portraitCache', 'previewCache', 'landmarks', 'personMask', 'px', 'thumb', 'src']);
    const state=JSON.parse(JSON.stringify({schema:2,space:'original-upright-normalized',photos,curId:S.curId,scope:D.scope,
      mode:S.mode==='tether'?'quick':S.mode,...(S.printSettings?{printSettings:S.printSettings}:{}),format:S.format,icc:S.icc,...(S.naming?{naming:S.naming}:{}),...(S.watermark?{watermark:S.watermark}:{}),batches:S.batches,jobs},(key,val)=>{
        if(DROP_SNAP.has(key))return undefined;
        if(key!=='lut'||!val?.values)return val;
        const {size,values,name,...extra}=val;
        // Keep unexpected fields distinguishable so deduplication cannot hide them from validation.
        const str=JSON.stringify({size,values,name,...extra});
        if(!index.has(str)){index.set(str,tables.length);tables.push(packProjectTable(val));}
        return {table:index.get(str)};
      }));
    state.tables=tables;return state;
  }
  function flush(){
    clearTimeout(saveTimer);
    if(saving)return saving;
    saving=(async()=>{
      while(D.ready && written<revision){
        const n=revision,state=snapshot();
        const req=D.key?{state,key:D.key}:{state};
        const res=await YJ.call('saveProject',req);
        savedState=state;
        written=n;D.name=res.name||D.name;D.key=res.key||D.key;
      }
      if(D.ready&&!D.legacy&&(D.key||S.photos.length||S.printSettings))status('已自动保存');
    })().catch(e=>{status('保存失败 · 重试',true);toast('工程未保存：'+e.message);throw e;}).finally(()=>{saving=null;});
    return saving;
  }
  window.yjFlush=async()=>{
    try{
      pause=true;
      if(activeWork)await activeWork;
      if(S.busy||materialTxn)return false;
      if(!D.legacy&&(!D.ready||D.broken))return false;
      clearInstructionLocal();
      window.LocalTools?.invalidate();
      await window.LocalTools?.wait();
      await tetherUI.disconnect();
      await flush();await metaWrite;return written===revision&&metaOk;
    }catch{return false;}
  };
  function metaDirty(){
    const meta=clone(D.meta);
    metaOk=false;
    metaWrite=metaWrite.then(()=>YJ.call('saveMeta',{meta})).then(()=>{metaOk=true;},e=>{metaOk=false;toast('收藏或最近使用未保存：'+e.message);});
  }
  function rememberLook(name){
    D.meta.recent=[name,...D.meta.recent.filter(x=>x!==name)].slice(0,40);
    if(!D.legacy)metaDirty();
  }
  function validState(state){
    const valid=step=>Array.isArray(step?.v)&&step.v.length===10&&step.v.every(x=>Number.isInteger(x)&&Math.abs(x)<=100)&&
      (!step.layer||(Array.isArray(step.layer.base)&&Array.isArray(step.layer.target)));
    if(!state||state.schema!==2||!Array.isArray(state.photos)||!state.photos.every(x=>x&&typeof x.id==='string'&&Array.isArray(x.log)&&
      x.log.every(valid)&&Number.isInteger(x.idx)&&!!x.log[x.idx]&&Array.isArray(x.versions)&&x.versions.every(y=>valid(y.step)))||
      !Array.isArray(state.batches)||!state.batches.every(b=>Number.isInteger(b.no)&&Array.isArray(b.entries)&&b.entries.every(e=>valid(e.before)&&valid(e.after)))||
      !Array.isArray(state.jobs)||!state.jobs.every(j=>['sync','export'].includes(j.kind)&&Array.isArray(j.rows)&&j.rows.every(r=>typeof r.id==='string'&&valid(r.item)&&(j.kind!=='export'||r.item.id===r.id)&&(!r.item.id||r.item.id===r.id))))
      throw Error('工程记录不完整，无法恢复。');
    return state;
  }
  function hydratePhoto(p, ph){
    const q=newPhoto(ph);
    Object.assign(p,{name:q.name,src:q.src,thumb:q.thumb,width:q.width||p.width,height:q.height||p.height,
        hasAlpha:q.hasAlpha,meta:q.meta,warnings:q.warnings,psdLayers:q.psdLayers,analysis:null,analysisKey:null,analysisP:null,analysisPKey:null,
      missing:false,pending:false,failed:false,el:null,tkey:'',px:null,tpx:null,geometry:'',geomSrc:''});
  }
  function loadPending(priorityIds=[],halted=()=>false){
    if(D.legacy)return Promise.resolve({progressed:0,failed:false});
    const gen=projectGen;
    const runBatch=async()=>{
      let stepSize=16, totalProgressed=0, failed=false;
      while(gen===projectGen&&!halted()){
        const prio=new Set(priorityIds.map(String));
        const pending=S.photos.filter(p=>p.pending);
        if(!pending.length)break;
        pending.sort((a,b)=>(prio.has(String(b.id))?1:0)-(prio.has(String(a.id))?1:0));
        const chunk=pending.slice(0,stepSize);
        let res;
        try{res=await YJ.call('projectPhotos',{ids:chunk.map(p=>p.id)});}
        catch(e){failed=true;toast('分批载入原片失败：'+e.message);break;}
        if(gen!==projectGen||halted())return {progressed:totalProgressed,failed};
        let progressed=0, curUpdated=false;
        const map=new Map((res.photos||[]).map(ph=>[String(ph.id),ph]));
        for(const p of chunk){
          const ph=map.get(String(p.id));
          if(okPhoto(ph)){
            hydratePhoto(p,ph);progressed++;
            if(photo()===p)curUpdated=true;
          }else if(ph?.missing||!ph){
            p.pending=false;p.missing=true;progressed++;
            if(photo()===p)curUpdated=true;
          }
        }
        totalProgressed+=progressed;
        if(progressed>0){
          stepSize=16;
          $('strip').replaceChildren();
          if(curUpdated){$('base').dataset.id='';$('base').dataset.geometry='';select(photo());}
          else syncStrip();
        }else if(stepSize>1){
          stepSize=1;
        }else{
          chunk[0].pending=false;chunk[0].missing=true;
          totalProgressed++;
          syncStrip();
        }
      }
      return {progressed:totalProgressed,failed};
    };
    const next=(pendingTask||Promise.resolve()).then(runBatch,runBatch);
    const tracked=next.finally(()=>{if(pendingTask===tracked)pendingTask=null;});
    pendingTask=tracked;
    return tracked;
  }
  function restore(res){
    const raw=res.state;
    const runtimeTables=raw?.tables?.map(unpackProjectTable);
    const state=raw?validState(JSON.parse(JSON.stringify({...raw,tables:undefined}),(key,v)=>{
      if(key==='lut'&&v?.table!=null){const lut=Number.isInteger(v.table) && runtimeTables?.[v.table];if(!lut)throw Error('工程缺少色表');return lut;}
      return v;
    })):{photos:[],jobs:[],batches:[]};
    const files=new Map((res.photos||[]).map(ph=>[ph.id,ph]));
    const photos=state.photos.map(o=>{
      const ph=files.get(o.id),p=newPhoto(okPhoto(ph)?ph:ph?.pending?{id:o.id,name:ph.name||o.name,width:o.width,height:o.height,src:'',pending:true}:{id:o.id,name:o.name,width:o.width,height:o.height,src:'',missing:true});
      for(const k of ['log','idx','checked','stars','flag','review','failed','points','masks','layers','versions']) if(o[k]!=null)p[k]=o[k];
      // 仅对旧版 0.2.0 工程一次性把独立 points 迁移到当前步骤的 pro.protect
      if(Array.isArray(o.points)&&o.points.length&&!st(p).pro?.protect){
        const cur=st(p);
        const migrated=o.points.map(pt=>Array.isArray(pt)?{x:pt[0],y:pt[1],r:pt[2]??0.018}:pt);
        cur.pro={...(cur.pro||{}),protect:{points:clone(migrated),strokes:[]}};
      }
      syncSlots(p,st(p).pro);
      return p;
    });
    window.AIUI?.leave();
    clearInstructionLocal();
    window.LocalTools?.invalidate();
    projectGen++;
    printUI.leave();tetherUI.reset();printOrder=[];
    backgrounds.clear(); missingBackgrounds.clear();
    for (const a of res.backgrounds || []) backgrounds.set(a.id,a);
    for (const a of res.missingBackgrounds || []) missingBackgrounds.set(a.id,a);
    stickerAssets.clear();
    for (const item of res.stickers || []) {
      const a=window.StickersUI.asset(item);
      if (a) stickerAssets.set(a.id,a);
    }
    D.ready=false;clearTimeout(saveTimer);revision=written=0;savedState=raw??null;
    D.name=res.name||'自动保存';D.key=res.key;D.jobs=state.jobs;
    D.scope=state.scope||'all';$('scope').value=D.scope;
    S.batches=state.batches; S.batches.forEach(b=>b.at=new Date(b.at));batchSeq=S.batches.reduce((n,b)=>Math.max(n,b.no),0);
    S.photos=photos;S.curId=null;S.anchor=null;S.view='after';S.hold=false;S.live=null;
    S.printSettings=state.printSettings||null;S.naming=state.naming||null;S.watermark=state.watermark||null;S.bg=null;previewTarget=null;
    S.format=FMT.kindOf(state.format).key;S.icc=FMT.ICC_TARGETS.some(t=>t.key===state.icc)?state.icc:'srgb';S.mode=['pro','portrait','layers','extend','ai-gen','local','quick','color','style','filter','history','watermark','print'].includes(state.mode)?state.mode:'quick';
    $('strip').replaceChildren();$('base').dataset.id='';$('base').dataset.geometry='';lru.length=0;analysisLru.length=0;
    D.ready=true;D.broken=false;
    if(photos.length)select(byId(state.curId)||photos[0],false);else refresh(false);
    status(photos.length?'已恢复工程':'本机工程');
    if(photos.some(p=>p.pending))loadPending(photo()?[photo().id]:[]);
    if(photos.some(p=>p.missing))toast('部分原件缺失，选中缺失照片后可重新定位。');
    else if(missingBackgrounds.size)toast('工程有缺失的引用图片，可在「工程」中重新定位。');
    else if(D.jobs.length)toast('有未完成任务，点胶片条上方「续做」查看。');
  }
  async function switchProject(key){
    discardColor(false);
    window.AIUI?.invalidate();
    clearInstructionLocal();
    window.AIGenUI?.invalidate();
    window.LocalTools?.invalidate();
    await busy('正在切换工程…',async()=>{
      await window.LocalTools?.wait();
      await tetherUI.disconnect();
      await flush();
      const res=key===null?await YJ.call('newProject'):await YJ.call('openProject',key?{key}:{});
      if(!res.cancelled){
        try{restore(res);}catch(e){D.ready=false;D.broken=true;status('恢复失败',true);renderHeader();renderPanel();throw e;}
      }
    });
  }
  async function bootProject(){
    try{
      await busy('正在恢复工程…',async()=>{
        const {recent}=await YJ.call('recentProjects');
        D.ready=true;D.broken=false;
        if(recent?.length)restore(await YJ.call('openProject',{key:recent[0].key}));
        try{const {meta}=await YJ.call('loadMeta');if(Array.isArray(meta?.favorites)&&Array.isArray(meta?.recent))D.meta=meta;}catch(e){toast(e.message);}
      });
    }catch(e){
      if(!D.ready&&/未知操作|unsupported|请求无效/i.test(e.message)){D.legacy=true;D.broken=false;status('兼容模式 · 未保存',true);renderHeader();}
      else{D.ready=false;D.broken=true;status('恢复失败',true);renderHeader();toast('工程恢复失败，请从工程菜单重新打开或新建。'+e.message);}
    }
  }
  async function projects(){
    const {recent}=await busy('读取最近工程…',()=>YJ.call('recentProjects'));
    modal({title:'工程 · '+D.name,body:html`
      <div class="row deepRow"><button data-project="new">新建</button><button data-project="open">打开…</button>
      <button data-project="saveProjectAs" ${S.photos.length?'':'disabled'}>另存为…</button>
      <button data-project="portableProject" ${S.photos.length?'':'disabled'}>导出可携带工程…</button></div>
      <p class="muted">本地工程自动保存编辑与历史。可携带工程包含照片、历史引用的背景和已清洗的贴纸，请留意磁盘空间和隐私。</p>
      ${missingBackgrounds.size ? html`<h3>缺失的引用图片（背景、换装或水印）</h3>${Array.from(missingBackgrounds.values(),a=>html`<button class="recent" data-project="relinkBackground" data-bg-id="${a.id}">重新定位 · ${a.name}</button>`)}` : ''}
      <h3>最近打开</h3>${recent.map((r,i)=>html`<button class="recent" data-recent="${i}">${r.name} ${r.key===D.key?' · 当前':''}</button>`)}
      ${photo()?html`<hr><button data-project="relink">重新定位当前原件…</button>`:''}`,
      ok:'立即保存',cancel:'关闭',onOk:()=>()=>flush(),onOpen:d=>{
        d.querySelectorAll('[data-project],[data-recent]').forEach(b=>b.onclick=()=>{
          closeDlg();const op=b.dataset.project;
          run(async()=>{
            if(op==='relink')return relink();
            if(op==='relinkBackground'){
              const a=missingBackgrounds.get(b.dataset.bgId);
              if(a && await pickBackground(a)) renderPanel();
              return;
            }
            if(!op)return switchProject(recent[+b.dataset.recent].key);
            if(op==='new'||op==='open')return switchProject(op==='new'?null:undefined);
            window.AIUI?.invalidate();
            clearInstructionLocal();
            window.AIGenUI?.invalidate();
            await busy('保存工程…',async()=>{
              await tetherUI.disconnect();
              if (stagesWithDamage()) throw Error('工程含损坏的本地结果，请先回到有效步骤。');
              const state=snapshot({portable:op==='portableProject'});
              const res=await YJ.call(op,{state}); if(res.cancelled)return;
              if(op==='saveProjectAs'){
                window.LocalTools?.invalidate();
                projectGen++;
                D.ready=true;D.name=res.name;D.key=res.key;written=revision;savedState=state;
                printUI.update();
                if (['ai','ai-gen','local'].includes(S.mode)) renderPanel();
                status('已另存工程');
              }
              toast('已保存 · '+res.name);
            });
          },'工程操作失败');
        });
      }});
  }
  async function relink(){
    const p=photo();if(!p)return;
    const r=await busy('正在比对原件指纹…',()=>YJ.call('relink',{id:p.id}));
    if(r.cancelled)return;
    if(!okPhoto(r.photo))throw Error('原件无法重新打开');
    hydratePhoto(p,r.photo);
    $('base').dataset.id='';$('base').dataset.geometry='';$('strip').replaceChildren();select(p);await flush();toast('已验证并重新定位原件');
  }
  function versionsHTML(p){
    return html`<button class="wide" data-act="snapshot">保存当前版本…</button>
      ${p.versions.map((v,i)=>html`<button class="wide small" style="margin-top:5px" data-act="restore" data-n="${i}">恢复 · ${v.name}</button>`)}`;
  }
  function saveVersion(){
    const p=photo();modal({title:'保存当前版本',body:html`<input id="versionName" type="text" maxlength="40" value="版本 ${p.versions.length+1}">`,ok:'保存',onOk:()=>{
      const name=clean($('versionName').value,40);if(!name)return false;
      p.versions.unshift({name,step:clone(st(p))});refresh();
    }});
  }
  // Coalesce live drags. In-flight renders are not allowed to paint another frame.
  let paintSeq=0,pendingFrame=null,painting=false,nativeTimer=0;
  function clearNative(p){
    ++paintSeq; pendingFrame=null; frameKey=''; clearTimeout(nativeTimer);nativeTimer=0;
    if(p.outputRatio||p.geometry||$('base').dataset.geometry){
      p.outputRatio=0;p.geometry='';p.geomSrc='';$('base').dataset.geometry='';$('base').src=p.src;fit();
    }
  }
  let frameKey='', previewRequest=Promise.resolve();
  function requestPreview(payload,assertCurrent=()=>{}) {
    const next=previewRequest.then(async()=>{
      assertCurrent();
      const p=byId(payload.id), step=p && st(p);
      const isLocal=step?.pro?.localResult && step.pro.localResult.resultDigest===payload.pro?.localResult?.resultDigest;
      try {
        const result=await YJ.call('preview',payload);
        if (isLocal && p.localDamage?.delete(step) && photo()===p && st(p)===step) syncLocalDamage(p);
        return result;
      } catch (e) {
        if (isLocal && /ASSET_INVALID|(?:本地结果|结果资产|本地处理结果).*(?:损坏|缺失|无效)/i.test(e.message)) {
          (p.localDamage ||= new Set()).add(step);
          if (photo()===p && st(p)===step) syncLocalDamage(p);
        }
        throw e;
      }
    });
    previewRequest=next.catch(()=>{});
    return next;
  }
  function invalidateEffect() {
    $('effect').classList.add('stale');$('after').dataset.id='';
    $('base').style.visibility='';$('base').style.clipPath='';
  }
  function usePreviewOptions(pro) {
    return (previewTarget||S).format==='psd' || !!(S.watermark || pro?.psdLayers);
  }
  function previewOptions() {
    const target=previewTarget||S;
    return {
      format:target.format,icc:target.icc,
      ...(target.format==='psd'?{flattenPSD:Boolean(target.flattenPSD)}:{}),
      ...(target.bg?{bg:target.bg}:{}),
      ...(S.watermark?{watermark:S.watermark}:{}),
    };
  }
  function scheduleNative(p,v,pro){
    const special=!!watermarkError || usePreviewOptions(pro);
    const options=special?clone(previewOptions()):{};
    const key=JSON.stringify([projectGen,p.id,v,pro,options,watermarkError,watermarkMissing(S.watermark)]);
    if(special&&key===frameKey) {
      if($('effect').classList.contains('stale')&&!S.hold&&S.view!=='orig')
        setHTML($('labels'),html`<span>原图 · 预览待更新</span>`);
      return;
    }
    frameKey=key;
    const seq=++paintSeq;
    cancelAnimationFrame(paintTick);
    clearTimeout(nativeTimer);
    pendingFrame=null;
    if(special){
      invalidateEffect();
      if(!S.hold&&S.view!=='orig')setHTML($('labels'),html`<span>原图 · 预览待更新</span>`);
      if(watermarkError){setHint(watermarkError);return;}
      if(watermarkMissing(S.watermark)){setHint('预览失败：水印原件缺失，请在「水印」中重新定位。');return;}
      setHint('原生预览更新中…');
    }
    pendingFrame={seq,p,v:v.slice(),pro:clone(pro),options,special,gen:projectGen};
    nativeTimer=setTimeout(()=>{nativeTimer=0;nextFrame();},special?120:38);
  }
  async function nextFrame(){
    if(painting||!pendingFrame||nativeTimer)return;
    const {seq,p,v,pro,options,special,gen}=pendingFrame;pendingFrame=null;painting=true;
    const current=()=>photo()===p&&seq===paintSeq&&gen===projectGen;
    try{
      const geometry=Object.fromEntries(['turn','flipX','flipY','tiltX','tiltY','angle','crop'].filter(k=>pro[k]!=null).map(k=>[k,pro[k]]));
      const gkey=JSON.stringify(geometry);
      const res=await requestPreview({id:p.id,v,pro,...options},()=>{if(!current())throw Error('预览已更新');});
      if(!current())return;
      trackBackground(pro,res);
      const image=new Image();image.src=res.src;await image.decode();
      if(!current())return;
      if($('base').dataset.geometry!==gkey||p.geometry!==gkey){
        const base=hasPro(geometry)?(p.geometry===gkey&&p.geomSrc?p.geomSrc:(await requestPreview({id:p.id,v:YJ.zero(),pro:geometry},()=>{if(!current())throw Error('预览已更新');})).src):p.src;
        if(!current())return;
        $('base').src=base;$('base').dataset.geometry=p.geometry=gkey;p.geomSrc=hasPro(geometry)?base:'';
      }
      const c=$('after');c.width=image.naturalWidth;c.height=image.naturalHeight;
      c.getContext('2d').drawImage(image,0,0);c.dataset.id=p.id;
      $('effect').classList.remove('stale');p.outputRatio=c.width/c.height;fit();
      const orig=S.hold||S.view==='orig', dual=S.view==='dual'&&!S.hold, cutTrans=!!(res.bgMissing||p.hasAlpha||(pro?.cutout?.enabled&&(pro.cutout.bgMode||'transparent')==='transparent'));
      $('base').style.visibility=(!orig&&!dual&&cutTrans)?'hidden':'';
      $('base').style.clipPath=(dual&&cutTrans)?`inset(0 ${100-S.split}% 0 0)`:'';
      const guarded=guardOn(p);
      if(S.mode==='pro'&&!guarded)window.ProUI?.painted(c);
      if(S.mode==='portrait'&&!guarded)window.PortraitUI?.painted(c);
      if(S.mode==='layers'&&!guarded)window.LayersUI?.painted(c);
      if(S.mode==='extend'&&!guarded)window.ExtendUI?.painted?.(c);
      if(S.mode==='ai'&&!guarded)window.AIUI?.painted(c);
      if(S.mode==='style')window.StyleUI?.painted?.(c);
      if(special)setHTML($('labels'),dual?html`<span>原图</span><span>修后</span>`:html`<span>${orig?'原图':'修后'}</span>`);
      const warnings=listErrors(res.warnings);
      setHint(warnings.length?html`${stageHint(p)}<ul>${warnings.map(w=>html`<li>${w}</li>`)}</ul>`:stageHint(p));
    }catch(e){
      if(current()){
        $('effect').classList.add('stale');$('after').dataset.id='';p.outputRatio=0;
        frameKey='';invalidateEffect();
        if(special)setHint(html`原生预览失败：${clean(e.message,140)}。当前仅显示原片。<button type="button" class="small" data-act="retry-native">重试</button>`);
        else if(hpOn(p))setHint(html`高精度预览失败（${clean(e.message,80)}）：旧预览已清除，没有用 8 位画布代替。<button type="button" class="small" data-act="retry-px">重试</button>`);
        else setHint(html`渲染失败 · ${clean(e.message)} <button class="small" data-act="relink">定位原件</button>`);
      }
    }finally{painting=false;if(pendingFrame)nextFrame();}
  }
  async function referencePixels(){
    const res=await YJ.call('reference');
    if(res.cancelled)return;
    if(!res.photos?.length)throw Error(res.errors?.join('、')||'无法读取参考');
    return YJ.decode(res.photos[0].src,800);
  }
  async function pair(){
    const p=photo();if(!p)return;
    modal({title:'反推前后两张照片',body:html`<p>当前照片的原片作为「之前」。请选择同一构图的修后图。估算结果仅包含可保存的基础光色。</p>`,ok:'选择修后图…',onOk:()=>async()=>{
      const r=await busy('核对构图和色彩…',async()=>{
        const ref=await referencePixels();if(!ref)return;
        return Match.pair(await YJ.decode(p.src,800),ref);
      });
      if(!r)return;
      modal({title:r.aligned?'构图匹配 · 已反推光色':'构图不符 · 改用参考追色',body:html`<p>${r.reason}</p>${diffListHTML(st(p).v,r.v)}<p>替换八项基础光色。构图和专业参数保留，可撤销。</p>`,ok:'套用估算',onOk:()=>()=>{
        edit(r.aligned?'双图反推':'参考追色',n=>{n.layer=YJ.layer(r.aligned?'双图反推':'参考追色',r.v,'all',curBase(p));n.v=r.v;});
      }});
    }});
  }
  async function adapt(){
    const list=checked().length?checked():[photo()];
    const rows=await busy('逐张分析光色…',async()=>{
      const ref=await referencePixels();if(!ref)return;
      return Promise.all(list.map(async p=>{
        try{
          if(p.missing)throw Error('请先定位原件');
          const r=Match.adapt(await YJ.decode(p.src,600),ref);
          return {id:p.id,item:{id:p.id,v:clampV(r.v)},before:st(p),review:r.review,reason:r.reason};
        }catch(e){return {id:p.id,error:e.message};}
      }));
    });
    if(!rows)return;
    modal({title:'自适应追色 · 逐张确认',body:html`<p>根据每张原图重新估算光色。已有调整默认保留，勾选后替换八项基础值。可在记录中整批撤销。</p>
      ${rows.map((r,i)=>html`<label class="opt"><input type="checkbox" data-adapt="${i}" ${r.error?'disabled':edited(byId(r.id))?'':'checked'}><span>${byId(r.id).name}<small>${r.error||summary(r.item.v)}</small><small>${r.reason}</small></span></label>`)}`,
      ok:'应用追色',onOk:()=>{
        const accepted=[...dlg.querySelectorAll('[data-adapt]:checked')].map(x=>rows[+x.dataset.adapt]);
        if(!accepted.length){toast('请至少勾选一张');return false;}
        return ()=>newSync('自适应追色','参考图',accepted);
      }});
  }
  // Queues persist an immutable recipe per item. A receipt is keyed by batch UUID + index.
  function syncJob(src,sv,plan,keys,withPortrait=false,pendingReviewIds=[]){
    if(D.legacy)return oldApplySync(src,sv,plan,keys);
    for(const rid of pendingReviewIds){const rq=byId(rid);if(rq)rq.review=true;}
    const parts=[SYNC.light,SYNC.color].filter(g=>g.items.some(i=>keys.includes(i))).map(g=>g.label);
    if(withPortrait)parts.push('人像');
    const label=parts.join('+')||'同步';
    return newSync(label,src.name,plan.map(entry=>{
      const p=entry.q||entry, before=st(p), v=before.v.slice();
      (entry.keys||keys).forEach(i=>v[i]=sv[i]);
      const item={id:p.id,v};
      if(entry.portraitPatch){
        item.portraitPatch=entry.portraitPatch;
        item.targetFace=entry.targetFace||'01';
        if(entry.targetBox)item.targetBox=entry.targetBox;
      }
      return {id:p.id,before,item,autoVersion:!!entry.autoVersion};
    }));
  }
  function newSync(label,src,rows){
    const no=++batchSeq;
    const norm=rows.map(r=>({...r,item:r.item?.id==null?{...r.item,id:r.id}:r.item}));
    S.batches.unshift({no,label,src,entries:[],at:new Date(),undone:false});
    return enqueue({kind:'sync',no,rows:norm});
  }
  async function startExport(items,format,bg=null,requireBg=format==='jpeg',opts={}){
    if(D.legacy)return doExport(items,format,bg,requireBg||format==='jpeg',opts);
    if(activeWork||D.broken)return;
    pause=false;
    const gen=projectGen,batch=crypto.randomUUID();
    const result=await busy('选择导出目录…',()=>YJ.call('beginExport',{batch,ids:items.map(item=>item.id)}));
    if(result.cancelled||pause||gen!==projectGen){toast('已取消导出，编辑没有改变');return;}
    const job={kind:'export',batch,token:result.token,format,...FMT.outputFields(opts),rows:items.map(item=>({id:item.id,item}))};
    if(bg)job.bg=bg;
    if(requireBg||format==='jpeg')job.requireBg=true;
    job.icc=FMT.ICC_TARGETS.some(t=>t.key===opts.icc)?opts.icc:'srgb';
    return enqueue(job,opts.only8?'skip':new Set(opts.approved||[]));
  }
  function enqueue(job,confirmed8=null){
    if(!D.ready)throw Error('请先打开或新建可写工程');
    if(!job.batch)job.batch=crypto.randomUUID();
    D.jobs.unshift(job);return processJob(job,null,confirmed8);
  }
  function processJob(job,single,confirmed8=null){
    if(activeWork)return activeWork;
    pause=false;
    activeWork=doJob(job,single,confirmed8).finally(()=>{activeWork=null;});return activeWork;
  }
  $('pauseWork').onclick=()=>{pause=true;$('pauseWork').textContent='正在完成当前项…';};
  $('progressBox').oncancel=e=>{e.preventDefault();$('pauseWork').click();};
  async function checkpoint(){ dirty();await flush(); }
  async function doJob(job,single,confirmed8){
    const isExport=job.kind==='export',batch=S.batches.find(b=>b.no===job.no);
    if(!D.ready||D.broken||(!isExport&&(!batch||batch.undone)))throw Error('任务不可恢复');
    const rows=job.rows,done=()=>rows.filter(x=>x.done).length;
    const remaining=rows.filter((r,idx)=>!r.done&&(single==null||single===idx));
    const box=$('progressBox'),bar=$('progressBar');
    const gen=projectGen, halted=()=>pause||projectGen!==gen;
    const progress=()=>{
      bar.max=rows.length;bar.value=done();
      $('progressName').textContent=(isExport?'导出副本':'批量同步')+' · '+rows.length+' 张';
      $('pauseWork').textContent=isExport?'取消导出':'安全暂停';$('progressNote').textContent='准备任务…';box.showModal();
    };
    const attempted=new Set();

    try{
      progress();
      S.busy=true;
      await checkpoint();
      if(halted())return;
      const needPending=remaining.map(r=>byId(r.id)).filter(q=>q?.pending).map(q=>q.id);
      if(needPending.length)await loadPending(needPending,halted);
      if(halted())return;
      const readyRows=isExport?remaining.filter(r=>!exportPhotoIssue(byId(r.id),r.item.pro,job.format,job.icc)):[];
      const plan=isExport?exportPlanForIds(readyRows.map(r=>r.id),job.format,job.icc):null;
      const needsApproval=readyRows.filter(r=>FMT.needs8BitConfirmation(byId(r.id).meta,job.format));
      if(confirmed8!=='skip' && needsApproval.some(r=>!confirmed8?.has(r.id))){
        S.busy=false;box.close();
        const choice=await confirm8Export(plan,plan.down.length<readyRows.length);
        if(halted()||!choice)return;
        confirmed8=choice==='yes'?new Set(needsApproval.map(r=>r.id)):'skip';
        progress();S.busy=true;
      }
      if(isExport&&!job.token){
        $('progressNote').textContent='请选择导出目录…';
        const auth=await YJ.call('beginExport',{batch:job.batch,ids:rows.map(r=>r.id)});
        if(auth.cancelled){pause=true;return;}
        if(halted())return;
        job.token=auth.token;
        await checkpoint();
        if(halted())return;
      }
      for(const [index,r] of rows.entries()){
        if(halted())break;
        if(r.done||(single!=null&&single!==index))continue;
        const q=byId(r.id);
        $('progressNote').textContent='完成 '+done()+' / '+rows.length+' · '+(q?.name||'缺失照片');
        if(!isExport)await new Promise(resolve=>setTimeout(resolve,45));
        if(halted())break;
        attempted.add(r);
        delete r.cancelled;
        try{
          if(!q||q.missing)throw Error('请重新定位原件');
          if(isExport){
            const req={token:job.token,batch:job.batch,index,item:r.item,format:job.format,...FMT.outputFields(job)};
            const issue=exportPhotoIssue(q,r.item.pro,job.format,job.icc);
            if(issue)throw Error(issue);
            const needsAck=FMT.needs8BitConfirmation(q.meta,job.format);
            if(needsAck&&!(confirmed8 instanceof Set&&confirmed8.has(r.id)))
              throw Error('请确认 8 位输出后重试导出');
            const field=iccField(job.format,job.icc,needsAck);
            if(field)req.icc=field;
            if(needsAck)req.confirm8bit=true;
            if(job.bg)req.bg=job.bg;
            if(job.requireBg||job.format==='jpeg')req.requireBg=true;
            if(watermarkMissing(job.watermark))throw Error('水印原件缺失，请在「工程」重新定位后重试。');
            const out=await YJ.call('exportOne',req);
            if(!out.files?.length){
              const msg=(out.errors||[]).map(x=>FMT.errorText(x)).filter(Boolean).join('、')||'导出失败';

              throw Error(msg);
            }
            r.file=out.files[0];r.fileName=baseName(r.file);
          }else{
            if(!same(st(q),r.before))throw Error('暂停后已有新调整，已保留手调，请另行同步');
            if(r.autoVersion)q.versions.unshift({name:'同步前自动备份',step:clone(st(q))});
            const nextPro=r.item.portraitPatch?applyPortraitPatch(st(q).pro,r.item.portraitPatch,r.item.targetFace||'01',r.item.targetBox):st(q).pro;
            const next={...st(q),v:r.item.v,pro:nextPro||{},layer:null};
            if(commit(q,'第 '+job.no+' 批 · '+batch.label,next,{quiet:true}))
              batch.entries.push({id:r.id,before:r.before,after:st(q)});
            if(r.review)q.review=true;
          }
          r.done=true;delete r.error;
        }catch(e){
          if(isExport&&/导出授权/.test(e.message||'')){delete job.token;}
          r.error=clean(e.message,300);
        }
        if(q)q.failed=D.jobs.some(j=>j.rows.some(x=>x.id===q.id&&x.error&&!x.done));
        bar.value=done();await checkpoint();
        if(isExport&&!job.token)break;
      }
      if(done()===rows.length)D.jobs=D.jobs.filter(x=>x!==job);
      try { await checkpoint(); }
      catch(e) {
        if(!D.jobs.includes(job))D.jobs.unshift(job);
        throw e;
      }
    }catch(e){
      if(!isExport||projectGen!==gen)throw e;
      box.close();S.busy=false;
      modal({title:'导出任务未能继续', body:html`<p>${clean(e.message,300)}</p>
        <p>${taskCounts(job)}。已写出的文件会保留。请检查后从「续做」查看任务。</p>`,ok:'关闭',cancel:null});
      return;
    }finally{
      box.close();S.busy=false;
      if(projectGen===gen){
        if(isExport&&halted()){
          for(const row of remaining)if(!attempted.has(row)&&!row.error)row.cancelled=true;
          try { await checkpoint(); }
          catch(e) { toast('取消状态暂未保存：'+clean(e.message,180)); }
        }
        refresh();
        if(isExport&&halted()&&done()!==rows.length&&!dlg.open)tasks();
      }
    }
    if(done()!==rows.length){
      tasks();return;
    }
    if(!isExport){
      toast('已同步 '+batch.entries.length+' 张（第 '+job.no+' 批）',{label:'撤销整批',act:()=>undoBatch(job.no)});
    }else{
      modal({title:'导出完成',body:html`<p>${taskCounts(job)}</p><p class="tiny">${exportLine(job.format,job.icc)}${exportPlanForIds(rows.map(r=>r.id),job.format,job.icc).needAck8?' · 已按确认输出为 8 位':''}</p><ul class="paths">${rows.map(r=>html`<li><b>${byId(r.id)?.name||'原件缺失'} · ${baseName(r.file||r.fileName||'')}</b><small>${dirName(r.file||'')}</small></li>`)}</ul>`,ok:'完成',cancel:null});
    }
  }
  function confirm8Export(plan,mixed=false){
    return new Promise(resolve=>{
      let answer=null;
      modal({title:'确认降为 8 位导出',
        body:html`<p>${plan.notes.find(note=>note.id==='down').text}</p><p>确认仅用于本次尝试，重试或恢复时请重新确认。工程不会保存这次确认。</p>${mixed?html`<button type="button" data-export-only8>仅导出无需降位项</button>`:''}`,
        ok:'确认并继续',cancel:'暂不导出',onOk:()=>{answer='yes';},onOpen:d=>{
          const skip=d.querySelector('[data-export-only8]');if(skip)skip.onclick=()=>{answer='skip';closeDlg();};
          return ()=>resolve(answer);
        }});
    });
  }
  function taskCounts(job){
    const c={done:0, failed:0, cancelled:0, pending:0};
    for(const row of job.rows){
      if(row.done)c.done++;
      else if(row.cancelled)c.cancelled++;
      else if(row.error)c.failed++;
      else c.pending++;
    }
    return `成功 ${c.done} · 失败 ${c.failed} · 已取消 ${c.cancelled} · 未开始 ${c.pending}`;
  }
  function tasks(){
    modal({title:'未完成任务',body:html`<p>续做使用任务创建时的参数，只处理未成功项。暂停和结束任务均保留已完成的照片。</p>
      ${D.jobs.map((j,i)=>html`<div class="job"><b>${j.kind==='export'?'导出':'同步'} · 已完成 ${j.rows.filter(r=>r.done).length} / ${j.rows.length}</b>
        ${j.kind==='export'?html`<p class="tiny">${taskCounts(j)}</p>`:''}
        ${j.rows.map((r,k)=>html`<div class="row"><span class="sp">${byId(r.id)?.name||'原件缺失'}
          <small>${r.done?'已导出 · '+(r.fileName||''):r.cancelled?'本轮已取消，可续做':r.error||'未开始'}</small></span>
          ${r.done?'':html`<button class="small" data-retry="${i}" data-r="${k}">重试此张</button>`}</div>`)}
        <div class="row deepRow"><button class="main" data-retry="${i}">续做剩余</button>${j.kind==='export'?html`<button data-rechoose="${i}">改选目录</button>`:''}<button data-end="${i}">结束任务</button></div></div>`)}`,
      cancel:null,ok:'关闭',onOpen:d=>{
        d.querySelectorAll('[data-retry]').forEach(b=>b.onclick=()=>{closeDlg();run(()=>processJob(D.jobs[+b.dataset.retry],b.dataset.r==null?null:+b.dataset.r));});
        d.querySelectorAll('[data-rechoose]').forEach(b=>b.onclick=()=>{
          const job=D.jobs[+b.dataset.rechoose];if(!job)return;
          delete job.token;closeDlg();run(()=>processJob(job));
        });
        d.querySelectorAll('[data-end]').forEach(b=>b.onclick=()=>{
          const job=D.jobs[+b.dataset.end];
          modal({title:'结束此任务？',body:'放弃剩余队列，保留成片和编辑记录。',ok:'结束任务',onOk:()=>()=>{
            D.jobs=D.jobs.filter(x=>x!==job);refresh();
          }});
        });
      }});
  }
  /* ---------- 素材入口与照片绑定 ---------- */
  async function materialLook(source,rename=true) {
    const result = await window.MaterialsUI.op('materialLook',source);
    const look = result.look;
    if (result.cancelled || !look) throw Error('素材已不可用，请重新选择。');
    return YJ.color.pack(rename ? {...look,name:source.kind === 'cube' ? '素材色表' : '素材配方'} : look);
  }
  async function applyMaterialBackground(target,source) {
    const {p,binding,step} = target;
    if (!colorBound(target) || precisionColor(p) || step.pro?.expand?.enabled) {
      throw Error('当前照片无法换底。请检查原片、位深与扩图状态。');
    }
    if (materialTxn) return false;
    materialTxn = true;
    let receipt, accepted = false;
    try {
      const response = await window.MaterialsUI.op('materialBackground',{...binding,...source});
      if (response.cancelled) return false;
      receipt = response.receipt;
      const {id,name,sha256,width,height,thumb} = response.asset || {};
      if (!receipt || typeof id !== 'string' || !/^bg-[0-9a-f-]{36}$/i.test(id) || name !== '素材背景.png' ||
          !/^[0-9a-f]{64}$/.test(sha256) || !Number.isInteger(width) || width <= 0 ||
          !Number.isInteger(height) || height <= 0 || !window.MaterialsUI.png(thumb)) {
        throw Error('背景登记未通过核对。');
      }
      const check = () => {
        if (!colorBound(target)) throw Error('正在编辑的照片已切换。');
      };
      check();
      const bgAsset = {id,name,sha256,width,height};
      const pro = {...step.pro,cutout:{...step.pro?.cutout,enabled:true,bgMode:'image',
        bgAsset,bgFit:step.pro?.cutout?.bgFit || 'cover'}};
      const next = {v:step.v,layer:step.layer,pro};
      const label = '素材中心换底';
      const preview = await requestPreview({id:p.id,v:step.v,pro,...(usePreviewOptions(pro) ? previewOptions() : {})},check);
      if (preview.bgMissing || !preview.src) throw Error('素材背景预览失败。');
      const image = new Image();image.src = preview.src;await image.decode();
      check();
      await colorOp('checkColorState',{state:snapshot({candidate:{p,next,label}})});
      check();
      await window.MaterialsUI.op('materialFinish',{...binding,receipt,accept:true});
      check();
      backgrounds.set(id,{...bgAsset,thumb});
      S.mode = 'layers';materialCutout = p;
      if (!commit(p,label,next)) throw Error('未能提交素材背景。');
      accepted = true;
      return true;
    } finally {
      if (receipt && !accepted) {
        try { await window.MaterialsUI.op('materialFinish',{...binding,receipt,accept:false}); } catch {}
      }
      materialTxn = false;
    }
  }
  let materialCutout = null, materialStickerSelection = null;
  const materialTarget = p => eligible(p) ? {p,step:st(p),log:p.log,binding:bindingFor(p)} : null;
  function stickerBlock(p,adding,replacement=false,checkBusy=true) {
    if (D.broken) return '当前工程无法编辑。请修复或打开其他工程。';
    if (!D.ready||D.legacy) return '请先在「工程」中打开或新建工程。';
    if (!eligible(p)) return '请先打开一张可编辑的照片。';
    if (st(p).pro?.localResult?.lockAsset) return '这一步含持久保护区。请撤销到前一步再编辑贴纸。';
    if (p.localDamage?.has(st(p))) return '本地处理结果不可用。请撤销到可用步骤。';
    if (checkBusy&&(S.busy||activeWork||materialTxn)) return '请先完成或取消当前操作。';
    if (S.live||colorTrial||styleTrial||window.LocalTools?.hasTicket()||
        document.querySelector('[data-f="ai-apply"],.ai-gen-preview')) return '请先应用或取消当前预览，再编辑贴纸。';
    if (adding&&!replacement&&window.StickersUI.list(st(p).pro).length>=window.StickersUI.MAX)
      return '每张照片最多 32 张贴纸。删除不需要的贴纸后可继续添加。';
    return '';
  }
  const stickerFocus = key => (key==='sticker-canvas'?$('photo'):$('panel'))
    .querySelector(`[data-f="${CSS.escape(key)}"]:not([disabled])`)?.focus({preventScroll:true});
  function stickerContext(p) {
    const target=materialTarget(p);
    const step=st(p),pro=step.pro||{};
    return {
      assets:stickerAssets,after:$('after'),
      precision:hpOn(p)?`${p.meta.bitDepth===16?'16 位、':''}${p.meta.space.label||'原片色彩空间'}`:'',
      canShow:()=>photo()===p&&S.mode==='layers'&&S.view==='after'&&!S.hold,
      frameReady:()=>$('after').dataset.id===p.id&&!$('effect').classList.contains('stale'),
      block:(adding,checkBusy)=>stickerBlock(p,adding,false,checkBusy),
      open:replace=>openMaterials('sticker',false,replace),
      commit(label,next,key) {
        if (!colorBound(target)||stickerBlock(p,false)||sameValue(pro,next)) return false;
        $('after').dataset.id='';
        const changed=commit(p,label,{...step,pro:next});
        if (changed&&key) stickerFocus(key);
        if (changed) toast(label+'。按 ⌘Z 可撤销。');
        return changed;
      },
      repeatKey(init) {
        $('photo').querySelector('[data-f="sticker-canvas"]')?.dispatchEvent(new KeyboardEvent('keydown',{...init,bubbles:true}));
      },
      async previewWithout(id,active) {
        const next=window.StickersUI.withList(pro,window.StickersUI.list(pro).filter(item=>item.id!==id));
        const check=()=>{if (!active()||!colorBound(target)) throw Error('贴纸预览已更新。');};
        const res=await requestPreview({id:p.id,v:step.v,pro:next,...(usePreviewOptions(next)?previewOptions():{})},check);
        check();
        if (res?.ok===false||res?.bgMissing||!previewImageSource(res?.src)) throw Error('贴纸预览失败。');
        return res.src;
      },
    };
  }
  const previewImageSource = src => typeof src==='string'&&/^data:image\/(?:png|jpeg|webp);base64,[A-Za-z0-9+/=]+$/.test(src);
  async function applyMaterialSticker(target,source,replacement) {
    const {p,binding,step}=target;
    const tools=window.StickersUI;
    const reason=stickerBlock(p,true,replacement);
    if (reason) throw Error(reason);
    const items=tools.list(step.pro);
    const old=replacement&&items.find(item=>item.id===replacement);
    if (replacement&&!old) throw Error('当前贴纸已改变，请重新选择。');
    const check=()=>{
      if (!colorBound(target)) throw Error('当前照片已切换，未添加贴纸。');
    };
    check();
    materialTxn=true;
    clearTimeout(saveTimer);
    let receipt,accepted=false;
    try {
      // A staged native receipt excludes autosave. Finish any in-flight save first.
      if (saving) await saving;
      check();
      const result=await YJ.call('materialSticker',{...binding,...source});
      receipt=result?.receipt;
      check();
      if (result?.cancelled) return false;
      if (result?.code==='COPY_REQUIRED') return ()=>offerStickerCopy(target,source,replacement);
      if (result?.ok!==true) {
        if (result?.code==='CHANGED') throw Error('贴纸文件已变更，请刷新目录后再试。');
        throw Error(result?.message||'无法读取这张贴纸，请重新选择。');
      }
      const a=tools.asset(result.asset);
      if (!a||!tools.receiptID.test(receipt)) throw Error('贴纸登记未通过核对。');
      const item=old?{...old,assetId:a.id,sha256:a.sha256,width:a.width,height:a.height}:tools.newItem(a,items);
      const pro=tools.withList(step.pro,old?items.map(row=>row===old?item:row):[...items,item]);
      const next={v:step.v,layer:step.layer,pro};
      const label=old?'替换贴纸图片':'添加贴纸 · '+item.name;
      const preview=await requestPreview({id:p.id,v:step.v,pro,...(usePreviewOptions(pro)?previewOptions():{})},check);
      if (preview?.ok===false||preview?.bgMissing||!previewImageSource(preview?.src)) throw Error('贴纸预览失败。');
      const image=new Image();image.src=preview.src;await image.decode();
      check();
      await colorOp('checkColorState',{state:snapshot({candidate:{p,next,label}})});
      check();
      await colorOp('materialFinish',{...binding,receipt,accept:true});
      check();
      stickerAssets.set(a.id,a);
      $('after').dataset.id='';
      S.mode='layers';S.view='after';S.hold=false;materialStickerSelection=item.id;
      if (!commit(p,label,next)) throw Error('未能提交贴纸。');
      accepted=true;
      toast(old?'已替换贴纸。':`已添加「${item.name}」。可在画面上拖动、缩放和旋转。`);
      return true;
    } finally {
      if (typeof receipt==='string'&&!accepted) {
        try { await window.MaterialsUI.op('materialFinish',{...binding,receipt,accept:false}); } catch {}
      }
      materialTxn=false;
      if (written<revision) {
        clearTimeout(saveTimer);saveTimer=setTimeout(()=>flush().catch(()=>{}),240);
      }
    }
  }
  function offerStickerCopy(target,source,replacement) {
    if (!colorBound(target)||stickerBlock(target.p,true,replacement)) return;
    offerCopyDialog('先另存副本再添加贴纸',
      '旧版影简（0.3.0–0.8.4）无法打开含贴纸的工程。请先另存工程副本，贴纸只会写入副本。',
      '另存副本并添加…',async()=>{
        if (!colorBound(target)||stickerBlock(target.p,true,replacement)) return;
        clearTimeout(saveTimer);
        const copied=await busy('正在另存副本…',async()=>{
          if (saving) await saving;
          if (!colorBound(target)) return false;
          const state=snapshot(),res=await YJ.call('saveProjectAs',{state});
          if (res?.cancelled) return false;
          if (!res?.key||res.key===D.key) throw Error('未能创建不同位置的工程副本。');
          projectGen++;
          D.key=res.key;D.name=res.name;written=revision;savedState=state;
          printUI.update();status('已另存工程');
          return true;
        });
        if (!copied) {toast('未添加贴纸，原工程未改动。');return;}
        try {
          const applied=await applyMaterialSticker(materialTarget(target.p),source,replacement);
          if (applied!==true) throw Error('请在副本中重新选择贴纸。');
          stickerFocus('sticker-name-'+(replacement||window.StickersUI.list(st(target.p).pro).at(-1).id));
          toast('已另存副本并添加贴纸。');
        } catch (e) {toast('工程副本已创建，但贴纸未能添加：'+e.message);}
      });
  }
  function openMaterials(kind='all',referenceMount,replacement) {
    const p = photo(),target=materialTarget(p);
    window.MaterialsUI.open({kind,applyReady:!!target,replaceSticker:!!replacement,
      blockReason:kind => {
        if (kind==='sticker') return stickerBlock(p,true,replacement);
        if (replacement) return '请选择透明 PNG 贴纸。';
        if (D.broken) return '当前工程无法编辑。请修复或打开其他工程。';
        if (!target) return '请先打开一张可编辑的照片。';
        if (precisionColor(p) && kind === 'cube') return '高精度照片不能套用 3D LUT。';
        if (precisionColor(p) && kind === 'background') return '高精度照片不能使用素材换底。';
        if (kind === 'background' && target.step.pro?.expand?.enabled) return '请先关闭扩图后再换底。';
        return '';
      },
      onClose:used => {
        if (!used && referenceMount) window.AIGenUI?.discardMaterialReference();
        if (used&&target&&photo()===p&&st(p)!==target.step&&S.mode==='layers') {
          const id=replacement||window.StickersUI.list(st(p).pro).at(-1)?.id;
          if (id) stickerFocus('sticker-name-'+id);
        }
      },
      consume:async (source,intent) => {
        if (intent === 'import') {
          const look = await materialLook(source,false);
          S.lib = await YJ.color.saveRecord(look);
          S.libNew = new Set([S.lib[0].name]);
          renderPanel();
          toast('已导入配方「'+S.lib[0].name+'」');
          return true;
        }
        if (!target || !colorBound(target)) throw Error('当前照片不可编辑，请重新选择。');
        if (source.kind==='sticker') return applyMaterialSticker(target,source,replacement);
        if (source.kind === 'background') {
          discardColor();
          return applyMaterialBackground(target,source);
        }
        if (source.kind === 'reference') {
          discardColor(false);
          if (S.mode !== 'ai-gen') {
            S.mode = 'ai-gen';renderNav();renderPanel(true);
          }
          const use = window.AIGenUI?.useMaterialReference;
          if (!use) throw Error('换装参考槽不可用。');
          return use(source);
        }
        const look = await materialLook(source);
        if (!colorBound(target)) throw Error('当前照片已切换。');
        if (!beginColor(look,{source})) return false;
        return true;
      },
    });
  }

  const extraActions={
    projects:()=>run(projects),tasks,flag:()=>{photo().flag=!photo().flag;syncStrip();},
    review:()=>{photo().review=!photo().review;syncStrip();},snapshot:saveVersion,
    restore:b=>{const v=photo().versions[+b.dataset.n];commit(photo(),'恢复 · '+v.name,{...clone(v.step),pro:clone(v.step?.pro??{})});},
    relink:()=>run(relink),pair:()=>run(pair),adapt:()=>run(adapt),
    library:()=>run(async () => {
      S.lib = await busy('正在读取配方库…',YJ.load);
      window.Library.open({lib:S.lib,meta:D.meta,state:eligible(photo())?st(photo()):null,
        apply:applyLook,dirty:metaDirty,toast,setLib:lib=>{S.lib=normLib(lib);renderPanel();},
        openAssets:()=>openMaterials('recipe'),importLook:()=>run(importLook),saveLook,exportLook:j=>run(()=>exportLook(j)),
        applyLUT:()=>edit('移除 3D LUT',n=>{ if (n.pro) delete n.pro.lut; })
      });
    }),
  };
  $('stars').onchange=e=>{if(photo()){photo().stars=+e.target.value;syncStrip();}};
  $('scope').onchange=e=>{D.scope=e.target.value;S.photos.forEach(p=>{if(!visible(p))p.checked=false;});syncStrip();};
  /* ---------- 事件 ---------- */

  function openAICenter() {
    window.AIUI?.invalidate();
    clearInstructionLocal();
    window.AIGenUI?.invalidate();
    if (S.mode==='ai') renderPanel();
    modal({title:'AI 接入中心',body:html`<div id="aiCenterContent"></div>`,cancel:'关闭',wide:true,
      onOpen:d => window.AICenter.mount(d.querySelector('#aiCenterContent'))});
  }

  const ACTS = {
    'ai-center': openAICenter,
    materials:b=>openMaterials(b.dataset.kind),
    'preset-category':b=>{presetCategory=b.dataset.category;renderPanel();$('panel').querySelector('[data-category="'+CSS.escape(presetCategory)+'"]')?.focus();},
    'preset-star':b=>{
      const {look} = window.YJPresets.find(x=>x.id===b.dataset.id);
      D.meta.favorites = D.meta.favorites.includes(look.name) ? D.meta.favorites.filter(x=>x!==look.name) :
        [look.name,...D.meta.favorites].slice(0,100);
      if (!D.legacy) metaDirty();
      renderPanel();
      if (!document.activeElement?.closest('.pro-preset-card')) $('panel').querySelector('[data-category="收藏"]')?.focus();
    },
    'more-presets':()=>{
      discardColor(false);S.mode='filter';renderHeader();renderNav();renderPanel(true);paint();
      $('presetSearch')?.focus();
    },
    'retry-color':()=>{
      if (!retryColor || !colorBound(retryColor) || !colorModes.includes(S.mode)) return;
      const {look,source,mix} = retryColor;
      beginColor(look,{source,mix});
    },
    'professional-preset':b=>{const item=window.YJPresets.find(x=>x.id===b.dataset.id);if(item)beginColor(item.look);},
    ...extraActions,
    open: () => run(openPhotos, '照片未能导入'),
    'src-info': srcInfo,
    undo, redo,
    view: b => { S.view = b.dataset.v; S.hold = false; renderHeader(); paint(); },
     mode: b => { if (b.dataset.m !== S.mode) discardColor(false); if (S.mode === 'ai' && b.dataset.m !== 'ai') window.AIUI?.leave(); if (S.mode === 'ai-gen' && b.dataset.m !== 'ai-gen') window.AIGenUI?.leave?.(); S.mode = b.dataset.m; renderHeader(); renderNav(); if(S.mode==='local')b.scrollIntoView({block:'nearest'}); renderPanel(true); paint(); },
    preset: b => applyLook(LOOKS[Number(b.dataset.n)]),
    'lib-apply': b => applyLook(S.lib[Number(b.dataset.n)]),
    'lib-export': b => run(() => exportLook(Number(b.dataset.n)), '配方未导出'),
    'lib-import': () => run(importLook, '配方未导入'),
    'lib-save': saveLook,
    'color-apply': () => run(() => applyColor()),
    'color-cancel': () => discardColor(),
    reference: () => run(pickReference, '参考图未能使用'),
    'remove-layer': () => {
      const p = photo();
      if (p && st(p).layer?.groups) { beginStrength(p,0,true);return; }
      edit('移除滤镜', n => { if (n.layer) { n.v = n.layer.base.slice(); n.layer = null; } });
    },
    reset: b => setVal(Number(b.dataset.i), 0),
    'reset-all': () => edit('调色全部归零', n => { n.layer = null; IDS.forEach(i => { n.v[i] = 0; }); }),
    jump: b => jump(Number(b.dataset.n)),
    'batch-undo': b => undoBatch(Number(b.dataset.n)),
    export: openExport,
    sync: openSync,
    'select-all': () => { S.photos.filter(visible).forEach(p => { p.checked = true; }); syncStrip(); },
    'select-none': () => { S.photos.forEach(p => { p.checked = false; }); syncStrip(); },
    'retry-native': () => { frameKey='';paint(); },
    'retry-px': () => { const p = photo(); if (p) { $('hint').dataset.err = ''; loadPx(p); } },
    pick: (b, e) => {
      const p = byId(b.dataset.id); if (!p) return;
      if (e.shiftKey) rangeCheck(p, true);
      else if (e.metaKey || e.ctrlKey) { p.checked = !p.checked; S.anchor = p.id; syncStrip(); }
      else { S.anchor = p.id; select(p); }
    },
  };
  document.addEventListener('click', e => {
    const cb = e.target.closest && e.target.closest('[data-check]');
    if (cb) {
      if (S.busy) { e.preventDefault(); return; }
      const p = byId(cb.dataset.check); if (!p) return;
      if (e.shiftKey && S.anchor != null) rangeCheck(p, cb.checked);
      else { p.checked = cb.checked; S.anchor = p.id; syncStrip(); }
      return;
    }
    const b = e.target.closest && e.target.closest('[data-act]');
    if (!b || b.disabled || (dlg.open && !dlg.contains(b))) return;
    if (S.busy || materialTxn || colorTrial?.applying) { e.preventDefault(); return; }
    const fn = ACTS[b.dataset.act];
    if (fn) {
      if (!['view','mode','pick','jump','undo','redo'].includes(b.dataset.act)) window.LocalTools?.cancel();
      fn(b,e);
    }
  });

  function setVal(i, x) {
    if (!has(i)) return;
    x = Math.max(-100, Math.min(100, Math.round(x)));
    edit(`${NAMES[i]} ${signed(i, x)}`, n => { n.v[i] = x; });
  }
  const panel = $('panel');
  panel.addEventListener('input', e => {
    const t = e.target, p = photo();
    if (t.id === 'presetSearch') { presetQuery=t.value;const end=t.selectionEnd;renderPanel();$('presetSearch')?.setSelectionRange(end,end);return; }
    if (!p || S.busy || materialTxn || colorTrial?.applying) return;
    if (t.dataset.s != null) {
      const i = Number(t.dataset.s), x = Number(t.value);
      const v = (S.live || st(p).v).slice(); v[i] = x; S.live = v;
      const num = $('n' + i); if (num) num.value = disp(i, x);
      const pos = (x + 100) / 2;
      t.style.setProperty('--lo', Math.min(50, pos) + '%'); t.style.setProperty('--hi', Math.max(50, pos) + '%');
      t.setAttribute('aria-valuetext', signed(i, x));
      if (S.view === 'orig') { S.view = 'after'; renderHeader(); }
      paint();
    } else if (t.id === 'mix') {
      const L = st(p).layer; if (!L) return;
      const m = Number(t.value);
      if (L.groups) {
        $('mixOut').textContent = m + '%';
        t.style.setProperty('--hi',m + '%');
        beginStrength(p,m,false);
        return;
      }
      S.live = clampV(YJ.blend({ ...L, mix: m }));
      $('mixOut').textContent = m + '%';
      t.style.setProperty('--hi', m + '%');
      if (S.view === 'orig') { S.view = 'after'; renderHeader(); }
      paint();
    }
  });
  panel.addEventListener('change', e => {
    const t = e.target;
    if (S.busy || materialTxn || colorTrial?.applying || !photo()) return;
    if (t.dataset.s != null) setVal(Number(t.dataset.s), Number(t.value));
    else if (t.dataset.num != null) {
      const i = Number(t.dataset.num), x = Math.round(parseFloat(t.value) / UNIT[i].f);
      if (!Number.isFinite(x)) { renderPanel(); return; }
      setVal(i, x);
    } else if (t.id === 'mix') {
      const m = Number(t.value);
      if (st(photo()).layer?.groups) { beginStrength(photo(),m,true);return; }
      edit(`滤镜强度 ${m}%`, n => { if (n.layer) { n.layer.mix = m; n.v = YJ.blend(n.layer); } });
    }
  });
  panel.addEventListener('dblclick', e => {
    const t = e.target;
    if (S.busy) return;
    if (t.dataset && t.dataset.s != null) setVal(Number(t.dataset.s), 0);
  });
  panel.addEventListener('keydown', e => {
    const t = e.target;
    if (e.isComposing) { e.stopPropagation();return; }
    if (t.matches('.pro-preset-card button') && /^Arrow/.test(e.key)) {
      const cards = [...panel.querySelectorAll('.pro-preset-card')];
      const offset = {ArrowLeft:-1,ArrowRight:1,ArrowUp:-3,ArrowDown:3}[e.key];
      const next = cards[Math.max(0,Math.min(cards.length-1,cards.indexOf(t.closest('.pro-preset-card'))+offset))];
      if (next) {
        e.preventDefault();e.stopPropagation();
        next.querySelector(t.matches('.pro-preset-star') ? '.pro-preset-star' :
          '[data-act="professional-preset"]:not(:disabled),.pro-preset-star')?.focus();
        return;
      }
    }
    if (e.key === 'Enter' && t.dataset && t.dataset.num != null) { e.preventDefault(); t.dispatchEvent(new Event('change', { bubbles: true })); }
    if (e.key === 'Escape' && t.dataset && t.dataset.num != null) { e.preventDefault(); renderPanel(); }
  });

  // 对比分界线与按住看原图
  $('split').addEventListener('input', e => { S.split = Number(e.target.value); paint(); });
  const holdOn = () => { if (S.mode !== 'print' && photo() && !S.hold) { S.hold = true; paint(); } };
  const holdOff = () => { if (S.hold) { S.hold = false; paint(); } };
  const hold = $('hold');
  hold.addEventListener('pointerdown', e => { e.preventDefault(); hold.setPointerCapture && hold.setPointerCapture(e.pointerId); holdOn(); });
  ['pointerup', 'pointercancel', 'lostpointercapture'].forEach(t => hold.addEventListener(t, holdOff));
  hold.addEventListener('keydown', e => { if ((e.key === ' ' || e.key === 'Enter') && !e.repeat) { e.preventDefault(); holdOn(); } });
  hold.addEventListener('keyup', e => { if (e.key === ' ' || e.key === 'Enter') holdOff(); });
  let pressT = 0;
  $('photo').addEventListener('pointerdown', e => {
    if (S.mode==='pro' || S.mode==='portrait' || S.mode==='layers' || S.view === 'dual' || e.button !== 0) return;
    clearTimeout(pressT); pressT = setTimeout(holdOn, 280);
  });
  ['pointerup', 'pointerleave', 'pointercancel'].forEach(t => $('photo').addEventListener(t, () => { clearTimeout(pressT); holdOff(); }));
  window.addEventListener('blur', holdOff);

  $('base').addEventListener('load', () => {
    const p = photo(), img = $('base');
    if (!p || img.dataset.id !== String(p.id) || !img.naturalWidth) return;
    const r = img.naturalWidth / img.naturalHeight, r0 = p.width && p.height ? p.width / p.height : 0;
    if (!r0 || Math.abs(r - r0) / r > 0.02) p.ratio = r;
    fit();
  });
  $('base').addEventListener('error', () => { if (photo()) setHint('这张照片的预览无法显示，可以重新导入。'); });
  new ResizeObserver(() => fit()).observe($('stage'));

  // 快捷键：输入框聚焦时停用画布快捷键
  document.addEventListener('keydown', e => {
    if (S.busy || materialTxn || colorTrial?.applying) { if (e.key === 'Escape') e.preventDefault(); return; }
    if (document.querySelector('dialog[open]')) return;
    const t = e.target;
    const typing = !!(t && t.matches && t.matches('input[type=text],input[type=search],input[type=number],textarea,select,[contenteditable="true"]'));
    const ranged = !!(t && t.matches && t.matches('input[type=range]'));
    const mod = e.metaKey || e.ctrlKey, k = (e.key || '').toLowerCase();
    if (colorTrial && mod && e.key === 'Enter') { e.preventDefault();void applyColor();return; }
    if (colorTrial && t?.id === 'colorTrialMix' && e.shiftKey && ['ArrowLeft','ArrowRight'].includes(e.key)) {
      e.preventDefault();changeColorMix(Math.max(0,Math.min(100,colorTrial.mix + (e.key === 'ArrowRight' ? 10 : -10))));return;
    }
    if (colorTrial && e.key === 'Escape') { e.preventDefault();discardColor();return; }
    if (mod && k === 'z' && !typing) { e.preventDefault(); if (e.shiftKey) redo(); else undo(); return; }
    if (mod && k === 'y' && !typing) { e.preventDefault(); redo(); return; }
    if (mod && k === 'o') { e.preventDefault(); ACTS.open(); return; }
    if (mod && k === 'e') { e.preventDefault(); openExport(); return; }
    if (typing || ranged) return;
    if (mod && k === 'a') { e.preventDefault(); ACTS['select-all'](); return; }
    if (!mod && (e.key === 'ArrowLeft' || e.key === 'ArrowRight') && S.photos.length) {
      e.preventDefault();
      const k0 = S.photos.indexOf(photo());
      const k1 = Math.max(0, Math.min(S.photos.length - 1, (k0 < 0 ? 0 : k0) + (e.key === 'ArrowLeft' ? -1 : 1)));
      if (k1 !== k0) select(S.photos[k1]);
      return;
    }
    if (e.key === '\\' && !e.repeat) { holdOn(); return; }
    if (e.key === 'Escape' && S.live) { S.live = null; renderPanel(); paint(); }
  });
  document.addEventListener('keyup', e => { if (e.key === '\\') holdOff(); });

  // 阻止把文件拖进窗口时页面被替换
  ['dragover', 'drop'].forEach(type => window.addEventListener(type, e => {
    e.preventDefault();
    if (type === 'drop' && e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length) toast('暂不支持拖入文件，请点「打开照片」选择。');
  }));

  const tetherUI = window.TetherUI({call:YJ.call,html,setHTML,clean,available:()=>D.ready&&!D.broken&&!D.legacy,
    async prepareConnect() {
      if (D.key) return;
      // Register the empty project before the camera can write a recoverable receipt.
      revision++;
      await flush();
      if (!D.key) throw Error('工程尚未保存，无法建立可恢复的相机会话。');
    },
    merge(res) {
      const r=mergePhotos(res,true);
      const recoveredIds=[];
      for (const duplicate of Array.isArray(res.duplicates) ? res.duplicates : []) {
        const p=byId(duplicate?.id);
        if (p?.missing !== true) continue;
        p.pending=true;
        p.missing=false;
        recoveredIds.push(p.id);
      }
      if (recoveredIds.length) loadPending(recoveredIds);
      if (r.added.length || recoveredIds.length) {
        if (!photo()) select(r.added[0]);
        else if (recoveredIds.includes(S.curId)) refresh();
        else { renderHeader();syncStrip(); }
      }
      return r;
    },
  });
  const printUI = window.PrintUI({call:YJ.call,html,setHTML,clone,clean,listErrors,modal,busy,
    stage:$('printStage'),image:$('printImage'),hint:$('printHint'),
    save(settings) { if (!D.broken) { S.printSettings=settings;dirty(); } },
    get() {
      const p=photo();
      const selected=printOrder.map(byId).filter(q=>q?.checked);
      const rows=(selected.length?selected:p?[p]:[]).map(q=>({photo:q,issue:q.missing?`「${q.name}」原件缺失，请先重新定位。`
        :q.pending?`「${q.name}」原件正在载入。`:st(q).pro?.localResult?'含本地处理结果的照片暂不支持印刷预览，请先导出。':FMT.isRawPreview(q.meta)?`「${q.name}」RAW 尚未解码。`:''}));
      return {photo:p,rows,watermark:S.watermark,gen:projectGen,
        blocked:D.broken?'工程恢复失败，请重新打开工程。':p && st(p).pro?.localResult?'含本地处理结果的照片暂不支持印刷预览，请先导出。':watermarkMissing(S.watermark)?'水印原件缺失，请在「水印」中重新定位。':'',
        item:q=>({id:q.id,v:st(q).v,pro:st(q).pro||{}})};
    },
  });

  /* ---------- 启动 ---------- */
  refresh();
  bootProject();
  Promise.resolve().then(() => YJ.load()).then(lib => {
    S.lib = normLib(lib);
    renderPanel();
  }).catch(e => {
    console.error(e);
    toast(`配方库读取失败：${clean(e && e.message, 120) || '未知错误'}。可以继续修图，保存配方前请重试。`);
  });
})();
