/* 影简 · 生成式修图。预览只驻留面板，确认应用才交给宿主历史。 */
(() => {
  'use strict';
  const TASKS = {
    outpaint: '生成式扩图',
    generativeRemove: '选区消除',
    changeClothes: '参考图换装',
    backgroundGen: '背景生成',
  };
  const IMAGE_KINDS = new Set(['agnesImage', 'openaiImage', 'geminiImage']);
  const zero = () => Array(10).fill(0);
  const copy = value => value == null ? value : JSON.parse(JSON.stringify(value));
  const text = value => String(value ?? '').replace(/[\u0000-\u001f\u007f-\u009f]/g, '').trim().slice(0, 240);
  const uuid = () => crypto.randomUUID();
  const el = (tag, cls, value) => {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (value !== undefined) node.textContent = value;
    return node;
  };
  const button = (label, action, disabled = false, primary = false) => {
    const node = el('button', primary ? 'main small' : 'small', label);
    node.type = 'button'; node.disabled = disabled;
    node.addEventListener('click', event => { if (!node.disabled) action(event); });
    return node;
  };
  const note = (value, warn = false) => el('p', 'ai-gen-note' + (warn ? ' ai-gen-warn' : ''), value);
  const safeRect = rect => {
    if (!Array.isArray(rect) || rect.length !== 4) return null;
    const n = rect.map(Number);
    if (!n.every(Number.isFinite) || n[2] <= 0 || n[3] <= 0 || n[0] < 0 || n[1] < 0 || n[0] + n[2] > 1 || n[1] + n[3] > 1) return null;
    return n;
  };
  const selection = rect => rect ? {rects: [rect], strokes: []} : {};
  const currentSelection = state => state.selection?.rects?.[0] || null;
  const isImageProfile = profile => IMAGE_KINDS.has(profile?.kind);
  let activeMount = null;

  function mount(ctx) {
    activeMount?.leave?.();
    let alive = true;
    let run = null;
    let preview = null;
    let reference = null;
    let task = 'outpaint';
    let selectionRect = null;
    let protectionRect = null;
    let selectionMode = 'selection';
    let message = '';
    let state = {
      text: '', margins: [0, 20, 0, 0], selection: {}, protection: {}, referenceId: null,
      confirm8bit: false,
    };
    const baseIdx = Number.isInteger(ctx.baseIdx) ? ctx.baseIdx : ctx.p?.idx || 0;
    const epoch = ctx.projectEpoch;
    const photoId = ctx.p?.id;
    const mountedHistory = ctx.history;
    const current = () => alive && ctx.isCurrent?.() && ctx.p?.id === photoId && ctx.p?.idx === baseIdx && ctx.history === mountedHistory && ctx.projectEpoch === epoch;
    const imagePro = ctx.state?.pro?.generated ? copy(ctx.state.pro) : undefined;

    function profileFor(config) {
      const id = config?.imageRouting?.[task];
      return (config?.profiles || []).find(p => p.id === id && isImageProfile(p) &&
        (!Array.isArray(p.capabilities) || p.capabilities.includes(task)));
    }

    function buildInput() {
      const input = {
        task, text: text(state.text), margins: state.margins.slice(),
        selection: copy(state.selection), protection: copy(state.protection),
        referenceId: state.referenceId || null,
      };
      return input;
    }

    function setSelection(kind, rect) {
      const value = safeRect(rect);
      if (kind === 'protection') { protectionRect = value; state.protection = selection(value); }
      else { selectionRect = value; state.selection = selection(value); }
      message = value ? '选区已更新。' : '选区已清除。';
      render(); drawOverlay();
    }

    function overlay() {
      const photo = ctx.photoEl;
      if (!photo) return null;
      let svg = photo.querySelector('.ai-gen-overlay');
      if (svg) return svg;
      svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      svg.classList.add('ai-gen-overlay'); svg.setAttribute('aria-label', '生成式编辑选区');
      svg.hidden = true;
      photo.append(svg);
      let drag = null;
      const point = event => {
        const box = svg.getBoundingClientRect();
        return [Math.max(0, Math.min(1, (event.clientX - box.left) / Math.max(1, box.width))), Math.max(0, Math.min(1, (event.clientY - box.top) / Math.max(1, box.height)))];
      };
      svg.addEventListener('pointerdown', event => {
        if (run || task === 'outpaint') return;
        svg.setPointerCapture?.(event.pointerId);
        const [x, y] = point(event); drag = {x, y};
      });
      svg.addEventListener('pointermove', event => {
        if (!drag) return;
        const [x, y] = point(event);
        const r = [Math.min(drag.x, x), Math.min(drag.y, y), Math.abs(x - drag.x), Math.abs(y - drag.y)];
        drawOverlay(r);
      });
      svg.addEventListener('pointerup', event => {
        if (!drag) return;
        const [x, y] = point(event); const r = [Math.min(drag.x, x), Math.min(drag.y, y), Math.abs(x - drag.x), Math.abs(y - drag.y)];
        drag = null; setSelection(selectionMode, r);
      });
      return svg;
    }

    function drawOverlay(temporary = null) {
      const svg = overlay();
      if (!svg) return;
      const useSelection = temporary || selectionRect;
      const active = task !== 'outpaint' && !!(useSelection || protectionRect);
      svg.hidden = !active;
      svg.replaceChildren();
      const add = (rect, cls) => {
        if (!rect) return;
        const r = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
        r.setAttribute('x', rect[0] * 100 + '%'); r.setAttribute('y', rect[1] * 100 + '%');
        r.setAttribute('width', rect[2] * 100 + '%'); r.setAttribute('height', rect[3] * 100 + '%');
        if (cls) r.classList.add(cls); svg.append(r);
      };
      add(useSelection, '');
      add(protectionRect, 'protect');
    }

    async function loadConfig() {
      try { return await window.AICenter.op('aiGetConfig', {}); }
      catch { return null; }
    }

    async function chooseReference() {
      if (!current() || run) return;
      const referenceTask = task;
      releaseReference();
      const request = {photoId, baseIdx, projectEpoch: epoch};
      const result = await window.AICenter.op('aiPickImageReference', request);
      if (!current() || task !== referenceTask) {
        if (result?.referenceId) void window.AICenter.op('aiClearImageReference', {referenceId: result.referenceId});
        return;
      }
      if (result?.ok) {
        reference = result;
        state.referenceId = result.referenceId;
        message = '参考图已选择，仅在本次生成请求中使用。';
      } else message = result?.message || '参考图未能使用。';
      render();
    }

    async function clearReference() {
      const id = state.referenceId;
      state.referenceId = null; reference = null;
      if (id) await window.AICenter.op('aiClearImageReference', {referenceId: id});
      if (current()) { message = '已清除参考图。'; render(); }
    }

    function releaseReference() {
      const id = state.referenceId;
      state.referenceId = null;
      reference = null;
      if (id) void window.AICenter.op('aiClearImageReference', {referenceId: id});
    }

    function cancel(reason = '已取消生成。') {
      releasePreview();
      message = reason; render(); drawOverlay();
    }

    function releasePreview() {
      const id = run?.requestId || preview?.requestId;
      run = null;
      preview = null;
      state.confirm8bit = false;
      if (id) void window.AICenter.op('aiCancelRequest', {requestId: id});
    }

    async function generate() {
      if (!current() || run || preview) return;
      const confirm8bit = !!state.confirm8bit;
      state.confirm8bit = false;
      if (ctx.p?.meta?.highPrecision && !confirm8bit) {
        message = '高位照片必须明确确认本次生成使用 8 位 sRGB 副本。';
        render();
        return;
      }
      const submission = {requestId: null};
      run = submission;
      message = '正在读取生成配置…';
      render();
      try {
        const config = await loadConfig();
        if (run !== submission || !current()) return;
        const profile = profileFor(config);
        if (!config?.ok || config.offline) { message = '当前离线，生成式操作不可用。请使用扩图中的镜像/纯色等本机工具（标记为 local-non-generative）。'; return; }
        if (!profile) { message = '此任务没有配置图像档案，请先在 AI 接入中心设置图像路由。'; return; }
        if (profile.local === false && !profile.hasSecret) { message = '该图像档案缺少密钥，未构造图像请求。'; return; }
        if (task !== 'outpaint' && task !== 'backgroundGen' && !selectionRect) { message = '请先在画布上圈选编辑区域。'; return; }
        if (task === 'changeClothes' && !state.referenceId) { message = '换装需要先选择参考图。'; return; }
        if (task === 'backgroundGen' && !text(state.text)) { message = '生成背景需要填写画面描述。'; return; }
        if (task === 'backgroundGen' && !selectionRect && !protectionRect) { message = '生成背景需要圈选背景，或先标出主体保护区。'; return; }
        if (selectionRect?.[0] === 0 && selectionRect?.[1] === 0 && selectionRect?.[2] === 1 && selectionRect?.[3] === 1 && !protectionRect) { message = '整幅编辑区需要同时标出保护区。'; return; }
        if (task === 'outpaint' && !state.margins.some(value => value > 0)) { message = '扩图至少需要设置一条边。'; return; }
        const requestId = uuid();
        submission.requestId = requestId;
        const data = {
          requestId, photoId, baseIdx, projectEpoch: epoch,
          v: Array.from({length: 10}, (_, index) => Number.isInteger(ctx.state?.v?.[index]) ? ctx.state.v[index] : 0),
          pro: copy(ctx.state?.pro || {}),
          confirm8bit, input: buildInput(),
        };
        submission.referenceId = data.input.referenceId;
        const pending = window.AICenter.op('aiGenerateImage', data);
        state.referenceId = null;
        reference = null;
        message = '正在生成预览…';
        render();
        const result = await pending;
        if (run !== submission || !current()) return;
        if (result?.ok && result.requestId === requestId) {
          preview = result;
          message = '预览已生成。请核对前后图和来源，再确认应用。';
        } else message = result?.message || '生成失败，当前照片没有变化。';
      } catch (error) {
        if (run === submission && current()) message = error.message || '生成失败，当前照片没有变化。';
      } finally {
        if (submission.referenceId) void window.AICenter.op('aiClearImageReference', {referenceId: submission.referenceId});
        if (run === submission) {
          if (preview) run = null;
          else releasePreview();
          if (current()) render();
        }
      }
    }

    async function apply() {
      if (!current() || run || !preview) return;
      const snapshot = preview; run = {requestId: snapshot.requestId, applying: true}; message = '正在应用生成结果…'; render();
      try {
        const result = await window.AICenter.op('aiApplyImage', {
          requestId: snapshot.requestId, photoId, baseIdx, projectEpoch: epoch, previewId: snapshot.previewId,
        });
        const usable = current() && run?.requestId === snapshot.requestId;
        void window.AICenter.op('aiCancelRequest', {requestId: snapshot.requestId});
        run = null;
        preview = null;
        if (!usable) return;
        if (result?.ok && result.generated) {
          const generated = copy(result.generated);
          const accepted = ctx.commit(TASKS[task], {generated}, zero());
          if (accepted) message = '已应用生成结果，已写入一条历史，可撤销或重做。';
          else message = '当前工程未能写入生成结果，当前照片没有变化。';
        } else { message = result?.message || '应用失败，当前照片没有变化。'; }
      } catch (error) {
        void window.AICenter.op('aiCancelRequest', {requestId: snapshot.requestId});
        if (current() && run?.requestId === snapshot.requestId) { run = null; preview = null; message = error.message || '应用失败，当前照片没有变化。'; }
      }
      if (current()) { render(); drawOverlay(); }
    }

    function field(label, input) { const wrap = el('label', null, label); wrap.append(input); return wrap; }
    function render() {
      if (!alive || !ctx.panel?.isConnected) return;
      const root = el('div', 'ai-gen');
      const configNote = el('div', 'ai-gen-card');
      configNote.append(el('h3', null, '生成式修图'), note('图像会在原生确认后按当前任务发送。回环地址只代表接收端在本机，不能保证本地服务不会转发。预览不会写入历史。'));
      const taskSelect = document.createElement('select');
      Object.entries(TASKS).forEach(([id, label]) => { const option = document.createElement('option'); option.value = id; option.textContent = label; taskSelect.append(option); });
      taskSelect.value = task; taskSelect.disabled = !!run;
      taskSelect.addEventListener('change', () => { releasePreview(); releaseReference(); task = taskSelect.value; selectionRect = null; protectionRect = null; state.selection = {}; state.protection = {}; message = ''; render(); drawOverlay(); });
      configNote.append(field('任务', taskSelect));
      const fields = el('div', 'ai-gen-fields');
      if (task === 'outpaint') {
        ['上', '右', '下', '左'].forEach((label, index) => {
          const input = document.createElement('input'); input.type = 'number'; input.min = '0'; input.max = '100'; input.step = '1'; input.value = state.margins[index]; input.disabled = !!run;
          input.addEventListener('change', () => { state.margins[index] = Math.max(0, Math.min(100, Math.round(input.valueAsNumber || 0))); });
          fields.append(field(label + '边扩展 (%)', input));
        });
      } else {
        const input = document.createElement('textarea'); input.maxLength = 240; input.value = state.text; input.disabled = !!run;
        input.placeholder = task === 'generativeRemove' ? '可选：描述要移除的内容' : task === 'changeClothes' ? '例如：蓝色外套' : '例如：海边日落';
        input.addEventListener('input', () => { state.text = input.value; });
        fields.append(field('画面要求', input));
      }
      configNote.append(fields);
      if (task !== 'outpaint') {
        const selectActions = el('div', 'ai-gen-actions');
        selectActions.append(button('编辑区', () => { selectionMode = 'selection'; message = '请在画布上拖出编辑区域。'; render(); drawOverlay(); }, !!run || selectionMode === 'selection'),
          button('保护区', () => { selectionMode = 'protection'; message = '请在画布上拖出保护区域。'; render(); drawOverlay(); }, !!run || selectionMode === 'protection'));
        configNote.append(selectActions, note('先选择“编辑区”或“保护区”，再在画布上拖动。保护区只在本机使用，不会作为额外图像发送。'));
      }
      const refRow = el('div', 'ai-gen-reference');
      if (reference?.thumb) { const image = document.createElement('img'); image.src = reference.thumb; image.alt = '已选参考图'; refRow.append(image); }
      refRow.append(note(reference ? '已绑定一张脱敏参考图' : '未选择参考图'));
      if (task === 'changeClothes' || task === 'backgroundGen') {
        refRow.append(button('选择参考图…', chooseReference, !!run), button('清除参考图', clearReference, !!run || !reference));
        configNote.append(refRow);
      }
      const confirm = document.createElement('input'); confirm.type = 'checkbox'; confirm.checked = state.confirm8bit; confirm.disabled = !!run || !ctx.p?.meta?.highPrecision;
      confirm.addEventListener('change', () => { state.confirm8bit = confirm.checked; });
      configNote.append(field('高位照片确认 8 位副本（仅本次）', confirm));
      const actions = el('div', 'ai-gen-actions');
      if (run?.applying) actions.append(button('应用中…', () => {}, true));
      else if (run) actions.append(button('生成预览', generate, true, true), button('取消生成', () => cancel()));
      else if (preview) actions.append(button('确认应用生成结果', apply, false, true), button('放弃预览', () => { releasePreview(); message = '已放弃预览，当前照片没有变化。'; render(); drawOverlay(); }));
      else actions.append(button('生成预览', generate, false, true));
      configNote.append(actions);
      if (message) configNote.append(note(message, /失败|不可用|离线|缺少|请先|未能/.test(message)));
      root.append(configNote);
      if (preview) {
        const card = el('div', 'ai-gen-card'); card.append(el('h3', null, '预览与来源'));
        const source = el('div', 'ai-gen-source');
         const sourceType = {localImage:'本地图像模型', cloudImage:'云端图像模型', simulated:'模拟图像模型'}[preview.source?.type] || '来源未返回';
         source.append(el('strong', null, sourceType + ' · ' + (preview.source?.model || '模型未返回')),
          note('任务：' + TASKS[task] + ' · 耗时：' + (Number.isSafeInteger(preview.elapsedMs) ? preview.elapsedMs + ' 毫秒' : '未返回') + ' · 预览未计入历史'));
        card.append(source);
        const pair = el('div', 'ai-gen-preview');
        [['生成前', preview.before], ['生成后', preview.after]].forEach(([caption, src]) => { const figure = document.createElement('figure'); figure.append(el('figcaption', null, caption)); const image = document.createElement('img'); image.src = src; image.alt = caption; figure.append(image); pair.append(figure); });
        card.append(pair); root.append(card);
      }
      ctx.panel.replaceChildren(root); drawOverlay();
    }
    function leave() { if (!alive) return; alive = false; releasePreview(); releaseReference(); const svg = ctx.photoEl?.querySelector('.ai-gen-overlay'); svg?.remove(); if (activeMount?.leave === leave) activeMount = null; }
    activeMount = {leave, invalidate: () => cancel('生成请求已失效。')};
    render();
    if (imagePro && typeof ctx.analyze === 'function') void ctx.analyze();
    return {leave, invalidate: () => cancel('生成请求已失效。')};
  }

  window.AIGenUI = Object.freeze({mount, leave: () => activeMount?.leave?.(), invalidate: () => activeMount?.invalidate?.(), tasks: Object.freeze({...TASKS}), isImageProfile});
})();
