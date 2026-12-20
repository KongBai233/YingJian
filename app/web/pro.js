/* Professional controls. The host owns edits, rendering, history and persistence. */
(() => {
  'use strict';
  const NEUTRAL = [0, 64, 128, 192, 255];
  const FULL = [0, 0, 1, 1];
  const MIN_CROP = .02;
  const CROP_PRECISION = 100000000;
  const MAX_POINTS = 64;
  const RATIOS = [['free', '自由'], ['original', '原比例'], ['1:1', '1:1'], ['4:5', '4:5'],
    ['3:4', '3:4'], ['9:16', '9:16'], ['16:9', '16:9']];
  const CHANNELS = ['总曲线', '红', '绿', '蓝'];
  const CHANNEL_COLORS = ['#dfddf1', '#ff808b', '#88e39c', '#8ab7ff'];
  const HUES = [['红', '#ef686a'], ['橙', '#f1a15f'], ['黄', '#e6d065'], ['绿', '#83cc83'],
    ['青', '#69cec8'], ['蓝', '#769bef'], ['紫', '#aa87e7'], ['洋红', '#e482bb']];
  const CLIP_HIGH = 250, CLIP_LOW = 5;
  const SETTINGS = [
    ['明暗与颜色', [['whites', '白场'], ['blacks', '黑场'], ['vibrance', '自然饱和度']]],
    ['质感与细节', [['texture', '纹理'], ['clarity', '清晰度'], ['dehaze', '去雾'],
      ['sharpen', '锐化', 0], ['lumaNoise', '明度降噪', 0], ['chromaNoise', '颜色降噪', 0]]],
    ['颗粒与暗角', [['grain', '颗粒', 0], ['vignette', '暗角']]],
  ];

  let active = null;
  let rememberedPhoto = null;
  let currentTool = '';
  let warning = false;
  let ratioChoice = 'free';
  let curveChannel = 0, hueBand = 0;
  const expanded = new Set(['构图']);
  const clip = (n, min, max) => Math.max(min, Math.min(max, n));
  const number = (n, min, max, fallback = 0) => Number.isFinite(n) ? clip(n, min, max) : fallback;
  const inside = (x, y) => Number.isFinite(x) && Number.isFinite(y) && Math.min(x,y) >= -1e-7 && Math.max(x,y) <= 1 + 1e-7;
  const identity = a => a.every((x, i) => Math.abs(x - FULL[i]) < 1e-6);

  function node(tag, cls, text) {
    const el = document.createElement(tag);
    if (cls) el.className = cls;
    if (text !== undefined) el.textContent = text;
    return el;
  }
  function button(text, key, action, title) {
    const el = node('button', 'small', text);
    el.type = 'button';
    el.dataset.f = 'pro-' + key;
    el.addEventListener('click', action);
    if (title) el.title = title;
    return el;
  }
  function detail(at, title) {
    const el = node('details', 'pro-section');
    el.open = expanded.has(title);
    el.append(node('summary', '', title));
    el.addEventListener('toggle', () => { if (el.open) expanded.add(title); else expanded.delete(title); });
    at.append(el);
    return el;
  }
  function field(labelText, input) {
    const label = node('label', 'pro-field');
    label.append(node('span', '', labelText), input);
    return label;
  }
  function format(x, precision = 0) { return Number(x.toFixed(precision)).toString(); }
  function dataKey(el, key) { el.dataset.f = 'pro-' + key; return el; }

  function cropOf(pro) {
    const value = pro.crop;
    if (!Array.isArray(value) || value.length !== 4) return FULL.slice();
    const epsilon = 1 / CROP_PRECISION;
    const x = number(value[0], 0, 1 - epsilon);
    const y = number(value[1], 0, 1 - epsilon);
    return [x, y, number(value[2], epsilon, 1 - x, 1 - x), number(value[3], epsilon, 1 - y, 1 - y)];
  }
  function turnOf(pro) { return (Math.round(number(pro.turn, 0, 3)) + 4) % 4; }
  function dimensions(p, pro) {
    const w = p.px?.width || p.width || 1;
    const h = p.px?.height || p.height || 1;
    return turnOf(pro) % 2 ? [h,w] : [w,h];
  }
  function geometry(p, pro) {
    const [w,h] = dimensions(p, pro);
    const a = number(pro.angle, -15, 15) * Math.PI / 180;
    return { w, h, c: Math.cos(a), s: Math.sin(a), k: number(pro.tiltX, -100, 100) * .0035,
      l: number(pro.tiltY, -100, 100) * .0035, turn: turnOf(pro), flipX: !!pro.flipX, flipY: !!pro.flipY };
  }
  function forward([u,v], g) {
    for (let i = 0; i < g.turn; i++) [u,v] = [1-v,u];
    if (g.flipX) u = 1-u;
    if (g.flipY) v = 1-v;
    const x = (u-.5)*g.w, y = (v-.5)*g.h;
    const p = (g.c*x-g.s*y)/g.w, q = (g.s*x+g.c*y)/g.h;
    const d = 1+g.k*p+g.l*q;
    return d > 0 ? [.5+p/d,.5+q/d] : null;
  }
  function inverse(u, v, g) {
    const p = u-.5, q = v-.5, t = 1-g.k*p-g.l*q;
    if (t <= 0) return null;
    const x = p*g.w/t, y = q*g.h/t;
    u = .5+(g.c*x+g.s*y)/g.w;
    v = .5+(-g.s*x+g.c*y)/g.h;
    if (g.flipX) u = 1-u;
    if (g.flipY) v = 1-v;
    for (let i = 0; i < g.turn; i++) [u,v] = [v,1-u];
    return [u,v];
  }
  function recrop(pro, next, p) {
    if (!pro.crop || identity(cropOf(pro))) return;
    const before = geometry(p,pro), after = geometry(p,next);
    const [x,y,w,h] = cropOf(pro);
    const points = [[x,y],[x+w,y],[x,y+h],[x+w,y+h]]
      .map(([u,v]) => inverse(u,v,before)).filter(Boolean).map(pt => forward(pt,after)).filter(Boolean);
    if (!points.length) return;
    const xx = points.map(pt => pt[0]), yy = points.map(pt => pt[1]);
    const x0 = clip(Math.min(...xx), 0, 1-MIN_CROP), y0 = clip(Math.min(...yy), 0, 1-MIN_CROP);
    next.crop = [x0, y0, clip(Math.max(...xx)-x0, MIN_CROP, 1-x0), clip(Math.max(...yy)-y0, MIN_CROP, 1-y0)];
  }

  function equal(a,b) { return JSON.stringify(a) === JSON.stringify(b); }
  function startDraft(s, next) {
    s.pro = next;
    s.ctx.live(next);
    syncGeometry(s);
  }
  function commit(s, title, next, v) {
    const el = document.activeElement;
    const key = el && s.ctx.panel.contains(el) ? el.dataset.f : null;
    s.pro = next;
    s.ctx.commit(title, next, v);
    if (active === s) syncGeometry(s);
    else if (key && active?.ctx.p === s.ctx.p) {
      active.ctx.panel.querySelector('[data-f="' + CSS.escape(key) + '"]')?.focus({preventScroll:true});
    }
  }
  function cancelDraft(s, initial) {
    s.pro = initial;
    s.ctx.live(initial);
    if (active === s) { s.syncers.forEach(fn => fn()); syncGeometry(s); }
  }
  function attachRange(at, s, { label, key, min, max, step = 1, unit = '', get, set, neutral = 0 }) {
    const wrap = node('div', 'pro-slider');
    const header = node('div', 'pro-slider-head');
    const range = dataKey(node('input'), key);
    const value = dataKey(node('input', 'num'), key + '-value');
    const lab = node('label', '', label);
    lab.htmlFor = range.id = 'pro-' + key;
    const reset = button('↺', key + '-reset', () => adjust(neutral, true), label + '复位');
    reset.setAttribute('aria-label', label + '复位');
    value.setAttribute('aria-label', label + '数值');
    value.inputMode = step === 1 ? 'numeric' : 'decimal';
    for (const [input, type] of [[range,'range'],[value,'number']]) {
      input.type = type;
      input.min = min;
      input.max = max;
      input.step = step;
    }
    const clean = x => number(Math.round(x / step) * step, min, max, get(s.pro));
    const render = n => {
      const val = format(n, 2);
      range.value = value.value = val;
      range.setAttribute('aria-valuetext', val + unit);
      const zero = (neutral-min)*100/(max-min), pos = (n-min)*100/(max-min);
      range.style.setProperty('--lo', Math.min(zero,pos) + '%');
      range.style.setProperty('--hi', Math.max(zero,pos) + '%');
      reset.disabled = Math.abs(n-neutral) < 1e-6;
    };
    render(get(s.pro));
    s.syncers.push(() => render(get(s.pro)));
    let initial = null;
    const adjust = (n, finish) => {
      n = clean(n);
      if (!initial) initial = s.pro;
      const base = initial;
      const next = set(base, n);
      render(n);
      if (!finish) {
        startDraft(s, next);
        return;
      }
      const changed = !equal(base,next);
      initial = null;
      s.escape = null;
      if (changed) commit(s, label + ' ' + format(n,2) + unit, next);
      else if (!equal(s.pro, base)) cancelDraft(s, base);
    };
    range.addEventListener('input', () => {
      adjust(range.valueAsNumber, false);
      s.escape = () => { const before = initial; initial = null; cancelDraft(s, before); };
    });
    range.addEventListener('change', () => adjust(range.valueAsNumber, true));
    range.addEventListener('pointercancel', () => {
      if (!initial) return;
      s.escape = null;
      const before = initial;
      initial = null;
      cancelDraft(s,before);
    });
    range.addEventListener('dblclick', () => adjust(neutral, true));
    value.addEventListener('change', () => adjust(value.valueAsNumber, true));
    value.addEventListener('keydown', e => { if (e.key === 'Enter') value.blur(); });
    header.append(lab,value);
    if (unit) header.append(node('span', 'pro-unit', unit));
    header.append(reset);
    wrap.append(header,range);
    at.append(wrap);
  }

  function setting(at,s,key,label,min=-100,max=100,step=1,unit='') {
    attachRange(at,s,{ label,key,min,max,step,unit,
      get: pro => number(pro[key], min,max),
      set: (pro,x) => {
        const next = {...pro};
        if (x === 0) delete next[key]; else next[key] = Number(format(x,2));
        return next;
      },
    });
  }

  function freeRect(rect, raw) {
    const [x,y,w,h] = rect;
    if (raw === 'free') return rect;
    const nw = Math.min(w,h*raw);
    const nh = Math.min(h,w/raw);
    return [x+(w-nw)/2,y+(h-nh)/2,nw,nh];
  }
  function cropRatio(s) {
    if (ratioChoice === 'free') return null;
    // The original ratio follows the orientation of the current full frame.
    if (ratioChoice === 'original') return 1;
    const [w,h] = dimensions(s.ctx.p,s.pro);
    const [a,b] = ratioChoice.split(':').map(Number);
    return a*h/(b*w);
  }
  function cropUpdate(pro, rect) {
    const next = {...pro};
    if (identity(rect)) delete next.crop;
    else {
      const [x,y,w,h] = rect.map(n => Math.round(n*CROP_PRECISION)/CROP_PRECISION);
      const epsilon = 1/CROP_PRECISION;
      const left = clip(x,0,1-epsilon), top = clip(y,0,1-epsilon);
      next.crop = [left,top,clip(w,epsilon,1-left),clip(h,epsilon,1-top)];
    }
    return next;
  }
  function cropEdge(rect, handle, dx,dy, ratio) {
    const [x,y,w,h] = rect;
    if (handle === 'move') return [clip(x+dx,0,1-w),clip(y+dy,0,1-h),w,h];
    const left = handle.includes('w'), top = handle.includes('n');
    const anchorX = left ? x+w : x, anchorY = top ? y+h : y;
    const limitX = left ? anchorX : 1-anchorX, limitY = top ? anchorY : 1-anchorY;
    let nw = clip(w+(left?-dx:dx),MIN_CROP,limitX), nh = clip(h+(top?-dy:dy),MIN_CROP,limitY);
    if (ratio) {
      const cap = Math.min(limitY,limitX/ratio);
      const min = Math.min(cap,Math.max(MIN_CROP,MIN_CROP/ratio));
      nh = clip(Math.abs(dx) >= Math.abs(dy*ratio) ? nw/ratio : nh, min,cap);
      nw = nh*ratio;
    }
    return [left ? anchorX-nw:anchorX,top ? anchorY-nh:anchorY,nw,nh];
  }
  function moveByKeyboard(e,s) {
    const dir = { ArrowLeft: [-1,0], ArrowRight: [1,0], ArrowUp: [0,-1], ArrowDown: [0,1] }[e.key];
    if (!dir) return;
    e.preventDefault(); e.stopPropagation();
    const scale = e.shiftKey ? .05 : .01;
    const crop = cropEdge(cropOf(s.pro),'move',dir[0]*scale,dir[1]*scale,null);
    const next = cropUpdate(s.pro,crop);
    if (!equal(s.pro,next)) commit(s,'移动裁剪框',next);
  }
  function cropEditor(host,s) {
    const ratio = dataKey(node('select'), 'ratio');
    ratio.setAttribute('aria-label','裁剪比例');
    for (const [key,name] of RATIOS) {
      const o = node('option','',name);
      o.value = key;
      ratio.append(o);
    }
    ratio.value = ratioChoice;
    ratio.addEventListener('change', () => {
      ratioChoice = ratio.value;
      if (ratioChoice === 'free') return;
      const desired = cropRatio(s);
      const next = cropUpdate(s.pro,freeRect(cropOf(s.pro),desired));
      if (!equal(s.pro,next)) commit(s,'裁剪 ' + ratio.selectedOptions[0].textContent,next);
    });
    const commands = node('div','pro-toolbar pro-crop-tools');
    const rotate = (label, key, transform) => button(label,key,() => {
      const next = transform({...s.pro});
      recrop(s.pro,next,s.ctx.p);
      ratioChoice = 'free';
      commit(s,label,next);
    });
    const reset = button('重置裁剪','crop-reset',() => {
      ratioChoice = 'free';
      ratio.value = ratioChoice;
      const next = cropUpdate(s.pro,FULL);
      if (!equal(s.pro,next)) commit(s,'重置裁剪',next);
    });
    commands.append(ratio,reset);
    const preview = dataKey(node('div','pro-crop-preview'),'crop-frame');
    preview.tabIndex = 0;
    preview.setAttribute('role','group');
    preview.setAttribute('aria-label','裁剪预览，用方向键移动裁剪框');
    preview.addEventListener('keydown',e => moveByKeyboard(e,s));
    const img = node('canvas','pro-crop-canvas');
    const box = node('div','pro-crop-box');
    box.dataset.handle = 'move';
    for (const key of ['nw','ne','sw','se']) {
      const handle = node('span','pro-handle pro-' + key);
      handle.dataset.handle = key;
      box.append(handle);
    }
    preview.append(img,box);
    s.cropUI = { preview,img,box,ratio,reset,inputs:[] };
    let drag = null;
    preview.addEventListener('pointerdown', e => {
      const target = e.target.closest('[data-handle]');
      if (!target || e.button !== 0) return;
      drag = { id:e.pointerId, handle:target.dataset.handle, from:cropOf(s.pro), initial:s.pro,
        width:preview.clientWidth, height:preview.clientHeight, x:e.clientX,y:e.clientY, moved:false };
      preview.setPointerCapture(e.pointerId);
      preview.focus({preventScroll:true});
      e.preventDefault();
      s.escape = () => stopDrag(false);
    });
    preview.addEventListener('pointermove', e => {
      if (!drag || e.pointerId !== drag.id) return;
      const rect = cropEdge(drag.from,drag.handle,(e.clientX-drag.x)/drag.width,(e.clientY-drag.y)/drag.height,cropRatio(s));
      drag.moved = !equal(drag.from,rect);
      startDraft(s,cropUpdate(drag.initial,rect));
    });
    preview.addEventListener('pointerup', e => { if (drag?.id === e.pointerId) stopDrag(true); });
    preview.addEventListener('pointercancel', e => { if (drag?.id === e.pointerId) stopDrag(false); });
    function stopDrag(save) {
      const previous = drag;
      drag = null; s.escape = null;
      if (preview.hasPointerCapture(previous.id)) preview.releasePointerCapture(previous.id);
      if (save && previous.moved) commit(s,'调整裁剪框',s.pro);
      else cancelDraft(s,previous.initial);
    }
    const coords = node('div','pro-crop-fields');
    ['左 %','上 %','宽 %','高 %'].forEach((label,i) => {
      const input = dataKey(node('input','num'),'crop-' + i);
      input.type = 'number'; input.min = i < 2 ? 0 : MIN_CROP*100; input.max = 100; input.step = .1;
      input.addEventListener('change', () => {
        const rect = cropOf(s.pro), value = input.valueAsNumber / 100;
        if (!Number.isFinite(value)) { syncGeometry(s); return; }
        if (i < 2) rect[i] = clip(value,0,1-rect[i+2]);
        else {
          const desired = cropRatio(s);
          const j = i === 2 ? 3 : 2;
          if (desired) {
            const scale = i === 2 ? 1/desired : desired;
            const max = Math.min(1-rect[i-2],(1-rect[j-2])/scale);
            rect[i] = clip(value,Math.min(MIN_CROP,max),max);
            rect[j] = rect[i]*scale;
          } else rect[i] = clip(value,MIN_CROP,1-rect[i-2]);
        }
        const next = cropUpdate(s.pro,rect);
        if (!equal(s.pro,next)) commit(s,'调整裁剪框',next); else syncGeometry(s);
      });
      s.cropUI.inputs.push(input);
      coords.append(field(label,input));
    });
    const buttons = node('div','pro-toolbar pro-transform');
    buttons.append(
      rotate('向左转 90°','left',p => ({...p,turn:(turnOf(p)+3)%4})),
      rotate('向右转 90°','right',p => ({...p,turn:(turnOf(p)+1)%4})),
      rotate('水平翻转','flip-x',p => ({...p,flipX:!p.flipX})),
      rotate('垂直翻转','flip-y',p => ({...p,flipY:!p.flipY})),
    );
    host.append(commands,preview,coords,buttons);
    setting(host,s,'angle','拉直',-15,15,.1,'°');
    setting(host,s,'tiltX','水平透视');
    setting(host,s,'tiltY','垂直透视');
    syncGeometry(s);
  }

  function cropPixels(s, geom) {
    const ui = s.cropUI, image = sourcePixels(s);
    if (!image?.data) return;
    const key = JSON.stringify(geom);
    if (ui.source === image && ui.pixelKey === key) return;
    ui.source = image; ui.pixelKey = key;
    const {w,h} = geom, scale = Math.min(320/w,260/h,1);
    const width = Math.max(1,Math.round(w*scale)), height = Math.max(1,Math.round(h*scale));
    const cx = ui.img.getContext('2d');
    ui.img.width = width; ui.img.height = height;
    const frame = cx.createImageData(width,height), out = frame.data;
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
      const pt = inverse((x+.5)/width,(y+.5)/height,geom);
      if (!pt || !inside(...pt)) continue;
      const j = 4*(y*width+x);
      const px = clip(Math.floor(pt[0]*image.width),0,image.width-1);
      const py = clip(Math.floor(pt[1]*image.height),0,image.height-1);
      const i = 4*(py*image.width+px);
      out[j] = image.data[i]; out[j+1] = image.data[i+1]; out[j+2] = image.data[i+2]; out[j+3] = image.data[i+3];
    }
    cx.putImageData(frame,0,0);
  }
  function syncGeometry(s) {
    const crop = cropOf(s.pro);
    if (s.cropUI) {
      const { preview,box,inputs,reset } = s.cropUI;
      const geom = geometry(s.ctx.p,s.pro);
      const [x,y,w,h] = crop.map(n => n*100);
      preview.style.aspectRatio = geom.w + ' / ' + geom.h;
      preview.style.maxWidth = Math.max(1,Math.floor(220 * geom.w / geom.h)) + 'px';
      Object.assign(box.style,{left:x+'%',top:y+'%',width:w+'%',height:h+'%'});
      inputs.forEach((input,i) => { input.value = format(crop[i]*100,2); });
      reset.disabled = identity(crop) && ratioChoice === 'free';
      cropPixels(s,geom);
    }
    paintPoints(s);
    syncVisibility(s);
  }

  function curvesOf(pro) {
    return CHANNELS.map((_,ch) => NEUTRAL.map((n,i) => number(pro.curves?.[ch]?.[i],0,255,n)));
  }
  function curveAt(at,s) {
    const tabs = node('div','pro-tabs');
    const chart = node('canvas','pro-curve');
    chart.width = 318; chart.height = 144;
    chart.setAttribute('role','img');
    chart.setAttribute('aria-label','五点曲线图，可拖动控制点，或使用下方数值框');
    const values = node('div','pro-curve-fields');
    const inputs = [];
    function change(pro, i, value) {
      const curves = curvesOf(pro);
      curves[curveChannel][i] = value;
      const next = {...pro};
      if (curves.every(a => equal(a,NEUTRAL))) delete next.curves; else next.curves = curves;
      return next;
    }
    const grid = {x:12,y:12,w:294,h:120};
    function draw() {
      const set = curvesOf(s.pro), target = set[curveChannel];
      const ctx = chart.getContext('2d');
      ctx.clearRect(0,0,chart.width,chart.height);
      ctx.strokeStyle = '#363643'; ctx.lineWidth = 1;
      for (let i = 0; i <= 4; i++) {
        const x = grid.x + grid.w*i/4, y = grid.y + grid.h*i/4;
        ctx.beginPath(); ctx.moveTo(x,grid.y); ctx.lineTo(x,grid.y+grid.h);
        ctx.moveTo(grid.x,y); ctx.lineTo(grid.x+grid.w,y); ctx.stroke();
      }
      ctx.strokeStyle = '#626176';
      ctx.beginPath(); ctx.moveTo(grid.x,grid.y+grid.h); ctx.lineTo(grid.x+grid.w,grid.y); ctx.stroke();
      const xy = (n,i) => [grid.x+grid.w*i/4,grid.y+grid.h*(1-n/255)];
      ctx.strokeStyle = CHANNEL_COLORS[curveChannel]; ctx.lineWidth = 2;
      ctx.beginPath(); target.forEach((v,i) => ctx.lineTo(...xy(v,i))); ctx.stroke();
      ctx.fillStyle = CHANNEL_COLORS[curveChannel];
      target.forEach((v,i) => { ctx.beginPath(); ctx.arc(...xy(v,i),4,0,Math.PI*2); ctx.fill(); });
      inputs.forEach((input,i) => {
        input.value = target[i];
        input.setAttribute('aria-label',CHANNELS[curveChannel] + '输入 ' + NEUTRAL[i] + ' 的输出');
      });
      [...tabs.children].forEach((el,i) => el.setAttribute('aria-pressed',String(i===curveChannel)));
    }
    CHANNELS.forEach((name,i) => tabs.append(button(name,'curve-tab-' + i,() => { curveChannel = i; draw(); })));
    NEUTRAL.forEach((n,i) => {
      const input = dataKey(node('input','num'),'curve-point-' + i);
      input.type = 'number'; input.min = 0; input.max = 255; input.step = 1;
      input.addEventListener('change',() => {
        const x = input.valueAsNumber;
        if (!Number.isFinite(x)) { draw(); return; }
        const next = change(s.pro,i,clip(Math.round(x),0,255));
        if (!equal(s.pro,next)) commit(s,CHANNELS[curveChannel],next);
        if (active === s) draw();
      });
      input.addEventListener('keydown',e => { if (e.key === 'Enter') input.blur(); });
      inputs.push(input);
      values.append(field(String(n),input));
    });
    let drag = null;
    const coordinates = e => {
      const rect = chart.getBoundingClientRect();
      return [(e.clientX-rect.x)*chart.width/rect.width,(e.clientY-rect.y)*chart.height/rect.height];
    };
    chart.addEventListener('pointerdown',e => {
      if (e.button !== 0) return;
      const [x] = coordinates(e);
      drag = { id:e.pointerId, initial:s.pro, point:clip(Math.round((x-grid.x)*4/grid.w),0,4) };
      chart.setPointerCapture(e.pointerId);
      s.escape = () => finish(false);
      update(e);
      e.preventDefault();
    });
    const update = e => {
      if (drag?.id !== e.pointerId) return;
      const [,y] = coordinates(e);
      const n = clip(Math.round((1-(y-grid.y)/grid.h)*255),0,255);
      startDraft(s,change(drag.initial,drag.point,n));
      draw();
    };
    chart.addEventListener('pointermove',update);
    chart.addEventListener('pointerup',e => { if (drag?.id === e.pointerId) finish(true); });
    chart.addEventListener('pointercancel',e => { if (drag?.id === e.pointerId) finish(false); });
    function finish(save) {
      const previous = drag;
      drag = null; s.escape = null;
      if (chart.hasPointerCapture(previous.id)) chart.releasePointerCapture(previous.id);
      if (save && !equal(previous.initial,s.pro)) commit(s,CHANNELS[curveChannel],s.pro);
      else cancelDraft(s,previous.initial);
    }
    const reset = button('重置此通道','curve-reset',() => {
      const curves = curvesOf(s.pro);
      if (equal(curves[curveChannel],NEUTRAL)) return;
      curves[curveChannel] = NEUTRAL.slice();
      const next = {...s.pro};
      if (curves.every(a => equal(a,NEUTRAL))) delete next.curves; else next.curves = curves;
      commit(s,'重置' + CHANNELS[curveChannel],next);
      if (active === s) draw();
    });
    at.append(tabs,chart,values,reset);
    s.syncers.push(draw);
    draw();
  }
  function hslOf(pro) {
    return HUES.map((_,j) => [0,1,2].map(i => number(pro.hsl?.[j]?.[i],-100,100)));
  }
  function hslAt(at,s) {
    const tabs = node('div','pro-tabs pro-hue-buttons');
    HUES.forEach(([name,color],i) => {
      const b = button(name,'hue-' + i,() => {
        hueBand = i;
        setBand();
        s.syncers.forEach(fn => fn());
      });
      b.style.setProperty('--swatch',color);
      tabs.append(b);
    });
    const setBand = () => [...tabs.children].forEach((btn,i) => btn.setAttribute('aria-pressed',String(i===hueBand)));
    setBand();
    at.append(tabs);
    ['色相','饱和度','明度'].forEach((label,i) => attachRange(at,s,{
      label,key:'hsl-' + i,min:-100,max:100,
      get: pro => hslOf(pro)[hueBand][i],
      set: (pro,x) => {
        const hsl = hslOf(pro);
        hsl[hueBand][i] = x;
        const next = {...pro};
        if (hsl.every(row => row.every(n => n===0))) delete next.hsl; else next.hsl = hsl;
        return next;
      },
    }));
  }

  function normPoint(pt) {
    if (Array.isArray(pt) && (pt.length === 2 || pt.length === 3) && inside(pt[0], pt[1])) {
      return { x: clip(pt[0], 0, 1), y: clip(pt[1], 0, 1), r: Number.isFinite(pt[2]) ? clip(pt[2], 0.004, 0.15) : 0.018 };
    }
    if (pt && typeof pt === 'object' && !Array.isArray(pt) && inside(pt.x, pt.y)) {
      return { x: clip(pt.x, 0, 1), y: clip(pt.y, 0, 1), r: Number.isFinite(pt.r) ? clip(pt.r, 0.004, 0.15) : 0.018 };
    }
    return null;
  }
  function pointsFor(s) {
    const raw = (s.pro.protect || s.ctx.commit) ? s.pro.protect?.points : s.ctx.p.points;
    return Array.isArray(raw) ? raw.map(normPoint).filter(Boolean).slice(0, MAX_POINTS) : [];
  }
  function withProtectPoints(s, nextPoints) {
    const next = { ...s.pro };
    const strokes = Array.isArray(s.pro.protect?.strokes) ? s.pro.protect.strokes : [];
    if (nextPoints.length || strokes.length) {
      next.protect = { ...(s.pro.protect || {}), points: nextPoints, strokes };
    } else {
      delete next.protect;
    }
    return next;
  }
  function displayed(s,pt) {
    const at = forward(pt,geometry(s.ctx.p,s.pro));
    if (!at || !inside(...at)) return null;
    const [x,y,w,h] = cropOf(s.pro);
    const m = (at[0]-x)/w, n = (at[1]-y)/h;
    return inside(m,n) ? [clip(m,0,1),clip(n,0,1)] : null;
  }
  function originalAt(s,m,n) {
    const [x,y,w,h] = cropOf(s.pro);
    return inverse(x+m*w,y+n*h,geometry(s.ctx.p,s.pro));
  }
  function paintPoints(s) {
    if (!s.overlay) return;
    const points = pointsFor(s);
    s.pointLayer.replaceChildren();
    let visible = 0;
    for (const [i,pt] of points.entries()) {
      const at = displayed(s,[pt.x,pt.y]);
      if (!at) continue;
      const mark = node('span','pro-point',String(i+1));
      mark.style.left = at[0]*100 + '%'; mark.style.top = at[1]*100 + '%';
      s.pointLayer.append(mark);
      visible++;
    }
    if (s.pointCount) {
      s.pointCount.textContent = points.length + ' 个标记' + (visible !== points.length ? ' · ' + (points.length-visible) + ' 个在当前画面外' : '');
      s.pointRemove.disabled = !points.length;
      s.pointCenter.disabled = !(s.ctx.commit || s.ctx.dirty) || points.length >= MAX_POINTS;
    }
  }
  function addPoint(s,pt) {
    const points = pointsFor(s);
    if (!pt || !inside(...pt)) { s.ctx.toast('请选择画面中的原图区域'); return; }
    if (points.length >= MAX_POINTS) { s.ctx.toast('已达到保护点数量上限'); return; }
    const nextPoints = [...points, { x: clip(pt[0], 0, 1), y: clip(pt[1], 0, 1), r: 0.018 }];
    const next = withProtectPoints(s, nextPoints);
    if (s.ctx.commit) {
      commit(s, '添加保护点', next);
      if (Array.isArray(s.ctx.p.points) && s.ctx.p.points.length !== nextPoints.length) {
        s.ctx.p.points = nextPoints.map(item => [item.x, item.y, item.r]);
        s.ctx.dirty?.();
      }
      if (active === s) paintPoints(s);
    } else {
      s.pro = next;
      s.ctx.p.points = nextPoints.map(item => [item.x, item.y, item.r]);
      paintPoints(s);
      s.ctx.dirty?.();
    }
    s.ctx.toast('已添加保护点');
  }
  function tool(s,name) {
    currentTool = currentTool === name ? '' : name;
    syncVisibility(s);
  }
  function markTools(at,s) {
    const buttons = node('div','pro-toolbar');
    const add = button('在画面标记','add-point',() => tool(s,'point'));
    const center = button('标记画面中心','center-point',() => addPoint(s,originalAt(s,.5,.5)));
    const remove = button('移除最后一个','remove-point',() => {
      const points = pointsFor(s);
      if (!points.length) return;
      const nextPoints = points.slice(0,-1);
      const next = withProtectPoints(s, nextPoints);
      if (s.ctx.commit) {
        commit(s, '移除保护点', next);
        if (Array.isArray(s.ctx.p.points) && s.ctx.p.points.length !== nextPoints.length) {
          s.ctx.p.points = nextPoints.map(item => [item.x, item.y, item.r]);
          s.ctx.dirty?.();
        }
        if (active === s) paintPoints(s);
      } else {
        s.pro = next;
        s.ctx.p.points = nextPoints.map(item => [item.x, item.y, item.r]);
        paintPoints(s);
        s.ctx.dirty?.();
      }
    });
    const count = node('p','pro-note');
    count.setAttribute('aria-live','polite');
    at.append(node('p','pro-note','保护点随原图位置移动，可用来检查裁剪后的对齐。'),buttons,count);
    buttons.append(add,center,remove);
    s.pointButton = add; s.pointCount = count; s.pointRemove = remove; s.pointCenter = center;
    add.disabled = !(s.ctx.commit || s.ctx.dirty);
    paintPoints(s);
  }

  function sourcePixels(s) { return s.ctx.p.px || s.source; }
  function neutralPixel(r,g,b,a) {
    return a >= 224 && Math.max(r,g,b) <= 247 && Math.min(r,g,b) >= 8;
  }
  function sampleWhite(s, pt) {
    const image = sourcePixels(s);
    if (!image?.data || !pt || !inside(...pt)) return null;
    const { width,height,data } = image;
    const midX = Math.floor(pt[0] * width), midY = Math.floor(pt[1] * height);
    const sums = [0,0,0];
    let count = 0;
    for (let y = Math.max(0,midY-3); y < Math.min(height,midY+4); y++) {
      for (let x = Math.max(0,midX-3); x < Math.min(width,midX+4); x++) {
        const i = 4*(y*width+x);
        if (!neutralPixel(data[i],data[i+1],data[i+2],data[i+3])) continue;
        for (let k=0;k<3;k++) sums[k] += data[i+k];
        count++;
      }
    }
    return count ? sums.map(n => n/count) : null;
  }
  function autoWhite(s) {
    const image = sourcePixels(s);
    if (!image?.data) return null;
    const { data,width,height } = image;
    const step = Math.max(1,Math.floor(Math.sqrt(width*height/35000)));
    const sums = [0,0,0];
    let weight = 0;
    for (let y = 0; y < height; y += step) for (let x = 0; x < width; x += step) {
      const i = 4*(y*width+x), [r,g,b] = [data[i],data[i+1],data[i+2]];
      const max = Math.max(r,g,b), min = Math.min(r,g,b);
      const sat = max-min;
      if (!neutralPixel(r,g,b,data[i+3]) || max < 52 || sat > 70) continue;
      const confidence = (1-sat/76)**2;
      sums[0] += r*confidence; sums[1] += g*confidence; sums[2] += b*confidence; weight += confidence;
    }
    return weight ? sums.map(n => n/weight) : null;
  }
  function whiteBalance(s, rgb, label) {
    if (!rgb) { s.ctx.toast('未找到可用的中性色，请选择未过曝的白色或灰色区域'); return; }
    const v = (s.ctx.state.v || Array(10).fill(0)).slice();
    const [r,g,b] = rgb;
    // In the base engine, temperature adds opposite offsets to R/B, while tint adjusts G.
    v[1] = clip(Math.round((b-r)/1.1),-100,100);
    v[8] = clip(Math.round((g-(r+b)/2)/.504),-100,100);
    currentTool = '';
    syncVisibility(s);
    commit(s,label,s.pro,v);
  }
  function whiteTools(at,s) {
    const controls = node('div','pro-toolbar');
    const auto = button('自动白平衡','white-auto',() => whiteBalance(s,autoWhite(s),'自动白平衡'));
    const dropper = button('白平衡吸管','white-dropper',() => tool(s,'white'));
    const reset = button('还原拍摄值','white-reset',() => {
      const v = (s.ctx.state.v || Array(10).fill(0)).slice();
      v[1] = v[8] = 0;
      commit(s,'还原白平衡',s.pro,v);
    });
    s.whiteButtons = [auto,dropper];
    s.whiteButton = dropper;
    s.whiteStatus = node('p','pro-note');
    s.whiteStatus.setAttribute('aria-live','polite');
    controls.append(auto,dropper,reset);
    at.append(controls,s.whiteStatus);
  }

  function makeOverlay(s) {
    const photo = document.getElementById('photo');
    if (!photo) return;
    const overlay = node('div','pro-overlay');
    const canvas = node('canvas','pro-clip-mask');
    const pts = node('div','pro-point-layer');
    const action = node('button','pro-photo-action');
    action.type='button';
    action.hidden = true;
    action.addEventListener('pointerdown',e => e.stopPropagation());
    action.addEventListener('pointerup',e => e.stopPropagation());
    action.addEventListener('click',e => {
      e.stopPropagation();
      if (!currentTool) return;
      const rect = action.getBoundingClientRect();
      const m = e.detail ? (e.clientX-rect.x)/rect.width : .5;
      const n = e.detail ? (e.clientY-rect.y)/rect.height : .5;
      const pt = originalAt(s,m,n);
      if (currentTool === 'point') addPoint(s,pt);
      else whiteBalance(s,sampleWhite(s,pt),'吸管白平衡');
    });
    overlay.append(canvas,pts,action);
    canvas.setAttribute('aria-hidden','true');
    pts.setAttribute('aria-hidden','true');
    photo.append(overlay);
    s.overlay=overlay; s.pointLayer=pts; s.mask=canvas; s.photoAction=action;
  }
  function syncVisibility(s) {
    const path = document.querySelector('#photo .effect')?.style.clipPath || 'none';
    const original = path.includes('100%');
    const ready = !!sourcePixels(s)?.data;
    if (s.pointButton) s.pointButton.setAttribute('aria-pressed',String(currentTool==='point'));
    if (s.whiteButton) {
      s.whiteButtons.forEach(b => { b.disabled = !ready; });
      s.whiteButton.setAttribute('aria-pressed',String(currentTool==='white'));
      s.whiteStatus.textContent = currentTool === 'white'
        ? '点击画面中应为白色或灰色的位置。按 Esc 退出取样。'
        : '自动或手动选取中性色可校正冷暖和偏色。';
    }
    if (!s.overlay) return;
    s.pointLayer.style.clipPath = path;
    s.mask.style.clipPath = path;
    s.mask.hidden = !warning || original;
    s.photoAction.hidden = !currentTool || original;
    const actionName = currentTool === 'point' ? '在画面中心添加保护点' : '在画面中心取样白平衡';
    s.photoAction.setAttribute('aria-label',actionName);
    s.photoAction.title = currentTool === 'point' ? '点击添加保护点 · Esc 退出' : '点击选取中性色 · Esc 退出';
  }

  function spectrum(at,s) {
    const group = node('section','pro-scope');
    const head = node('div','pro-scope-head');
    const title = node('h3','','直方图');
    const toggle = button('曝光警示','warnings',() => {
      warning = !warning;
      toggle.setAttribute('aria-pressed',String(warning));
      syncVisibility(s);
      if (s.lastCanvas) painted(s.lastCanvas);
    });
    toggle.setAttribute('aria-pressed',String(warning));
    toggle.title = '红色标记过曝，蓝色标记欠曝';
    const canvas = node('canvas','pro-histogram');
    const legend = node('div','pro-legend');
    CHANNELS.forEach((label,i) => {
      const l = node('span','',i ? label : '明度');
      l.style.setProperty('--swatch',CHANNEL_COLORS[i]);
      legend.append(l);
    });
    const counts = node('p','pro-note','等待预览');
    counts.setAttribute('aria-live','polite');
    canvas.width = 318; canvas.height = 96;
    canvas.setAttribute('role','img');
    canvas.setAttribute('aria-label','明度、红、绿、蓝像素分布');
    head.append(title,toggle);
    group.append(head,canvas,legend,counts);
    at.append(group);
    s.hist=canvas; s.counts=counts;
    s.sample=node('canvas');
  }
  function drawHistogram(s,bins) {
    const canvas=s.hist, g=canvas.getContext('2d');
    const w=canvas.width, h=canvas.height;
    g.clearRect(0,0,w,h);
    g.strokeStyle='#373743';
    g.beginPath();
    for (let i=1;i<4;i++) { g.moveTo(i*w/4,0); g.lineTo(i*w/4,h); }
    g.stroke();
    if (!bins) return;
    const max = Math.max(1,...bins.flatMap(b => Array.from(b)));
    for (const i of [1,2,3,0]) {
      const data=bins[i];
      g.beginPath();
      g.moveTo(0,h);
      data.forEach((n,k) => g.lineTo(k*w/255,h-(h-3)*Math.sqrt(n/max)));
      g.lineTo(w,h);
      g.closePath();
      g.fillStyle=CHANNEL_COLORS[i] + '28'; g.fill();
      g.strokeStyle=CHANNEL_COLORS[i]; g.lineWidth=i ? 1 : 1.4; g.stroke();
    }
  }
  function painted(canvas) {
    const s = active;
    if (!s?.ctx.p || !canvas?.width || !canvas?.height || !s.hist) return;
    s.lastCanvas=canvas;
    const scale=Math.min(1,512/Math.max(canvas.width,canvas.height));
    const w=Math.max(1,Math.round(canvas.width*scale)), h=Math.max(1,Math.round(canvas.height*scale));
    if (s.sample.width!==w || s.sample.height!==h) { s.sample.width=w; s.sample.height=h; }
    const ctx=s.sample.getContext('2d',{willReadFrequently:true});
    ctx.clearRect(0,0,w,h);
    ctx.drawImage(canvas,0,0,w,h);
    const bins=Array.from({length:4},()=>new Uint32Array(256));
    const img=ctx.getImageData(0,0,w,h).data;
    const mask = warning && s.mask ? s.mask : null;
    const mg = mask?.getContext('2d'), data = mg?.createImageData(w,h);
    let hi=0,lo=0,total=0;
    for (let i=0;i<img.length;i+=4) {
      if (img[i+3] < 128) continue;
      const r=img[i], g=img[i+1], b=img[i+2];
      bins[0][Math.round(.2126*r+.7152*g+.0722*b)]++;
      bins[1][r]++; bins[2][g]++; bins[3][b]++;
      total++;
      const peak = Math.max(r,g,b);
      const isHigh=peak>=CLIP_HIGH, isLow=peak<=CLIP_LOW;
      if (isHigh) hi++;
      if (isLow) lo++;
      if (data && (isHigh || isLow)) {
        data.data[i] = isHigh ? 252 : 41;
        data.data[i+1] = isHigh ? 58 : 131;
        data.data[i+2] = isHigh ? 86 : 255;
        data.data[i+3] = 152;
      }
    }
    if (mask && data) { mask.width=w; mask.height=h; mg.putImageData(data,0,0); }
    const text=total ? '欠曝 ' + (100*lo/total).toFixed(1) + '% · 过曝 ' + (100*hi/total).toFixed(1) + '%' : '当前画面无不透明像素';
    if (s.counts.textContent!==text) s.counts.textContent=text;
    drawHistogram(s,bins);
    syncGeometry(s);
  }

  function clearActive() {
    if (!active) return;
    active.overlay?.remove();
    document.removeEventListener('keydown',active.key,true);
    active = null;
  }
  function leave() {
    clearActive();
    currentTool = '';
  }
  function mount(ctx) {
    const p = ctx.p;
    const focus = ctx.panel.contains(document.activeElement) ? document.activeElement.dataset.f : null;
    const scroll = ctx.panel.scrollTop;
    clearActive();
    if (p !== rememberedPhoto) {
      rememberedPhoto = p;
      currentTool = '';
      ratioChoice = 'free';
    }
    const s = active = {ctx,pro:{...(ctx.state?.pro || {})},syncers:[]};
    ctx.panel.replaceChildren();
    const root = node('div','pro-panel');
    root.append(node('h2','','专业'));
    ctx.panel.append(root);
    if (!p || p.missing || p.pending) {
      root.append(node('p','panel-empty',p ? '原片预览可用后即可调整。' : '打开照片后即可调整构图与光色。'));
      if (!p) {
        const open = node('button','main pro-open','打开照片…');
        open.type = 'button'; open.dataset.act = 'open'; root.append(open);
      }
      return;
    }
    spectrum(root,s);
    makeOverlay(s);
    cropEditor(detail(root,'构图'),s);
    markTools(detail(root,'保护点'),s);
    whiteTools(detail(root,'白平衡'),s);
    for (const [title,items] of SETTINGS) {
      const group = detail(root,title);
      for (const [id,label,min] of items) setting(group,s,id,label,min);
    }
    curveAt(detail(root,'曲线'),s);
    hslAt(detail(root,'色相、饱和度、明度'),s);
    syncVisibility(s);
    const focusTarget = focus && [...root.querySelectorAll('[data-f]')].find(el => el.dataset.f===focus);
    ctx.panel.scrollTop = scroll;
    focusTarget?.focus({preventScroll:true});
    s.key = e => {
      if (e.key !== 'Escape' || (!s.escape && !currentTool)) return;
      e.preventDefault(); e.stopPropagation();
      if (s.escape) { const cancel = s.escape; s.escape = null; cancel(); }
      else { currentTool = ''; syncVisibility(s); }
    };
    document.addEventListener('keydown',s.key,true);
    if (!p.px && p.src && window.YJ?.decode) {
      window.YJ.decode(p.src).then(pixels => {
        if (active !== s) return;
        s.source = pixels;
        syncGeometry(s);
      }).catch(() => {});
    }
  }

  window.ProUI=Object.freeze({mount,painted,leave});
})();
