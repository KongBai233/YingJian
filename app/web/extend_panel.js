/* 影简 0.4.2 · 扩图与换装选区（C06）。确定性镜像/纯色扩边，参考图换装为选区辅助（非生成式）。 */
(() => {
  'use strict';
  const U = () => window.PortraitUI.tools;
  const GREEN = '#65efa9', RED = '#ff677e';
  const DIRECTIONS = [
    ['topLeft', '左上'], ['topRight', '右上'], ['bottomLeft', '左下'], ['bottomRight', '右下'],
    ['left', '左'], ['right', '右'], ['top', '上'], ['bottom', '下'],
  ];
  const DIRS = new Set(DIRECTIONS.map(([id]) => id));
  const SOLID_COLORS = [['#ffffff', '白'], ['#4386bd', '证件蓝'], ['#bb384a', '证件红'], ['#202124', '深灰'], ['#8a6d3b', '驼色']];
  const HEX = /^#[0-9a-f]{6}$/i;
  const MAX_STROKES = 128;
  const clampRatio = r => Number.isFinite(r) ? Math.min(4, Math.max(1, r)) : 1.5;
  const normDir = d => DIRS.has(d) ? d : 'left';
  const isHex = c => typeof c === 'string' && HEX.test(c) ? c.toLowerCase() : null;
  const hasPerson = (pro, p) => {
    const a = p?.analysis;
    if (a && Array.isArray(a.faces) && a.faces.length > 0) return true;
    const port = pro?.portrait;
    return !!(port && port.enabled !== false);
  };
  const list = input => Array.isArray(input) ? input : [];
  function bound(n, min, max, otherwise = 0) {
    return typeof n === 'number' && Number.isFinite(n) ? Math.min(max, Math.max(min, n)) : otherwise;
  }
  const expandOf = pro => {
    const raw = pro?.expand || {};
    const fill = raw.fill || (raw.color ? 'solid' : 'mirror');
    return { enabled: false, direction: 'left', ratio: 2, fill, color: undefined, lockOriginal: true, ...raw, fill };
  };
  const expandActive = s => !!expandOf(current(s)).enabled;
  const outfitOf = pro => ({ enabled: false, add: [], sub: [], threshold: 40, expand: 0, feather: 6, matchLight: false, bgAsset: null, ...(pro?.outfit || {}) });
  // 对照 LayerRender.swift BackgroundAssetRef.parse 与 layers.js：仅持久化白名单五键（thumb 等展示字段留存 ctx.backgrounds）。
  function normalizeAssetRef(asset) {
    if (!asset || typeof asset !== 'object') return null;
    const { id, name, sha256, width, height } = asset;
    const enc = new TextEncoder();
    const badText = (v, limit) => typeof v !== 'string' || !v.trim() || v === '.' || v === '..' ||
      enc.encode(v).length > limit || /[\x00-\x1f\x7f-\x9f\/\\:]/.test(v);
    if (badText(id, 128) || badText(name, 256) || typeof sha256 !== 'string' || !/^[a-f0-9]{64}$/i.test(sha256)) {
      throw Error('参考图信息不完整，请重新选择图片。');
    }
    const ref = { id, name, sha256: sha256.toLowerCase() };
    if (Number.isInteger(width) && width > 0) ref.width = width;
    if (Number.isInteger(height) && height > 0) ref.height = height;
    return ref;
  }
  const clean = (label, max = 40) => String(label).replace(/\p{C}/gu, '').trim().slice(0, max);

  const locals = new WeakMap();
  const analyzedTried = new WeakSet();
  let active = null;
  function remember(p) {
    if (!locals.has(p)) locals.set(p, {
      tab: 'expand', tool: '', brush: 40, note: '', error: false, busy: false,
      trial: null, conflict: false, backdrop: 'none',
      expanded: {},
    });
    return locals.get(p);
  }
  /* ---------- 状态与写入 ---------- */
  function current(s) { return s.ctx.state?.pro || {}; }
  function readonly(s) { return !!s.ctx.broken?.(); }
  function commitExpand(s, label, change) {
    const next = { ...s.base };
    const merged = { ...expandOf(s.base), ...change(expandOf(s.base)) };
    if (merged.fill === 'mirror') delete merged.color;
    next.expand = merged;
    U().submit(s, clean(label), next);
  }
  function commitOutfit(s, label, change) {
    const next = { ...s.base };
    const prev = outfitOf(s.base);
    const draft = change(prev);
    // enabled 由调用方显式给出；未给出时保留 pro 当前值，默认 false 不得覆盖 payload 的 true。
    const enabled = draft.enabled !== undefined ? draft.enabled : (next.outfit?.enabled ?? false);
    const add = draft.add !== undefined ? cloneStrokes(draft.add) : cloneStrokes(prev.add);
    const sub = draft.sub !== undefined ? cloneStrokes(draft.sub) : cloneStrokes(prev.sub);
    const rawAsset = draft.bgAsset !== undefined ? draft.bgAsset : prev.bgAsset;
    const bgAsset = rawAsset ? normalizeAssetRef(rawAsset) : null;
    next.outfit = { ...prev, ...draft, add, sub, bgAsset, enabled };
    U().submit(s, clean(label), next);
  }
  function requestAnalysisIfNeeded(s) {
    const p = s.ctx.p;
    if (!p || p.analysis || analyzedTried.has(p) || typeof s.ctx.analyze !== 'function') return;
    analyzedTried.add(p);
    Promise.resolve().then(() => s.ctx.analyze()).then(res => {
      if (!res || typeof res !== 'object') return;
      if (!p.analysis) p.analysis = res;
      if (active && active.alive && active.ctx.p === p && active.ctx.isCurrent?.() && active.local?.tab === 'expand' && !active.draft) {
        active.render();
      }
    }).catch(() => {});
  }
  /* ---------- 扩图 ---------- */
  function expandBlock(at, s) {
    const { el, section, note, select, toggle, slider, group, btn } = U();
    const m = expandOf(current(s));
    const card = section(at);
    card.classList.add('x3-expand');
    card.append(el('h3', '', '扩图 · 非生成式（local-non-generative）'));
    const locked = readonly(s);
    const disabled = s.busy || locked;
    toggle(card, 'expand-enabled', '启用扩图层', !!m.enabled, value => {
      if (disabled) return;
      commitExpand(s, value ? '启用扩图' : '关闭扩图', x => ({ ...x, enabled: value }));
    }).disabled = locked;
    if (!m.enabled) {
      card.append(note('扩展区为镜像反射或纯色填充，不生成新画面；原区像素逐字节锁定。'));
      const local=btn('expand-go-local','前往本地AI',()=>{});
      local.dataset.act='mode';local.dataset.m='local';
      card.append(note('需要在本机消除选区或放大当前画面，可使用本地AI。'),local);
      return;
    }
    const dirRow = group();
    dirRow.classList.add('x3-dir');
    for (const [id, label] of DIRECTIONS) {
      const b = btn('expand-dir-' + id, label, () => {
        if (disabled || m.direction === id) return;
        commitExpand(s, '调整扩图方向', x => ({ ...x, direction: id }));
      }, m.direction === id);
      b.disabled = disabled;
      dirRow.append(b);
    }
    card.append(dirRow);
    slider(card, s, {
      key: 'expand-ratio', label: '目标倍数', min: 1, max: 4, neutral: 2,
      get: pro => Math.round(clampRatio(bound(expandOf(pro).ratio, 1, 4))),
      set: (pro, value) => {
        // 滑杆值即 1–4 倍；非整数（如 1.5）拒绝并提示，不进草稿。
        if (!Number.isFinite(value) || value < 1 || value > 4 || !Number.isInteger(value)) {
          s.ctx.toast?.('比例只能是 1–4 的整数倍。');
          return pro;
        }
        return { ...pro, expand: { ...expandOf(pro), ratio: value } };
      },
    });
    const ratioNum = card.querySelector('[data-f="expand-ratio-num"]');
    if (ratioNum) ratioNum.addEventListener('change', () => {
      const raw = ratioNum.valueAsNumber;
      if (!Number.isFinite(raw) || raw < 1 || raw > 4 || !Number.isInteger(raw)) {
        s.ctx.toast?.('比例只能是 1–4 的整数倍，已调整到有效范围。');
      }
    }, true);
    const fillRow = group();
    // 对照 Vector 的 Pro.expandWarning 触发条件：
    //   含人脸或前景≥25%，且镜像填充（color==nil），且
    //   单向（left/right/top/bottom）比例 ≥1.5×，双向（四角）比例 ≥1.25×。
    // 面板按相同口径决定是否前置纯色与显示提醒；新载入未精修照片
    // （宿主 analysis 尚未回填、无 portrait 记录）按保守口径视为含人像，
    // 保证提醒可见；有人脸记录或前台占比结论时按宿主结论。
    const analysis = s.ctx.p?.analysis;
    const hasPortraitRecord = !!current(s).portrait;
    const analyzed = !!(analysis && Array.isArray(analysis.faces)) || hasPortraitRecord;
    const person = analyzed ? hasPerson(current(s), s.ctx.p) : true;
    const corner = m.direction === 'topLeft' || m.direction === 'topRight' || m.direction === 'bottomLeft' || m.direction === 'bottomRight';
    const large = m.fill === 'mirror' && person && m.ratio >= (corner ? 1.25 : 1.5);
    const warnMirror = large;
    const solidFirst = large;
    const mirrorBtn = btn('expand-fill-mirror', '镜像反射', () => { if (!disabled) commitExpand(s, '填充方式 · 镜像', x => ({ ...x, fill: 'mirror', color: undefined })); }, m.fill !== 'solid');
    const solidBtn = btn('expand-fill-solid', '纯色', () => { if (!disabled) commitExpand(s, '填充方式 · 纯色', x => ({ ...x, fill: 'solid', color: x.color || '#ffffff' })); }, m.fill === 'solid');
    if (solidFirst) fillRow.append(solidBtn, mirrorBtn);
    else fillRow.append(mirrorBtn, solidBtn);
    card.append(fillRow);
    if (warnMirror) {
      card.append(note('镜像可能复制人物（当前为非生成式镜像扩边），大幅扩图建议改用纯色填充或减小扩展倍数。', true));
    }
    if (m.fill === 'solid') {
      const row = group();
      row.classList.add('x3-color-fields');
      const color = isHex(m.color) || '#ffffff';
      const swatch = el('input'), hex = el('input');
      swatch.type = 'color'; hex.type = 'text'; hex.maxLength = 7;
      swatch.value = color; hex.value = color;
      swatch.dataset.f = 'expand-color'; hex.dataset.f = 'expand-color-hex';
      swatch.addEventListener('input', () => { if (disabled) return; const v = isHex(swatch.value); if (v) commitExpand(s, '更换扩图底色', x => ({ ...x, color: v })); });
      hex.addEventListener('change', () => {
        if (disabled) return;
        const v = isHex(hex.value.trim());
        if (!v) { hex.value = color; s.ctx.toast?.('请输入形如 #FFFFFF 的六位底色。'); return; }
        commitExpand(s, '更换扩图底色', x => ({ ...x, color: v }));
      });
      for (const [c, label] of SOLID_COLORS) {
        const b = btn('expand-swatch-' + c.slice(1), label, () => { if (!disabled) commitExpand(s, '更换扩图底色', x => ({ ...x, color: c })); }, color === c);
        b.style.setProperty('--swatch', c);
        row.append(b);
      }
      row.append(swatch, hex);
      card.append(row);
      if (!isHex(m.color)) card.append(note('缺少扩展源：纯色未选色值，应用已禁用。', true));
    }
    toggle(card, 'expand-lock', '锁定原画面', m.lockOriginal !== false, value => {
      if (!disabled) commitExpand(s, value ? '锁定原画面' : '放开原画面', x => ({ ...x, lockOriginal: value }));
    }).disabled = locked;
  }

  function expandActions(at, s) {
    const { group, btn, note } = U();
    const m = expandOf(current(s));
    const row = group();
    row.classList.add('x3-actions');
    const enabled = !!m.enabled;
    const sourceMissing = m.fill === 'solid' && !isHex(m.color);
    const locked = readonly(s);
    const previewBtn = btn('expand-preview', '生成预览', () => previewExpand(s), false, sourceMissing || s.busy || locked);
    row.append(previewBtn,
      btn('expand-apply', '应用扩图', () => applyExpand(s), false, sourceMissing || s.busy || locked),
      btn('expand-abandon', '放弃', () => abandonExpand(s), false, !enabled || locked),
      btn('expand-undo', '撤销', () => s.undo?.(), false, !s.undo || locked));
    if (sourceMissing && enabled) row.append(note('纯色未选色值，应用不可用。', true));
    at.append(row);
  }

  async function previewExpand(s) {
    if (s.busy || readonly(s)) return;
    const m = expandOf(current(s));
    if (m.fill === 'solid' && !isHex(m.color)) return;
    s.busy = true;
    s.local.note = '';
    s.render();
    const frame = m;
    try {
      // 原生未接入 previewExpand 时，把预览结果写入 trial，等待宿主渲染。
      const src = s.ctx.previewExpand ? await s.ctx.previewExpand(frame) : null;
      if (!s.alive || !s.ctx.isCurrent?.() || readonly(s)) return;
      s.trial = src ? { src, pro: { ...current(s), expand: { ...frame, enabled: true } } } : null;
      if (!src) s.local.note = '预览需原生出图支持；本批仅记录参数，不生成新画面。';
      s.render();
    } catch (e) {
      if (s.alive) {
        s.local.error = true;
        s.local.note = e.message || '扩图预览失败，草稿已保留。';
        s.conflict = true;
        s.render();
      }
    } finally {
      s.busy = false;
      if (s.alive) s.render();
    }
  }

  function applyExpand(s) {
    const m = expandOf(current(s));
    if (m.fill === 'solid' && !isHex(m.color)) return;
    commitExpand(s, '应用扩图（' + m.direction + ' ' + clampRatio(m.ratio) + '× ' + (m.fill === 'mirror' ? '镜像' : '纯色') + '）', x => ({ ...x }));
  }

  function abandonExpand(s) {
    if (readonly(s)) return;
    s.local.note = '已放弃扩图，画布回到原尺寸。';
    commitExpand(s, '放弃扩图', () => ({ enabled: false }));
    if (s.alive) s.render();
  }

  /* ---------- 换装选区 ---------- */
  function outfitBlock(at, s) {
    const { el, section, note, toggle, slider, group, btn, detail, localSlider } = U();
    const m = outfitOf(current(s));
    const card = section(at);
    card.classList.add('x3-outfit');
    card.append(el('h3', '', '换装 · 选区辅助模式（local-non-generative）'));
    if (expandActive(s)) {
      const guard = el('div', 'x3-guard');
      guard.setAttribute('role', 'status');
      guard.append(note('已启用扩图；换装选区须在原始画布上取点，请先在扩图标签关闭扩图或放弃扩图后再使用换装选区。', true));
      if (m.enabled || list(m.add).length || list(m.sub).length || m.bgAsset) {
        guard.append(note('已保留原有换装数据，当前仅阻止继续修改选区，不会破坏已有记录。'));
      }
      const goBtn = btn('outfit-goto-expand', '前往扩图', () => {
        s.local.tab = 'expand';
        s.local.tool = '';
        s.local.note = '';
        s.local.error = false;
        s.render();
      });
      goBtn.classList.add('main');
      guard.append(goBtn);
      card.append(guard);
      return;
    }
    const locked = readonly(s);
    const disabled = s.busy || locked;
    // 编辑开关与持久化启用分开（对照 Vector LayerRender 校验：enabled 时须齐备
    // 参考图 + ≥1 笔红笔，否则原生拒绝）。开启开关只建本地草稿，缺项不写
    // enabled:true；引用齐备（参考图 + ≥1 笔 add）才以 enabled:true 提交。
    toggle(card, 'outfit-enabled', '启用换装选区', !!m.enabled || !!s.outfitDraft, value => {
      if (disabled) return;
      if (value && !m.enabled) {
        if (outfitReady(m)) {
          s.outfitDraft = null;
          commitOutfit(s, '启用换装选区', x => ({ ...x, enabled: true }));
          return;
        }
        // 仅记录本地“准备圈选”标志，不缓存任何笔划或参考图；历史才是唯一来源。
        s.outfitDraft = { enabled: false };
        s.render();
      } else if (!value && (m.enabled || s.outfitDraft)) {
        // 关闭：清除本地标志；若已落库为启用态则写 enabled:false，保留历史中的参考图与笔划以便复用。
        s.outfitDraft = null;
        if (m.enabled) commitOutfit(s, '关闭换装选区', x => ({ ...x, enabled: false }));
        else s.render();
      } else {
        const m2 = outfitOf(current(s));
        const enable = value && outfitReady(m2);
        s.outfitDraft = null;
        commitOutfit(s, value ? '启用换装选区' : '关闭换装选区', x => ({ ...x, enabled: enable }));
      }
    }).disabled = locked;
    if (!m.enabled) {
      // 未启用态：笔划与参考图直接读取历史 pro.outfit，编辑入口常驻。
      const d = list(m.add).length + list(m.sub).length;
      card.append(note('红笔圈定衣物（红选），绿笔擦除（减选），阈值扩选同色系连续块。五官、手部与背景默认锁定。'),
        note(d ? '已保留 ' + d + ' 笔草稿。画到至少 1 笔红选并导入参考图后自动以启用态保存。' : '画到至少 1 笔红选并导入参考图后自动以启用态保存。', true),
        note('本批为选区辅助原型：圈选结果供原生渲染参考，不生成新画面。'));
      brushTools(card, s, m, disabled);
      refTools(card, s, m, disabled);
      return;
    }
    // 已提交态：圈选/擦除入口常驻，漏选区可随时手动补圈（对照 Vector 边界复查口径）。
    card.append(note('圈选未覆盖的区域可用红笔补圈、绿笔擦除，补选不依赖放宽保护。'),
      note('本批为选区辅助原型：圈选结果供原生渲染参考，不生成新画面。'));
    brushTools(card, s, m, disabled);
    refTools(card, s, m, disabled);
  }

  function brushTools(card, s, source, disabled) {
    const { detail, group, btn, note, localSlider, slider } = U();
    const brush = detail(card, s, 'brush', '选区画笔', true);
    const row = group();
    row.append(
      btn('outfit-add', '红笔圈选', () => toggleTool(s, 'outfit-add'), s.local.tool === 'outfit-add'),
      btn('outfit-sub', '绿笔减选', () => toggleTool(s, 'outfit-sub'), s.local.tool === 'outfit-sub'),
    );
    for (const b of row.querySelectorAll('button')) b.disabled = disabled;
    brush.append(row, note('减选与全局保护区为硬保护，扩选不会覆盖。'));
    localSlider(brush, s, 'brush', '画笔半径', 4, 250, 40);

    const th = detail(card, s, 'threshold', '自动扩选', true);
    slider(th, s, {
      key: 'outfit-threshold', label: '扩选阈值', min: 0, max: 100,
      get: pro => Math.round(bound(outfitOf(pro).threshold, 0, 100, source?.threshold ?? 40)),
      set: (pro, value) => {
        const raw = Number(value);
        if (!Number.isFinite(raw) || raw < 0 || raw > 100) {
          s.ctx.toast?.('阈值只能在 0–100 之间。');
          return pro;
        }
        return { ...pro, outfit: { ...outfitOf(pro), threshold: Math.round(raw) } };
      },
    });
    th.append(note('0 仅使用手绘选区。'));
    const thNum = th.querySelector('[data-f="outfit-threshold-num"]');
    if (thNum) thNum.addEventListener('change', () => {
      const raw = thNum.valueAsNumber;
      if (!Number.isFinite(raw) || raw < 0 || raw > 100) {
        s.ctx.toast?.('阈值只能在 0–100 之间，已调整到有效范围。');
      }
    }, true);

    const edge = detail(card, s, 'edge', '边缘过渡', true);
    slider(edge, s, { key: 'outfit-expand', label: '收放', min: -50, max: 50,
      get: pro => bound(outfitOf(pro).expand, -50, 50, source?.expand ?? 0),
      set: (pro, value) => ({ ...pro, outfit: { ...outfitOf(pro), expand: Math.round(bound(value, -50, 50, source?.expand ?? 0)) } }) });
    slider(edge, s, { key: 'outfit-feather', label: '羽化', min: 0, max: 100,
      get: pro => bound(outfitOf(pro).feather, 0, 100, source?.feather ?? 6),
      set: (pro, value) => ({ ...pro, outfit: { ...outfitOf(pro), feather: Math.round(bound(value, 0, 100, source?.feather ?? 6)) } }) });
  }

  function refTools(at, s, source, disabled) {
    const { detail, toggle } = U();
    const match = detail(at, s, 'match', '参考图匹配', true);
    toggle(match, 'outfit-match', '匹配色温与亮度', !!source?.matchLight, value => {
      if (!disabled) commitOutfit(s, value ? '开启换装光色匹配' : '关闭换装光色匹配', x => ({ ...x, matchLight: value }));
    }).disabled = disabled;
    const ref = detail(at, s, 'reference', '参考图', true);
    outfitReference(ref, s, { ...source, bgAsset: source?.bgAsset ?? outfitOf(current(s)).bgAsset }, disabled);
  }

  function outfitReference(at, s, m, disabled) {
    const { el, note, group, btn } = U();
    const asset = m.bgAsset;
    const host = el('div', 'x3-ref-host');
    at.append(host);
    const missing = asset && s.ctx.missingBackgrounds?.get(asset.id);
    if (asset) {
      const thumb = s.ctx.backgrounds?.get(asset.id)?.thumb;
      const info = el('div', 's3-bg-info');
      if (typeof thumb === 'string' && /^data:image\/(?:png|jpeg);base64,/i.test(thumb)) {
        const img = el('img');
        img.alt = '';
        img.src = thumb;
        info.append(img);
      }
      const cap = el('div');
      cap.append(el('strong', '', asset.name));
      if (asset.width && asset.height) cap.append(note(asset.width + ' × ' + asset.height));
      info.append(cap);
      host.append(info);
      if (!missing) host.append(btn('outfit-ref-replace', '替换参考图…', () => chooseReference(s, false), undefined, s.busy || readonly(s)));
    } else {
      host.append(note('尚未导入参考图。仅授权本地文件，不上传。'),
        btn('outfit-ref-import', '导入参考图…', () => chooseReference(s, false), undefined, s.busy || readonly(s)));
    }
    if (missing) {
      const alert = el('div', 'x3-ref-alert');
      alert.setAttribute('role', 'alert');
      alert.append(el('strong', '', '参考图不可用 · ' + asset.name),
        note(missing.reason || '文件已移动、缺失或内容发生变化。'),
        note('缺图会拦截导出。请重新定位或替换参考图。'));
      const fixes = group();
      fixes.append(
        btn('outfit-ref-relink', '重新定位参考图…', () => chooseReference(s, true), undefined, s.busy || readonly(s)),
        btn('outfit-ref-replace', '替换为新参考图…', () => chooseReference(s, false), undefined, s.busy || readonly(s)),
      );
      alert.append(fixes);
      host.append(alert);
    }
  }

  async function chooseReference(s, relink) {
    if (s.busy || readonly(s)) return;
    s.busy = true;
    s.local.refError = '';
    s.render();
    // 历史为唯一来源：从当前 pro.outfit 读取已有引用与笔划。
    const previous = outfitOf(current(s)).bgAsset;
    try {
      const fn = relink ? s.ctx.relinkBackground : s.ctx.importBackground;
      if (typeof fn !== 'function') throw Error('参考图导入需要工作台支持，请重试。');
      const asset = relink ? await fn(previous) : await fn();
      if (!s.alive || !s.ctx.isCurrent?.() || !asset || readonly(s)) return;
      const bgAsset = normalizeAssetRef(asset);
      if (relink && (!previous || bgAsset.id !== previous.id || bgAsset.sha256 !== previous.sha256))
        throw Error('所选图片与原参考图不一致。');
      // 展示缩略图保留完整 asset 在 ctx.backgrounds；持久化仅写白名单引用。
      s.ctx.backgrounds?.set(bgAsset.id, asset);
      s.ctx.missingBackgrounds?.delete(bgAsset.id);
      s.outfitDraft = null;
      const m = outfitOf(current(s));
      const enabled = !!(bgAsset && list(m.add).length > 0);
      commitOutfit(s, relink ? '重新定位换装参考图' : '导入换装参考图', x => ({ ...x, bgAsset, enabled }));
    } catch (e) {
      if (s.alive) s.local.refError = e.message || '参考图读取失败，请重试。';
    } finally {
      s.busy = false;
      if (s.alive) s.render();
    }
  }

  function outfitActions(at, s) {
    if (expandActive(s)) return;
    const { group, btn, note } = U();
    const m = outfitDraftFor(s);
    const row = group();
    row.classList.add('x3-actions');
    const asset = m.bgAsset;
    const missing = asset && s.ctx.missingBackgrounds?.get(asset.id);
    const strokes = list(m.add).length + list(m.sub).length;
    const ready = strokes > 0 && !!asset && !missing;
    const locked = readonly(s);
    if (missing) {
      row.append(note('参考图缺失，导出已拦截。先重新定位或替换参考图。', true));
      row.append(btn('outfit-preview', '预览', () => {}, false, true));
      row.append(btn('outfit-retry', '重试', () => {}, false, true));
    } else if (!ready) {
      row.append(note('缺少红笔圈选或参考图。画到至少 1 笔并导入参考图后自动以启用态保存；当前草稿保留在本地。'));
      row.append(btn('outfit-preview', '预览', () => {}, false, true));
    } else {
      row.append(btn('outfit-preview', '预览', () => s.ctx.toast?.('换装预览需原生出图支持；本批仅为选区辅助草稿。'), false, false));
    }
    row.append(btn('outfit-retry', '重试', () => s.ctx.toast?.('换装重试需原生出图支持；本批为选区辅助原型。'), false, true));
    row.append(btn('outfit-abandon', '放弃选区', () => abandonOutfit(s), false, locked));
    row.append(btn('outfit-undo', '撤销上一步', () => s.undo?.(), false, locked || !s.undo));
    at.append(row);
  }

  function toggleTool(s, id) {
    s.local.tool = s.local.tool === id ? '' : id;
    s.render();
  }

  function abandonOutfit(s) {
    if (readonly(s)) return;
    s.outfitDraft = null;
    // Vector 口径：放弃删键。参考图引用一并清除，下次启用需重新导入。
    commitOutfit(s, '放弃换装选区', () => ({
      enabled: false, add: [], sub: [], threshold: 40, expand: 0, feather: 6,
      matchLight: false, bgAsset: null,
    }));
    s.local.tool = '';
    if (s.alive) s.render();
  }

  /* ---------- 画布叠层 ---------- */
  /* ---------- 换装选区快照（历史为唯一来源） ----------
     每笔圈选与参考图导入均以 enabled:false 或启用态直接落库到 pro.outfit；
     outfitDraftFor 仅从当前历史深拷贝重建，绝不与旧本地草稿合并。 */
  function outfitDraftFor(s) {
    const m = outfitOf(current(s));
    return {
      ...m,
      add: cloneStrokes(m.add),
      sub: cloneStrokes(m.sub),
      bgAsset: m.bgAsset ? { ...m.bgAsset } : null,
    };
  }
  function outfitReady(m) {
    return list(m.add).length > 0 && !!m.bgAsset;
  }
  const cloneStrokes = input => list(input).map(st => ({ r: st?.r, pts: list(st?.pts).map(pt => [pt[0], pt[1]]) }));
  function commitOutfitDraft(s, label, draft = outfitDraftFor(s)) {
    const ready = outfitReady(draft);
    const payload = {
      ...draft,
      add: cloneStrokes(draft.add),
      sub: cloneStrokes(draft.sub),
      enabled: ready,
    };
    s.outfitDraft = null;
    commitOutfit(s, label, () => payload);
  }

  function paint(s) {
    const g = U().fitOverlay(s);
    if (!g) return;
    // 扩图叠层：预览态（trial）优先，否则读 pro。
    if (s.local.tab === 'expand') {
      const pro = s.trial || current(s);
      const m = expandOf(pro);
      if (!m.enabled) return;
      const norm = normDir(m.direction);
      const ratio = clampRatio(m.ratio);
      const w = g.canvas.width, h = g.canvas.height;
      const inset = Math.min(4, w / 48, h / 48);
      const grow = (size) => Math.max(0, (size - inset * 2) * (ratio - 1) / ratio + inset * 2);
      const rects = [];
      if (norm.includes('top')) rects.push([inset, inset, w - inset * 2, grow(h)]);
      if (norm.includes('bottom')) rects.push([inset, h - grow(h), w - inset * 2, grow(h)]);
      if (norm.includes('left')) rects.push([inset, inset, grow(w), h - inset * 2]);
      if (norm.includes('right')) rects.push([w - grow(w), inset, grow(w), h - inset * 2]);
      for (const [x, y, rw, rh] of rects) {
        g.save();
        if (m.fill === 'solid') {
          g.globalAlpha = .4;
          g.fillStyle = isHex(m.color) || '#ffffff';
        } else {
          g.globalAlpha = .16;
          g.fillStyle = '#9fb6ff';
        }
        g.fillRect(x, y, rw, rh);
        g.globalAlpha = 1;
        g.strokeStyle = '#9fb6ff';
        g.lineWidth = 1.5;
        g.setLineDash([6, 4]);
        g.strokeRect(x, y, rw, rh);
        g.restore();
      }
      return;
    }
    // 换装叠层：扩图启用时禁止在扩后画布上显示/落笔未换算坐标的选区笔迹。
    if (expandActive(s)) {
      U().toolActive(s, false);
      return;
    }
    const m = outfitOf(current(s));
    const hasData = list(m.add).length > 0 || list(m.sub).length > 0 || !!m.bgAsset;
    const activeTool = !!s.local.tool && !s.busy && !readonly(s);
    if (!m.enabled && !s.outfitDraft && !hasData && !activeTool) {
      U().toolActive(s, false);
      return;
    }
    // 高亮对齐文案「红笔圈选（加选）/ 绿笔减选」：add 红色、sub 绿色实线；
    // 未覆盖区以红色虚线提示手动补圈（对照 Vector 领口断块/衣物零碎漏选口径）。
    list(m.add).forEach(b => U().stroke(s, g, b, RED, .5));
    list(m.sub).forEach(b => U().stroke(s, g, b, GREEN, .55));
    if (list(m.sub).length) {
      g.save();
      g.globalAlpha = .35;
      g.strokeStyle = RED;
      g.lineWidth = 1.5;
      g.setLineDash([5, 4]);
      const w = g.canvas.width, h = g.canvas.height;
      g.strokeRect(w * .08, h * .08, w * .84, h * .84);
      g.restore();
    }
    if (s.draft) U().stroke(s, g, s.draft, s.local.tool === 'outfit-add' ? RED : GREEN, .8);
    U().toolActive(s, activeTool);
  }

  function brush(s) {
    const { pointer, pushPoint, localPoint, original } = U();
    pointer(s, {
      start: (_display, pt) => {
        const tool = s.local.tool;
        if (s.local.tab !== 'outfit' || expandActive(s) || !tool || !pt || s.busy || readonly(s)) return null;
        return { tool, r: s.local.brush / 1000, pts: [pt] };
      },
      move: (g, _display, pt) => {
        if (expandActive(s)) return;
        pushPoint(s, g.pts, pt, g.r);
        s.draft = g;
        s.draw();
      },
      finish: (g, e) => {
        s.draft = null;
        if (expandActive(s)) { s.draw(); return; }
        if (e.type === 'pointerup') {
          const pos = localPoint(s, e);
          if (pos) pushPoint(s, g.pts, original(s, pos), g.r);
        }
        const d = outfitDraftFor(s);
        if (d.add.length + d.sub.length >= MAX_STROKES) {
          s.ctx.toast?.('选区画笔已达到 ' + MAX_STROKES + ' 笔上限。');
          s.draw();
          return;
        }
        const key = g.tool === 'outfit-add' ? 'add' : 'sub';
        // 笔划深拷贝入新快照，避免绘制对象与已提交 pro 共享引用。
        d[key].push(cloneStrokes([{ r: g.r, pts: g.pts }])[0]);
        // 每笔圈选/擦除同步进 pro：齐备才 enabled:true，缺项以 enabled:false 保存。
        commitOutfitDraft(s, key === 'add' ? '换装加选' : '换装减选', d);
      },
      cancel: () => {
        s.draft = null;
        s.draw();
      },
    });
  }

  /* ---------- 渲染与生命周期 ---------- */
  function render(s) {
    const { el, titleAt, focusKey, restoreFocus, note } = U();
    const panel = s.ctx.panel;
    const top = panel.scrollTop, key = focusKey(panel);
    const root = el('div', 's3-panel x3-panel');
    titleAt(root, '扩图与换装');
    panel.replaceChildren(root);
    const p = s.ctx.p;
    if (!p || p.missing || p.pending) {
      root.append(note('照片预览可用后即可扩图或建立换装选区。'));
      const { group: g2, btn: b2 } = U();
      const placeholder = g2();
      placeholder.append(
        b2('expand-preview', '生成预览', () => {}, true, true),
        b2('expand-apply', '应用扩图', () => {}, true),
        b2('expand-abandon', '放弃', () => {}, true),
        b2('expand-undo', '撤销', () => {}, true),
      );
      root.append(placeholder);
      restoreFocus(panel, key, top);
      return;
    }
    s.draft = null;
    const tabs = group0(root);
    tabs.append(
      U().btn('expand-tab-expand', '扩图', () => { s.local.tab = 'expand'; s.local.tool = ''; s.local.note = ''; s.local.error = false; s.render(); }, s.local.tab === 'expand'),
      U().btn('outfit-tab', '换装选区', () => { s.local.tab = 'outfit'; s.local.tool = ''; s.local.note = ''; s.local.error = false; s.render(); }, s.local.tab === 'outfit'),
    );
    if (s.local.tab === 'expand') {
      expandBlock(root, s);
      expandActions(root, s);
    } else {
      if (expandActive(s)) s.local.tool = '';
      outfitBlock(root, s);
      outfitActions(root, s);
    }
    if (readonly(s)) {
      const warn = note('当前工程只读，可调整草稿，不能应用或修改参数。', true);
      warn.classList.add('x3-error');
      root.insertBefore(warn, root.firstChild);
      for (const c of root.querySelectorAll('input,button,select')) {
        if (!c.closest('.s3-tabs') && c.dataset.f !== 'outfit-goto-expand') c.disabled = true;
      }
    }
    if (s.local.note || s.local.refError) {
      const n = note(s.local.refError || s.local.note, true);
      if (s.local.error || s.local.refError) n.classList.add('x3-error');
      root.append(n);
    }
    restoreFocus(panel, key, top);
    setBackdrop(s);
    s.draw();
  }

  function group0(at) {
    const g = U().group();
    g.classList.add('s3-tabs');
    at.append(g);
    return g;
  }

  function setBackdrop(s) {
    const desired = s.local.tab === 'outfit' && outfitOf(current(s)).enabled ? s.local.backdrop : 'none';
    if (desired === s.backdropApplied) return;
    s.backdropApplied = desired;
    s.ctx.setBackdrop?.(desired);
  }

  function mount(ctx) {
    if (ctx.state?.pro?.localResult?.lockAsset) {
      leave();
      const {el,note}=U();
      ctx.panel.replaceChildren(el('h2','','扩图与换装选区'),
        note('这一步含持久保护区，暂不能扩图或编辑换装选区。可撤销到这一步之前，或在本地处理继续编辑。',true));
      return;
    }
    const previous = active;
    if (previous) {
      U().stop(previous);
      previous.outfitDraft = null;
      previous.trial = null;
      // 同一照片刷新挂载保留当前画笔工具（支持连续多笔圈选）；切换照片时清空。
      if (previous.ctx.p !== ctx.p && previous.local) {
        previous.local.tool = '';
      }
    }
    const p = ctx.p;
    const s = active = {
      ctx, alive: true, base: ctx.state?.pro || {}, local: p ? remember(p) : null,
      backdropApplied: previous?.ctx?.p === p ? previous.backdropApplied : 'none',
    };
    s.pro = s.base;
    s.trial = null;
    // 历史是已提交笔划与参考图的唯一来源；无论同图还是换图都不继承旧实例草稿。
    s.outfitDraft = null;
    s.render = () => render(s);
    s.draw = () => paint(s);
    s.undo = ctx.undo || null;
    if (p && !p.missing && !p.pending) {
      s.overlay = U().makeOverlay(s);
      brush(s);
      U().bindKeys(s, () => { s.local.tool = ''; s.render(); });
      requestAnalysisIfNeeded(s);
    }
    s.render();
  }

  function leave() {
    if (!active) return;
    const prev = active;
    active = null;
    prev.outfitDraft = null;
    prev.trial = null;
    U().stop(prev);
    if (prev.local) prev.local.tool = '';
    prev.ctx.setBackdrop?.('none');
    prev.ctx.dirty?.();
  }

  function painted() { active?.draw(); }

  window.ExtendUI = Object.freeze({ mount, leave, painted });
})();
