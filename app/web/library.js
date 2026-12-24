/* 影简 · 滤镜库管理与 .cube 3D LUT 互通 */
'use strict';
(() => {
  const YJ = window.YJ;
  const CTRL = /[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]/g;
  const prefix = (s, max) => [...String(s)].slice(0, max).join('');
  const clean = (s, max = 120) => prefix(String(s ?? '').replace(CTRL, '').replace(/\s+/g, ' ').trim(), max);
  const cleanName = s => clean(s, 64).replace(/[\\/:*?"<>|]/g, '').trim();
  const baseName = p => String(p ?? '').split(/[\\/]/).pop();

  const IDS = YJ?.ids ? Array.from(YJ.ids).map(Number) : [0, 1, 2, 5, 6, 7, 8, 9];
  const NAMES = YJ?.names ? Array.from(YJ.names).map(String) : ['亮度', '色温', '饱和度', '', '', '对比度', '高光', '阴影', '色调', '曝光'];

  const clampV = v => {
    const out = Array(10).fill(0);
    IDS.forEach(i => {
      const x = Math.round(Number(v?.[i]));
      out[i] = Number.isFinite(x) ? Math.max(-100, Math.min(100, x)) : 0;
    });
    return out;
  };

  const summarize = v => {
    const parts = IDS.filter(i => v[i] !== 0).map(i => `${NAMES[i]} ${v[i] > 0 ? '+' : ''}${v[i]}`);
    return parts.length ? parts.slice(0, 4).join(' · ') + (parts.length > 4 ? ' …' : '') : '默认零值';
  };

  function sampleTrilinear(values, size, r, g, b) {
    const maxI = size - 1;
    const rx = Math.max(0, Math.min(1, r)) * maxI;
    const gx = Math.max(0, Math.min(1, g)) * maxI;
    const bx = Math.max(0, Math.min(1, b)) * maxI;
    const r0 = Math.floor(rx), r1 = Math.min(maxI, r0 + 1), fr = rx - r0;
    const g0 = Math.floor(gx), g1 = Math.min(maxI, g0 + 1), fg = gx - g0;
    const b0 = Math.floor(bx), b1 = Math.min(maxI, b0 + 1), fb = bx - b0;
    const at = (ri, gi, bi) => ((bi * size + gi) * size + ri) * 3;
    const c000 = at(r0, g0, b0), c100 = at(r1, g0, b0);
    const c010 = at(r0, g1, b0), c110 = at(r1, g1, b0);
    const c001 = at(r0, g0, b1), c101 = at(r1, g0, b1);
    const c011 = at(r0, g1, b1), c111 = at(r1, g1, b1);
    const out = [0, 0, 0];
    for (let k = 0; k < 3; k++) {
      const c00 = values[c000 + k] * (1 - fr) + values[c100 + k] * fr;
      const c10 = values[c010 + k] * (1 - fr) + values[c110 + k] * fr;
      const c01 = values[c001 + k] * (1 - fr) + values[c101 + k] * fr;
      const c11 = values[c011 + k] * (1 - fr) + values[c111 + k] * fr;
      const c0 = c00 * (1 - fg) + c10 * fg;
      const c1 = c01 * (1 - fg) + c11 * fg;
      out[k] = Math.max(0, Math.min(1, c0 * (1 - fb) + c1 * fb));
    }
    return out;
  }

  function parseCube(text) {
    if (typeof text !== 'string' || !text.trim() || text.includes('\0') || new TextEncoder().encode(text).length > 16 * 1024 * 1024) {
      throw new Error('色表文件为空或包含非法字符。');
    }
    let size = null;
    let domainMin = null;
    let domainMax = null;
    let hasTitle = false;
    const numeric = /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/;
    const values = [];
    const lines = text.split(/\r?\n/);

    for (let idx = 0; idx < lines.length; idx++) {
      const stripped = lines[idx].split('#')[0].trim();
      if (!stripped) continue;
      const tokens = stripped.split(/\s+/);
      const head = tokens[0];

      if (head === 'TITLE') {
        if (hasTitle || values.length || !/^TITLE\s+"[^"]*"\s*$/.test(stripped)) throw Error('色表标题格式无效。');
        hasTitle = true;
        continue;
      }
      if (head === 'LUT_1D_SIZE') {
        throw new Error('暂不支持 1D .cube 色表，请选择 3D 色表。');
      }
      if (head === 'LUT_3D_SIZE') {
        if (size !== null || values.length) throw new Error('色表重复声明了 LUT_3D_SIZE。');
        if (tokens.length !== 2 || !/^\d+$/.test(tokens[1])) throw new Error('LUT_3D_SIZE 维度格式无效。');
        const n = Number(tokens[1]);
        if (!Number.isInteger(n) || n < 2 || n > 65) throw new Error('3D 色表维度仅支持 2 到 65。');
        size = n;
        continue;
      }
      if (head === 'DOMAIN_MIN' || head === 'DOMAIN_MAX') {
        if (values.length || tokens.length !== 4 || !tokens.slice(1).every(x => numeric.test(x))) throw new Error(`${head} 须包含 3 个数值。`);
        const vec = tokens.slice(1).map(Number);
        if (!vec.every(Number.isFinite)) throw new Error(`${head} 包含非法数值。`);
        if (head === 'DOMAIN_MIN') {
          if (domainMin !== null) throw new Error('重复声明了 DOMAIN_MIN。');
          domainMin = vec;
        } else {
          if (domainMax !== null) throw new Error('重复声明了 DOMAIN_MAX。');
          domainMax = vec;
        }
        continue;
      }
      if (!size || values.length >= 3 * size ** 3 || tokens.length !== 3 || !tokens.every(x => numeric.test(x))) {
        throw new Error(`第 ${idx + 1} 行格式无效，每行须为 3 个 RGB 数值。`);
      }
      const r = Number(tokens[0]), g = Number(tokens[1]), b = Number(tokens[2]);
      if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) {
        throw new Error(`第 ${idx + 1} 行包含非有限数值。`);
      }
      if (r < 0 || r > 1 || g < 0 || g > 1 || b < 0 || b > 1) {
        throw new Error(`第 ${idx + 1} 行数值超出 0 到 1 范围。`);
      }
      values.push(r, g, b);
    }

    if (size === null) throw new Error('色表缺少 LUT_3D_SIZE 声明。');
    const expected = size * size * size * 3;
    if (values.length !== expected) {
      throw new Error(`色表条目数量与 ${size}³ 不匹配（需要 ${size * size * size} 行，实际 ${values.length / 3} 行）。`);
    }

    const dMin = domainMin || [0, 0, 0];
    const dMax = domainMax || [1, 1, 1];
    for (let c = 0; c < 3; c++) {
      if (!(dMin[c] < dMax[c]) || !Number.isFinite(dMax[c] - dMin[c])) throw new Error('色表 DOMAIN_MIN 必须严格小于 DOMAIN_MAX。');
    }

    const customDomain = dMin.some((v, c) => v !== 0) || dMax.some((v, c) => v !== 1);
    if (!customDomain) {
      return { size, values };
    }
    // Remap custom input domain onto [0, 1] cube so native 0..1 trilinear LUT matches accurately.
    const outSize = Math.min(65, Math.max(size, 41));
    const remapped = [];
    const denom = outSize - 1;
    for (let bi = 0; bi < outSize; bi++) {
      const nb = bi / denom;
      const ub = (nb - dMin[2]) / (dMax[2] - dMin[2]);
      for (let gi = 0; gi < outSize; gi++) {
        const ng = gi / denom;
        const ug = (ng - dMin[1]) / (dMax[1] - dMin[1]);
        for (let ri = 0; ri < outSize; ri++) {
          const nr = ri / denom;
          const ur = (nr - dMin[0]) / (dMax[0] - dMin[0]);
          const rgb = sampleTrilinear(values, size, ur, ug, ub);
          remapped.push(rgb[0], rgb[1], rgb[2]);
        }
      }
    }
    return { size: outSize, values: remapped };
  }

  let dialogEl = null;
  let activeCtx = null;
  let state = { tab: 'all', query: '', busy: false, editIdx: null, deleteIdx: null, cubeSize: 33 };

  function ensureDialog() {
    if (dialogEl) return dialogEl;
    dialogEl = document.createElement('dialog');
    dialogEl.id = 'libDlg';
    dialogEl.className = 'lib-dlg';
    dialogEl.setAttribute('aria-labelledby', 'libTitle');
    dialogEl.addEventListener('cancel', e => {
      if (state.busy) e.preventDefault();
    });
    document.body.appendChild(dialogEl);
    return dialogEl;
  }

  function builtinLooks() {
    return Object.entries(YJ?.looks || {}).map(([name, v]) => ({
      name: clean(name, 64), v: clampV(v), builtin: true, mineIndex: -1,
    }));
  }

  function allItems(ctx) {
    const builtins = builtinLooks();
    const mine = (ctx.lib || []).map((item, idx) => ({...item,builtin:false,mineIndex:idx}));
    const pro = (window.YJPresets || []).map(({category,purpose,look}) => ({
      ...YJ.color.unpack(look),category,purpose,builtin:true,mineIndex:-1,
    }));
    return [...pro,...builtins,...mine];
  }

  function isFav(ctx, name) {
    return Array.isArray(ctx.meta?.favorites) && ctx.meta.favorites.includes(name);
  }

  function toggleFav(ctx, name) {
    if (!ctx.meta) return;
    const favs = Array.isArray(ctx.meta.favorites) ? ctx.meta.favorites : [];
    const idx = favs.indexOf(name);
    if (idx >= 0) favs.splice(idx, 1);
    else favs.unshift(name);
    ctx.meta.favorites = favs.slice(0, 100);
    ctx.dirty?.();
    render();
  }

  function filteredItems(ctx) {
    const items = allItems(ctx);
    const byName = new Map();
    items.forEach(item => { if (!byName.has(item.name)) byName.set(item.name, item); });
    const q = state.query.trim().toLowerCase();
    let list;
    if (state.tab === 'builtin') list = items.filter(x => x.builtin);
    else if (['人像','风景','夜景','胶片','黑白'].includes(state.tab)) list = items.filter(x => x.category === state.tab);
    else if (state.tab === 'mine') list = items.filter(x => !x.builtin);
    else if (state.tab === 'favorites') list = items.filter(x => isFav(ctx, x.name));
    else if (state.tab === 'recent') {
      const rec = Array.isArray(ctx.meta?.recent) ? ctx.meta.recent : [];
      list = rec.map(n => byName.get(n)).filter(Boolean);
    } else {
      list = items;
    }
    if (q) list = list.filter(x => [x.name,x.category,x.purpose].some(value => value?.toLowerCase().includes(q)));
    return list;
  }

  function existingNames(ctx, excludeMineIndex = -1) {
    const set = new Set(allItems({...ctx,lib:[]}).map(x => x.name));
    (ctx.lib || []).forEach((x, idx) => {
      if (idx !== excludeMineIndex) set.add(x.name);
    });
    return set;
  }

  async function persistLib(ctx, nextLib, onSuccess) {
    if (state.busy) return;
    const prevLib = ctx.lib;
    state.busy = true;
    render();
    try {
      const current = await YJ.load();
      const sameValue = YJ.color.sameValue;
      if (!sameValue || !sameValue(current.map(YJ.color.pack), prevLib.map(YJ.color.pack)))
        throw Error('配方库已变化，请关闭后重新读取。');
      const payload = nextLib.map(YJ.color.pack);
      const saved = await YJ.call('saveLooks', {looks:payload});
      if (saved?.ok === false) throw Error(saved.message || '配方库未保存。');
      ctx.lib = nextLib;
      ctx.setLib?.(nextLib);
      onSuccess?.();
    } catch (e) {
      ctx.lib = prevLib;
      ctx.setLib?.(prevLib);
      ctx.toast?.('保存滤镜库失败，已保留原配方：' + clean(e?.message || e, 120));
    } finally {
      state.busy = false;
      render();
    }
  }

  async function doRename(ctx, idx, rawNewName) {
    const current = (ctx.lib || [])[idx];
    if (!current) { state.editIdx = null; render(); return; }
    const oldName = current.name;
    let nextName;
    try { nextName = YJ.color.cleanName(rawNewName); } catch (e) { ctx.toast?.(e.message); return; }
    if (!nextName) { ctx.toast?.('请输入有效的滤镜名称。'); return; }
    if (nextName === oldName) { state.editIdx = null; render(); return; }
    if (existingNames(ctx, idx).has(nextName)) {
      ctx.toast?.(`已存在同名滤镜「${nextName}」，请换一个名称。`);
      return;
    }
    const nextLib = ctx.lib.map((item, i) => i === idx ? {...item,name:nextName} : item);
    await persistLib(ctx, nextLib, () => {
      if (ctx.meta) {
        if (Array.isArray(ctx.meta.favorites)) {
          ctx.meta.favorites = ctx.meta.favorites.map(n => n === oldName ? nextName : n);
        }
        if (Array.isArray(ctx.meta.recent)) {
          ctx.meta.recent = ctx.meta.recent.map(n => n === oldName ? nextName : n);
        }
        ctx.dirty?.();
      }
      state.editIdx = null;
      ctx.toast?.(`已重命名为「${nextName}」`);
    });
  }

  async function doDuplicate(ctx, idx) {
    const src = (ctx.lib || [])[idx];
    if (!src) return;
    const used = existingNames(ctx);
    const stem = cleanName(src.name) || '配方';
    const duplicateName = suffix => `${prefix(stem, 64 - [...suffix].length)}${suffix}`;
    let candidate = duplicateName(' 副本');
    let n = 2;
    while (used.has(candidate) && n < 100) {
      candidate = duplicateName(` 副本${n}`);
      n++;
    }
    if (used.has(candidate)) { ctx.toast?.('副本数量过多，请先清理重名配方。'); return; }
    const nextLib = [{...src,name:candidate}, ...ctx.lib];
    await persistLib(ctx, nextLib, () => {
      ctx.toast?.(`已复制为「${candidate}」`);
    });
  }

  async function doDelete(ctx, idx) {
    const target = (ctx.lib || [])[idx];
    if (!target) { state.deleteIdx = null; render(); return; }
    const targetName = target.name;
    const nextLib = ctx.lib.filter((_, i) => i !== idx);
    await persistLib(ctx, nextLib, () => {
      if (ctx.meta && !nextLib.some(x => x.name === targetName)) {
        if (Array.isArray(ctx.meta.favorites)) ctx.meta.favorites = ctx.meta.favorites.filter(n => n !== targetName);
        if (Array.isArray(ctx.meta.recent)) ctx.meta.recent = ctx.meta.recent.filter(n => n !== targetName);
        ctx.dirty?.();
      }
      state.deleteIdx = null;
      ctx.toast?.(`已删除配方「${targetName}」`);
    });
  }

  const dlgClose = () => { if (dialogEl?.open) dialogEl.close(); };
  async function doImportCube(ctx) {
    if (state.busy || !ctx.state) return;
    state.busy = true;
    render();
    try {
      const res = await YJ.call('importCube', {});
      if (res?.cancelled) { ctx.toast?.('已取消导入 .cube 色表'); return; }
      const parsed = parseCube(res?.text);
      const lut = { size: parsed.size, values: parsed.values };
      dlgClose();
      ctx.apply?.(YJ.color.unpack({format:'YJ-color-2',name:'导入色表',params:{lut}}));
    } catch (e) {
      ctx.toast?.('导入 .cube 失败，当前画面未改动：' + clean(e?.message || e, 160));
    } finally {
      state.busy = false;
      render();
    }
  }

  async function doExportCube(ctx) {
    if (state.busy || !ctx.state) return;
    state.busy = true;
    render();
    try {
      const made = await YJ.call('makeCube', {
        v: clampV(ctx.state.v),
        pro: ctx.state.pro || {},
        size: state.cubeSize,
      });
      if (!made?.text) throw new Error('未能生成 .cube 色表内容。');
      const saved = await YJ.call('exportCube', { text: made.text });
      if (saved?.cancelled) { ctx.toast?.('已取消导出 .cube 色表'); return; }
      ctx.toast?.(`已导出 ${state.cubeSize}³ 色表：${baseName(saved?.path || '影简色表.cube')}`);
    } catch (e) {
      ctx.toast?.('导出 .cube 失败：' + clean(e?.message || e, 160));
    } finally {
      state.busy = false;
      render();
    }
  }

  function el(tag, attrs = {}, children = []) {
    const node = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs)) {
      if (v == null || v === false) continue;
      if (k === 'class') node.className = v;
      else if (k === 'text') node.textContent = v;
      else if (k.startsWith('on') && typeof v === 'function') node.addEventListener(k.slice(2), v);
      else if (k === 'disabled') node.disabled = !!v;
      else if (k === 'value') node.value = v;
      else node.setAttribute(k, String(v));
    }
    for (const child of Array.isArray(children) ? children : [children]) {
      if (child != null && child !== false) {
        node.appendChild(typeof child === 'string' ? document.createTextNode(child) : child);
      }
    }
    return node;
  }

  function render() {
    const dlg = ensureDialog();
    const ctx = activeCtx;
    if (!ctx) return;

    const hasPhoto = !!ctx.state;
    const activeLut = ctx.state?.pro?.lut || null;

    const tabs = [
      ['all', '全部'],
      ['builtin', '内置'],
      ...['人像','风景','夜景','胶片','黑白'].map(name => [name,name]),
      ['mine', `我的 (${(ctx.lib || []).length})`],
      ['favorites', `收藏 (${(ctx.meta?.favorites || []).length})`],
      ['recent', '最近使用'],
    ];

    const searchInput = el('input', {
      type: 'search',
      class: 'lib-search',
      placeholder: '搜索滤镜名称…',
      'aria-label': '搜索滤镜名称',
      value: state.query,
      disabled: state.busy,
      oninput: e => { state.query = e.target.value; renderListOnly(); },
    });

    const listContainer = el('div', { class: 'lib-list', id: 'libList' });

    function renderListOnly() {
      listContainer.replaceChildren();
      const rows = filteredItems(ctx);
      if (!rows.length) {
        listContainer.appendChild(el('p', { class: 'lib-empty', text: state.query ? '没有匹配的滤镜。' : '当前分类暂无滤镜。' }));
        return;
      }
      rows.forEach(item => {
        const fav = isFav(ctx, item.name);
        const card = el('div', { class: 'lib-card' });

        if (!item.builtin && state.editIdx === item.mineIndex) {
          const inp = el('input', {
            type: 'text', class: 'lib-rename-input', value: item.name,
            'aria-label': '新滤镜名称',
            onkeydown: e => {
              if (e.key === 'Enter') { e.preventDefault(); doRename(ctx, item.mineIndex, inp.value); }
              if (e.key === 'Escape') { e.preventDefault(); state.editIdx = null; render(); }
            },
          });
          card.appendChild(el('div', { class: 'lib-inline-form' }, [
            inp,
            el('button', { type: 'button', class: 'small main', text: '确定', disabled: state.busy, onclick: () => doRename(ctx, item.mineIndex, inp.value) }),
            el('button', { type: 'button', class: 'small', text: '取消', disabled: state.busy, onclick: () => { state.editIdx = null; render(); } }),
          ]));
        } else if (!item.builtin && state.deleteIdx === item.mineIndex) {
          card.appendChild(el('div', { class: 'lib-inline-form lib-confirm' }, [
            el('span', { text: `确认删除配方「${item.name}」？此操作不可撤销。` }),
            el('button', { type: 'button', class: 'small lib-danger', text: '确认删除', disabled: state.busy, onclick: () => doDelete(ctx, item.mineIndex) }),
            el('button', { type: 'button', class: 'small', text: '取消', disabled: state.busy, onclick: () => { state.deleteIdx = null; render(); } }),
          ]));
        } else {
          const top = el('div', { class: 'lib-card-main' }, [
            el('div', { class: 'lib-card-info' }, [
              el('div', { class: 'lib-card-title' }, [
                el('span', { class: 'lib-name', text: item.name }),
                el('span', { class: `lib-tag${item.builtin ? ' builtin' : ''}`, text: item.category || (item.builtin ? '基础' : '我的') }),
              ]),
              el('div', { class: 'lib-sum', text: item.purpose || (item.record ? Object.keys(item.record.params).map(k => labels[k]).join(' · ') : summarize(item.v)) }),
            ]),
            el('div', { class: 'lib-card-acts' }, [
              el('button', {
                type: 'button',
                class: `small ghost lib-star${fav ? ' on' : ''}`,
                title: fav ? '取消收藏' : '收藏',
                'aria-label': fav ? `取消收藏 ${item.name}` : `收藏 ${item.name}`,
                'aria-pressed': String(fav),
                disabled: state.busy,
                text: fav ? '★' : '☆',
                onclick: () => toggleFav(ctx, item.name),
              }),
              el('button', {
                type: 'button',
                class: 'small main',
                text: '预览',
                disabled: state.busy || !hasPhoto,
                onclick: () => {
                  dlg.close();
                  ctx.apply?.(item);
                },
              }),
              ...(!item.builtin ? [
                el('button', {type:'button',class:'small',text:'导出…',disabled:state.busy,onclick:()=>ctx.exportLook?.(item.mineIndex)}),
                el('button', { type: 'button', class: 'small', text: '重命名', disabled: state.busy, onclick: () => { state.deleteIdx = null; state.editIdx = item.mineIndex; render(); } }),
                el('button', { type: 'button', class: 'small', text: '复制', disabled: state.busy, onclick: () => doDuplicate(ctx, item.mineIndex) }),
                el('button', { type: 'button', class: 'small ghost', text: '删除', disabled: state.busy, onclick: () => { state.editIdx = null; state.deleteIdx = item.mineIndex; render(); } }),
              ] : []),
            ]),
          ]);
          card.appendChild(top);
        }
        listContainer.appendChild(card);
      });
    }

    renderListOnly();

    const sizeSel = el('select', {
      'aria-label': '导出 LUT 网格尺寸',
      disabled: state.busy || !hasPhoto,
      onchange: e => { state.cubeSize = Number(e.target.value) || 33; },
    }, [
      el('option', { value: '17', text: '17³（轻量兼容）', ...(state.cubeSize === 17 ? { selected: 'selected' } : {}) }),
      el('option', { value: '33', text: '33³（标准精度）', ...(state.cubeSize === 33 ? { selected: 'selected' } : {}) }),
    ]);

    const lutBox = el('section', { class: 'lib-lut' }, [
      el('div', { class: 'lib-lut-head' }, [
        el('div', {}, [
          el('h3', { text: '3D LUT（.cube 互通）' }),
          el('p', {
            class: 'lib-lut-status',
            text: !hasPhoto ? '请先打开照片再导入或导出 .cube 色表。'
              : activeLut ? `当前照片已加载 ${activeLut.size}³ 3D LUT` : '当前照片未加载 3D LUT',
          }),
        ]),
        el('div', { class: 'lib-lut-btns' }, [
          el('button', { type: 'button', class: 'small main', text: '导入 .cube…', disabled: state.busy || !hasPhoto, onclick: () => doImportCube(ctx) }),
          ...(activeLut ? [el('button', {
            type: 'button', class: 'small', text: '移除 LUT', disabled: state.busy || !hasPhoto,
            onclick: () => {
              ctx.applyLUT?.(null);
              if (ctx.state?.pro) {
                const nextPro = { ...ctx.state.pro };
                delete nextPro.lut;
                ctx.state = { ...ctx.state, pro: nextPro };
              }
              ctx.toast?.('已移除当前照片的 3D LUT');
              render();
            },
          })] : []),
          sizeSel,
          el('button', { type: 'button', class: 'small', text: '导出 .cube…', disabled: state.busy || !hasPhoto, onclick: () => doExportCube(ctx) }),
        ]),
      ]),
      el('div', { class: 'lib-lut-note' }, [
        el('b', { text: '导出范围说明：' }),
        '仅保留全局点色变换（基础八项、白场、黑场、自然饱和度、总/RGB 曲线、HSL 八色段与当前 3D LUT）。',
        '纹理、清晰度、锐化、降噪、去雾、胶片颗粒、暗角、裁剪、旋转、翻转、透视及局部磨皮等空间处理无法写入 .cube，导出时将自动忽略。',
      ]),
    ]);

    const inner = el('div', { class: 'lib-inner' }, [
      el('div', { class: 'lib-head' }, [
        el('h2', { id: 'libTitle', text: '滤镜库与 3D LUT' }),
        el('span', { class: 'sp' }),
        el('button', { type: 'button', class: 'small', text: '关闭', disabled: state.busy, onclick: () => dlg.close() }),
      ]),
      el('div', { class: 'lib-bar' }, [
        el('div', { class: 'lib-tabs', role: 'tablist' }, tabs.map(([id, label]) =>
          el('button', {
            type: 'button',
            role: 'tab',
            class: `small${state.tab === id ? ' on' : ''}`,
            'aria-selected': String(state.tab === id),
            disabled: state.busy,
            text: label,
            onclick: () => { state.tab = id; state.editIdx = null; state.deleteIdx = null; render(); },
          })
        )),
        searchInput,
      ]),
      el('div', {class:'lib-bar'}, [
        el('button',{type:'button',text:'本地素材中心…',disabled:state.busy,onclick:()=>{dlg.close();ctx.openAssets?.();}}),
        el('button',{type:'button',text:'导入配方…',disabled:state.busy,onclick:()=>{dlg.close();ctx.importLook?.();}}),
        el('button',{type:'button',text:'保存当前配方…',disabled:state.busy || !hasPhoto,onclick:()=>{dlg.close();ctx.saveLook?.();}}),
      ]),
      listContainer,
      lutBox,
    ]);

    dlg.replaceChildren(inner);
  }

  function open(ctx) {
    activeCtx = ctx || {};
    state = { tab: 'all', query: '', busy: false, editIdx: null, deleteIdx: null, cubeSize: 33 };
    const dlg = ensureDialog();
    render();
    if (!dlg.open) dlg.showModal();
  }

  const labels = {basic:'基础光色',tone:'专业光色',curves:'曲线',hsl:'HSL',detail:'细节质感',lut:'3D LUT'};
  window.Library = {open,parseCube,labels};
})();
