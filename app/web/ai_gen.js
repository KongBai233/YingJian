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
  const text = value => String(value ?? '').replace(/[\u0000-\u001f\u007f-\u009f]/g, '').normalize('NFC').trim().slice(0, 240);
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
  const layer = ops => ops.length ? {ops} : {};
  const LIMIT = '已到选区上限，请撤销或清空后重画。';
  const isRect = tool => tool === 'rect' || tool === 'eraseRect';
  const isErase = tool => tool === 'erase' || tool === 'eraseRect';
  const pointIn = ([x, y]) => x >= 0 && x <= 1 && y >= 0 && y <= 1;
  const blank = () => ({selection: [], protection: [], featherPx: 0});
  const isImageProfile = profile => IMAGE_KINDS.has(profile?.kind);
  let activeMount = null;
  let pendingMask = null, maskRunning = false;

  async function drainMask() {
    if (maskRunning) return;
    maskRunning = true;
    try {
      while (pendingMask) {
        const work = pendingMask;
        pendingMask = null;
        await work();
      }
    } finally { maskRunning = false; }
  }

  function mount(ctx) {
    activeMount?.leave?.();
    if (ctx.state?.pro?.localResult) {
      const back=button('前往本地AI',()=>{});
      back.dataset.act='mode';back.dataset.m='local';
      ctx.panel.replaceChildren(el('h2',null,'生成式修图'),
        note('当前照片含本地处理结果。可撤销本地处理，或导出后作为新照片打开，再使用生成式修图。',true),back);
      return;
    }
    let alive = true;
    let run = null;
    let preview = null;
    let reference = null;
    let task = 'outpaint';
    let draft = blank(), undo = [], redo = [];
    let outsideProtection = false, revision = 0, mask = null, dimensions = null, maskError = '', maskTimer;
    let confirmPreview8bit = false, showOverlay = true, picking = null;
    let composing = false, discardPicking = Promise.resolve();
    let tool = 'rect', radius = 0.025, zoom = 1, panX = 0, panY = 0, drag = null;
    const high = ctx.p?.meta?.highPrecision === true || ctx.p?.meta?.bitDepth > 8;
    const lifetime = new AbortController();
    let selectionMode = 'selection';
    let message = '';
    let state = {
      text: '', margins: [0, 20, 0, 0], referenceId: null,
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

    const binding = {photoId, baseIdx, projectEpoch: epoch};
    const matches = result => Object.keys(binding).every(key => result?.[key] === binding[key]);
    const base = () => ({...binding, v: copy(ctx.state.v), pro: copy(ctx.state.pro || {})});
    const maskInput = () => ({
      task, selection: layer(draft.selection), protection: layer(draft.protection),
      featherPx: draft.featherPx, outsideProtection,
    });

    function buildInput() {
      const expand = task === 'outpaint';
      return {
        ...(expand ? {task, selection: {}, protection: {}, featherPx: 0, outsideProtection: false} : copy(maskInput())),
        text: text(state.text), margins: expand ? state.margins.slice() : [0, 0, 0, 0],
        referenceId: expand ? null : state.referenceId || null,
      };
    }

    const photo = ctx.photoEl;
    const effect = photo.querySelector('#effect');
    const after = photo.querySelector('#after');
    const originalTransform = photo.style.transform;
    const surface = el('div', 'ai-gen-surface');
    surface.tabIndex = 0;
    surface.setAttribute('aria-label', '精细选区画布');
    const bitmap = el('img', 'ai-gen-mask');
    bitmap.alt = '';
    const trace = el('canvas', 'ai-gen-trace');
    surface.append(bitmap, trace);
    photo.append(surface);
    const pen = trace.getContext('2d');
    const on = (node, type, fn, options = {}) => node.addEventListener(type, fn, {...options, signal: lifetime.signal});
    const frameReady = () => {
      const box = photo.getBoundingClientRect();
      return after?.dataset.id === String(photoId) && !effect?.classList.contains('stale') &&
        after.width > 0 && after.height > 0 && box.width > 0 && box.height > 0;
    };
    const showingAfter = () => effect?.style.clipPath !== 'inset(0px 0px 0px 100%)' &&
      !effect?.style.clipPath?.includes('100%');
    const locked = () => !!run?.applying;

    function syncSurface() {
      surface.hidden = task === 'outpaint';
      surface.dataset.tool = tool;
      bitmap.hidden = !showOverlay || !mask?.overlay || !frameReady() || !showingAfter();
      surface.style.clipPath = effect?.style.clipPath || '';
      if (mask?.overlay && bitmap.getAttribute('src') !== mask.overlay) bitmap.src = mask.overlay;
      if (!mask?.overlay) bitmap.removeAttribute('src');
    }

    function abortStroke() {
      const old = drag;
      drag = null;
      pen.resetTransform();
      pen.clearRect(0, 0, trace.width, trace.height);
      if (old && surface.hasPointerCapture(old.id)) surface.releasePointerCapture(old.id);
    }

    function scheduleMask(delay = 35) {
      clearTimeout(maskTimer);
      if (!current() || task === 'outpaint' || (high && !confirmPreview8bit)) return;
      const rev = revision;
      const data = {...base(), revision: rev, confirmPreview8bit, input: copy(maskInput())};
      const usable = () => current() && revision === rev;
      maskTimer = setTimeout(() => {
        pendingMask = async () => {
          if (!usable()) return;
          try {
            const res = await window.AICenter.op('aiPreviewMask', data);
            if (!usable()) return;
            if (!res?.ok) throw Error(res?.message || '选区预览失败，请重试。');
            const {overlay, width, height, valid, maskKey} = res;
            if (!matches(res) || res.revision !== rev || !Number.isInteger(width) || !Number.isInteger(height) ||
                width < 1 || height < 1 || width > 8192 || height > 8192 || width * height > 16000000 ||
                typeof overlay !== 'string' || !/^data:image\/png;base64,/.test(overlay) || overlay.length > Math.ceil(16777216 / 3) * 4 + 22 ||
                typeof valid !== 'boolean' || (valid ? typeof maskKey !== 'string' || !/^[a-f0-9]{64}$/.test(maskKey) : maskKey !== null)) {
              throw Error('选区预览回包无效，请重试。');
            }
            const decoded = new Image();
            decoded.src = overlay;
            await decoded.decode();
            if (!usable()) return;
            if (decoded.naturalWidth !== width || decoded.naturalHeight !== height) throw Error('选区蒙版尺寸不一致，请重试。');
            dimensions = {width, height};
            mask = {width, height, overlay, valid, maskKey, revision: rev, message: res.message};
            maskError = '';
          } catch (error) {
            if (!usable()) return;
            mask = null;
            maskError = error.message || '选区预览失败，请重试。';
          }
          if (usable()) syncMaskStatus();
        };
        void drainMask();
      }, delay);
    }

    function revise({preflight = true, clearReference = false} = {}) {
      if (alive && revision === 2147483647) {
        leave();
        mount(ctx);
        return;
      }
      ++revision;
      abortStroke();
      releasePreview();
      if (picking?.material) {
        discardPicking = Promise.resolve(window.MaterialsUI.op('materialDiscardReference',binding)).catch(()=>{});
      }
      picking = null;
      if (clearReference) releaseReference();
      mask = null;
      maskError = '';
      clearTimeout(maskTimer);
      syncSurface();
      if (preflight) scheduleMask();
    }

    function changeDraft(next) {
      undo.push(draft);
      redo = [];
      draft = next;
      message = '';
      if (undo.length > 160) {
        undo.shift();
        message = '草稿撤销已达 160 步，最早一步已移出撤销记录。';
      }
      revise();
      render();
    }

    function stepDraft(forward) {
      if (locked()) return;
      const from = forward ? redo : undo;
      const to = forward ? undo : redo;
      if (from.length) {
        to.push(draft);
        draft = from.pop();
      } else if (!outsideProtection) return;
      outsideProtection = false;
      message = '';
      revise();
      render();
    }

    function clearDraft() {
      const hadOutside = outsideProtection;
      outsideProtection = false;
      if (draft.selection.length || draft.protection.length) changeDraft({...draft, selection: [], protection: []});
      else if (hadOutside) { revise(); render(); }
    }

    function addShape(kind, shape) {
      const ops = draft[kind];
      if (!ops.length && shape.op === 'erase') {
        message = '空选区无法擦除，请先添加选区。';
        render();
        return;
      }
      const candidate = [...ops, shape];
      const other = draft[kind === 'selection' ? 'protection' : 'selection'];
      const strokes = candidate.filter(op => op.stroke);
      const allStrokes = [...strokes, ...other.filter(op => op.stroke)];
      if (strokes.length > 64 || candidate.length - strokes.length > 16 || candidate.length + other.length > 160 ||
          allStrokes.length > 128 || allStrokes.reduce((n, op) => n + op.stroke.pts.length, 0) > 4096 ||
          (shape.stroke?.pts.length || 0) > 512) {
        message = LIMIT;
        render();
        return;
      }
      changeDraft({...draft, [kind]: candidate});
    }

    function resetView() {
      abortStroke();
      zoom = 1;
      panX = panY = 0;
      photo.style.transform = originalTransform;
    }

    function transformView() {
      photo.style.transform = 'translate(' + panX + 'px,' + panY + 'px) scale(' + zoom + ')';
    }

    function drawTrace(gesture) {
      const {box, points, tool: kind, radius: r, dimensions, layer: target} = gesture;
      const width = Math.max(1, Math.min(1600, Math.round(box.width)));
      const height = Math.max(1, Math.min(1600, Math.round(box.height)));
      if (trace.width !== width) trace.width = width;
      if (trace.height !== height) trace.height = height;
      pen.resetTransform();
      pen.clearRect(0, 0, width, height);
      pen.setLineDash([]);
      pen.globalAlpha = 1;
      const [x, y] = points[0], [endX, endY] = points.at(-1);
      pen.strokeStyle = pen.fillStyle = target === 'protection' ? '#70ddc9' : '#bb9aff';
      if (isErase(kind)) pen.strokeStyle = pen.fillStyle = '#f4d280';
      if (isRect(kind)) {
        pen.setLineDash([5, 3]);
        pen.strokeRect(x * trace.width, y * trace.height, (endX - x) * trace.width, (endY - y) * trace.height);
        return;
      }
      const short = Math.min(dimensions.width, dimensions.height);
      pen.scale(trace.width / dimensions.width, trace.height / dimensions.height);
      pen.globalAlpha = 0.58;
      pen.lineWidth = 2 * r * short;
      pen.lineCap = pen.lineJoin = 'round';
      pen.beginPath();
      pen.moveTo(x * dimensions.width, y * dimensions.height);
      for (const [u, v] of points.slice(1)) pen.lineTo(u * dimensions.width, v * dimensions.height);
      if (points.length > 1) pen.stroke();
      else {
        pen.arc(x * dimensions.width, y * dimensions.height, r * short, 0, Math.PI * 2);
        pen.fill();
      }
    }

    const location = (event, box) => [(event.clientX - box.left) / box.width, (event.clientY - box.top) / box.height];
    on(surface, 'pointerdown', event => {
      if (!current() || drag || !event.isPrimary || event.button !== 0 || locked() || task === 'outpaint') return;
      const box = surface.getBoundingClientRect();
      const point = location(event, box);
      if (!pointIn(point) || !frameReady() || !showingAfter()) return;
      event.stopPropagation();
      event.preventDefault();
      surface.focus({preventScroll: true});
      if (tool !== 'pan' && !dimensions) {
        message = high && !confirmPreview8bit ? '请先确认仅在本机用 8 位副本预览选区。' : '请等待选区预览就绪。';
        render();
        return;
      }
      if (isErase(tool) && !draft[selectionMode].length) {
        message = '空选区无法擦除，请先添加选区。';
        render();
        return;
      }
      drag = {id: event.pointerId, box, points: [point], tool, radius, layer: selectionMode, dimensions,
        revision, x: event.clientX, y: event.clientY, panX, panY};
      surface.setPointerCapture(event.pointerId);
      if (tool !== 'pan') drawTrace(drag);
    });
    function move(event) {
      if (drag?.id !== event.pointerId) return false;
      event.stopPropagation();
      if (!current() || drag.revision !== revision || !frameReady()) { abortStroke(); return false; }
      if (drag.tool === 'pan') {
        const stage = ctx.stage.getBoundingClientRect();
        const boundX = Math.max(0, (drag.box.width + stage.width) / 2 - 36);
        const boundY = Math.max(0, (drag.box.height + stage.height) / 2 - 36);
        panX = Math.max(-boundX, Math.min(boundX, drag.panX + event.clientX - drag.x));
        panY = Math.max(-boundY, Math.min(boundY, drag.panY + event.clientY - drag.y));
        transformView();
        return true;
      }
      const box = surface.getBoundingClientRect();
      if (['left', 'top', 'width', 'height'].some(key => box[key] !== drag.box[key])) { abortStroke(); return false; }
      const events = event.getCoalescedEvents?.() || [];
      for (const sample of [...events, event]) {
        const point = location(sample, box);
        if (!pointIn(point)) { abortStroke(); return false; }
        if (isRect(drag.tool)) drag.points[1] = point;
        else if (point.some((value, i) => value !== drag.points.at(-1)[i])) drag.points.push(point);
        if (drag.points.length > 512) {
          abortStroke();
          message = LIMIT;
          render();
          return false;
        }
      }
      drawTrace(drag);
      return true;
    }
    on(surface, 'pointermove', move);
    on(surface, 'pointerup', event => {
      if (!move(event)) return;
      const {tool: kind, layer: target, points, radius: r} = drag;
      abortStroke();
      if (kind === 'pan') return;
      const op = isErase(kind) ? 'erase' : 'add';
      if (isRect(kind)) {
        const [[x, y], [u, v]] = points;
        const rect = [Math.min(x, u), Math.min(y, v), Math.abs(u - x), Math.abs(v - y)];
        if (rect[2] && rect[3]) addShape(target, {op, rect});
      } else addShape(target, {op, stroke: {r, pts: points}});
    });
    for (const type of ['pointercancel', 'lostpointercapture']) on(surface, type, event => {
      if (drag?.id === event.pointerId) abortStroke();
    });
    on(window, 'blur', abortStroke);
    on(window, 'resize', abortStroke);
    const geometry = new ResizeObserver(() => { abortStroke(); syncSurface(); });
    geometry.observe(photo);
    const frame = new MutationObserver(() => {
      if (drag && (surface.style.clipPath !== effect?.style.clipPath || !frameReady())) abortStroke();
      syncSurface();
    });
    if (effect) frame.observe(effect, {attributes: true, attributeFilter: ['class', 'style']});
    if (after) frame.observe(after, {attributes: true, attributeFilter: ['data-id', 'width', 'height']});
    on(document, 'keydown', event => {
      const key = event.key.toLowerCase();
      if (!current() || task === 'outpaint' || !(event.metaKey || event.ctrlKey) || !['z', 'y'].includes(key) ||
          !(surface.contains(event.target) || event.target.closest?.('.ai-gen-draft'))) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      stepDraft(key === 'y' || event.shiftKey);
    }, {capture: true});

    async function loadConfig() {
      try { return await window.AICenter.op('aiGetConfig', {}); }
      catch { return null; }
    }

    async function chooseReference(event) {
      if (event.isTrusted !== true || !current() || locked() || picking) return;
      revise({clearReference: true});
      const token = picking = {};
      message = '正在选择参考图…';
      render();
      await discardPicking;
      if (!current() || picking !== token) return;
      const result = await window.AICenter.op('aiPickImageReference', binding);
      if (!current() || picking !== token) {
        if (result?.referenceId) void window.AICenter.op('aiClearImageReference', {referenceId: result.referenceId});
        return;
      }
      revise();
      if (result?.ok) {
        reference = result;
        state.referenceId = result.referenceId;
        message = '参考图已选择，仅在本次生成请求中使用。';
      } else message = result?.message || '参考图未能使用。';
      render();
    }

    async function useMaterialReference(source) {
      if (!current() || locked() || source.kind !== 'reference') return false;
      revise({clearReference:true,preflight:false});
      if (task !== 'changeClothes') {
        task = 'changeClothes';
        draft = blank();undo = [];redo = [];
        outsideProtection = false;confirmPreview8bit = false;dimensions = null;
        selectionMode = 'selection';state.text = '';
        resetView();
      }
      const token = picking = {material:true};
      message = '正在读取本地换装参考…';
      render();
      const result = await discardPicking.then(() => current() && picking === token
        ? window.MaterialsUI.op('materialReference',{...binding,...source}) : null).catch(error => ({message:error.message}));
      if (!current() || picking !== token) {
        if (result?.referenceId) void window.AICenter.op('aiClearImageReference',{referenceId:result.referenceId});
        return false;
      }
      picking = null;
      scheduleMask();
      if (result?.ok && result.referenceId && window.MaterialsUI.png(result.thumb) &&
          ['width','height','bytes'].every(k=>Number.isInteger(result[k]) && result[k] > 0)) {
        reference = result;state.referenceId = result.referenceId;
        message = '素材参考图已载入。生成发送仍由原生面板逐次确认。';
        render();return true;
      }
      if (result?.referenceId) void window.AICenter.op('aiClearImageReference',{referenceId:result.referenceId});
      message = result?.cancelled ? '已取消选择参考图。' : result?.message || '素材参考图未能使用。';
      render();
      if (!result?.cancelled && result?.message) throw Error(result.message);
      return false;
    }

    function clearReference() {
      revise({clearReference: true});
      message = '已清除参考图。';
      render();
    }

    function releaseReference() {
      const id = state.referenceId;
      state.referenceId = null;
      reference = null;
      if (id) void window.AICenter.op('aiClearImageReference', {referenceId: id});
    }

    function cancel(reason = '已取消生成。') {
      releasePreview();
      releaseReference();
      message = reason; render();
    }

    function releasePreview() {
      const id = run?.requestId || preview?.requestId;
      run = null;
      preview = null;
      state.confirm8bit = false;
      if (id) void window.AICenter.op('aiCancelRequest', {requestId: id});
    }

    async function generate(event) {
      if (event.isTrusted !== true || event.detail > 1 || !current() || run || preview || picking || drag) return;
      const confirm8bit = !!state.confirm8bit;
      state.confirm8bit = false;
      if (high && !confirm8bit) {
        message = '高位照片必须明确确认本次生成使用 8 位 sRGB 副本。';
        render();
        return;
      }
      if (!frameReady()) { message = '修后画面还未就绪。'; render(); return; }
      if (task !== 'outpaint' && (!mask?.valid || mask.revision !== revision)) {
        message = mask?.message || maskError || '请先完成有效的选区预览。';
        render();
        return;
      }
      const submission = {requestId: null, revision};
      const usable = () => run === submission && current() && revision === submission.revision;
      run = submission;
      message = '正在读取生成配置…';
      render();
      try {
        const config = await loadConfig();
        if (!usable()) return;
        const profile = profileFor(config);
        if (!config?.ok || config.offline) { message = '当前离线，生成式操作不可用。请使用扩图中的镜像/纯色等本机工具（标记为 local-non-generative）。'; return; }
        if (!profile) { message = '此任务没有配置图像档案，请先在 AI 接入中心设置图像路由。'; return; }
        if (profile.local === false && !profile.hasSecret) { message = '该图像档案缺少密钥，未构造图像请求。'; return; }
        if (task === 'changeClothes' && !state.referenceId) { message = '换装需要先选择参考图。'; return; }
        if (task === 'backgroundGen' && !text(state.text)) { message = '生成背景需要填写画面描述。'; return; }
        if (!frameReady()) { message = '修后画面还未就绪。'; return; }
        if (task === 'outpaint' && !state.margins.some(value => value > 0)) { message = '扩图至少需要设置一条边。'; return; }
        const requestId = uuid();
        submission.requestId = requestId;
        const data = {...base(), requestId, confirm8bit, input: buildInput()};
        if (task !== 'outpaint') data.maskKey = mask.maskKey;
        submission.referenceId = data.input.referenceId;
        const pending = window.AICenter.op('aiGenerateImage', data);
        state.referenceId = null;
        reference = null;
        message = '正在生成预览…';
        render();
        const result = await pending;
        if (!usable()) return;
        if (result?.ok && matches(result) && result.requestId === requestId) {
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

    async function apply(event) {
      if (event.isTrusted !== true || event.detail > 1 || !current() || run || !preview) return;
      const snapshot = preview; run = {requestId: snapshot.requestId, applying: true}; message = '正在应用生成结果…'; render();
      try {
        const result = await window.AICenter.op('aiApplyImage', {
          requestId: snapshot.requestId, photoId, baseIdx, projectEpoch: epoch, previewId: snapshot.previewId,
        });
        const usable = current() && run?.requestId === snapshot.requestId;
        void window.AICenter.op('aiCancelRequest', {requestId: snapshot.requestId});
        if (!usable) return;
        run = null;
        preview = null;
        if (result?.ok && matches(result) && result.requestId === snapshot.requestId && result.generated) {
          const generated = copy(result.generated);
          const accepted = ctx.commit(TASKS[task], {generated}, zero());
          if (accepted) message = '已应用生成结果，已写入一条历史，可撤销或重做。';
          else message = '当前工程未能写入生成结果，当前照片没有变化。';
        } else { message = result?.message || '应用失败，当前照片没有变化。'; }
      } catch (error) {
        void window.AICenter.op('aiCancelRequest', {requestId: snapshot.requestId});
        if (current() && run?.requestId === snapshot.requestId) { run = null; preview = null; message = error.message || '应用失败，当前照片没有变化。'; }
      }
      if (current()) { render(); }
    }

    function draftControls() {
      const controls = el('div', 'ai-gen-draft');
      const tools = el('div', 'ai-gen-actions');
      const selectTool = (kind, label) => {
        const b = button(label, () => { abortStroke(); tool = kind; render(); }, locked());
        b.setAttribute('aria-pressed', String(tool === kind));
        return b;
      };
      tools.append(selectTool('rect', '矩形'), selectTool('brush', '画笔'), selectTool('erase', '橡皮擦'), selectTool('eraseRect', '矩形擦除'), selectTool('pan', '平移'));
      const layers = el('div', 'ai-gen-actions');
      for (const [kind, title] of [['selection', '编辑层'], ['protection', '保护层']]) {
        const b = button(title, () => { abortStroke(); selectionMode = kind; render(); }, locked() || (outsideProtection && kind === 'selection'));
        b.setAttribute('aria-pressed', String(selectionMode === kind));
        layers.append(b);
      }
      controls.append(layers, tools);
      const sliders = el('div', 'ai-gen-fields');
      const range = (label, min, max, step, value, display, update, finish) => {
        const input = el('input'); input.type = 'range';
        Object.assign(input, {min, max, step, value, disabled: locked()});
        input.dataset.focus = label;
        const output = el('output', '', display(value));
        input.addEventListener('input', () => { output.textContent = display(input.valueAsNumber); update(input.valueAsNumber); });
        if (finish) input.addEventListener('change', () => finish(input.valueAsNumber));
        const wrap = field(label, input);
        wrap.append(output);
        return wrap;
      };
      sliders.append(range('画笔半径', 0.004, 0.25, 0.001, radius, r => (r * 100).toFixed(1) + '%', r => { radius = r; }),
        range('边缘柔化', 0, 64, 1, draft.featherPx, px => px + ' px', px => {
          if (px !== draft.featherPx || mask) revise({preflight: false});
        }, px => {
          if (px !== draft.featherPx) changeDraft({...draft, featherPx: px});
          else { scheduleMask(); render(); }
        }));
      controls.append(sliders);
      const view = el('div', 'ai-gen-actions');
      view.append(button('适配 / 复位', resetView), button('放大', () => { abortStroke(); zoom = Math.min(8, zoom * 1.5); transformView(); }),
        button('缩小', () => { abortStroke(); zoom = Math.max(1, zoom / 1.5); if (zoom === 1) resetView(); else transformView(); }));
      const history = el('div', 'ai-gen-actions');
      history.append(button('撤销选区', () => stepDraft(false), locked() || (!undo.length && !outsideProtection)),
        button('重做选区', () => stepDraft(true), locked() || (!redo.length && !outsideProtection)),
        button('清空两层', clearDraft, locked() || (!outsideProtection && !draft.selection.length && !draft.protection.length)));
      controls.append(view, history);
      const toggle = (label, checked, update, disabled = false) => {
        const control = el('input'); control.type = 'checkbox'; control.checked = checked; control.disabled = disabled;
        control.dataset.focus = label;
        control.addEventListener('change', () => update(control.checked));
        return field(label, control);
      };
      if (task === 'backgroundGen') controls.append(toggle('保护区外整幅', outsideProtection, value => {
        outsideProtection = value;
        draft = {...draft, selection: []};
        undo = []; redo = [];
        if (value) selectionMode = 'protection';
        revise(); render();
      }, locked()));
      controls.append(toggle('显示选区叠加', showOverlay, value => { showOverlay = value; syncSurface(); }));
      const legend = el('div', 'ai-gen-legend');
      for (const [kind, title] of [['outside', '区外透明'], ['locked', '保护青绿'], ['inside', '编辑紫色'], ['feather', '过渡琥珀']]) {
        const item = el('span', kind, title);
        legend.append(item);
      }
      controls.append(legend, note('在修后画面绘制。需要在对比分界附近绘制时，请先切到单幅「修后」。'));
      if (task === 'changeClothes') controls.append(note('自动保护已检出的人脸，未检出区域请自行保护。请圈选服装，并保护手和非服装区域。'));
      if (high) controls.append(toggle('仅在本机用 8 位副本预览选区', confirmPreview8bit, value => {
        confirmPreview8bit = value;
        dimensions = null;
        revise(); render();
      }, locked()));
      const status = note('');
      status.classList.add('ai-gen-mask-status');
      status.setAttribute('role', 'status');
      const retry = button('重试选区预览', () => { revise(); render(); }, locked());
      retry.classList.add('ai-gen-mask-retry');
      retry.hidden = !maskError;
      controls.append(status, retry);
      return controls;
    }

    function syncMaskStatus() {
      syncSurface();
      const status = ctx.panel.querySelector('.ai-gen-mask-status');
      if (!status) return;
      status.classList.toggle('ai-gen-warn', !!maskError);
      status.textContent = maskError || (mask ? mask.valid ? '选区有效。' : mask.message || '请先画出有效编辑区。' :
        high && !confirmPreview8bit ? '请先确认本机选区预览。' : '正在核对选区…');
      ctx.panel.querySelector('.ai-gen-mask-retry').hidden = !maskError;
    }

    function field(label, input) { const wrap = el('label', null, label); wrap.append(input); return wrap; }
    function render() {
      if (!alive || composing || !ctx.panel?.isConnected) return;
      const active = ctx.panel.contains(document.activeElement) ? document.activeElement : null;
      const key = active?.dataset.focus || active?.textContent;
      const top = ctx.panel.scrollTop;
      const draftFocus = !!active?.closest('.ai-gen-draft');
      const caret = active?.tagName === 'TEXTAREA' ? [active.selectionStart, active.selectionEnd] : null;
      const root = el('div', 'ai-gen');
      const configNote = el('div', 'ai-gen-card');
      configNote.append(el('h3', null, '生成式修图'), note('图像会在原生确认后按当前任务发送。回环地址只代表接收端在本机，不能保证本地服务不会转发。预览不会写入历史。'));
      const taskSelect = document.createElement('select');
      Object.entries(TASKS).forEach(([id, label]) => { const option = document.createElement('option'); option.value = id; option.textContent = label; taskSelect.append(option); });
      taskSelect.value = task; taskSelect.disabled = locked(); taskSelect.dataset.focus = '任务';
      taskSelect.addEventListener('change', () => {
        task = taskSelect.value;
        draft = blank(); undo = []; redo = [];
        outsideProtection = false; confirmPreview8bit = false; dimensions = null;
        selectionMode = 'selection'; message = '';
        resetView();
        revise({clearReference: true});
        render();
      });
      configNote.append(field('任务', taskSelect));
      const fields = el('div', 'ai-gen-fields');
      if (task === 'outpaint') {
        ['上', '右', '下', '左'].forEach((label, index) => {
          const input = document.createElement('input'); input.type = 'number'; input.min = '0'; input.max = '100'; input.step = '1'; input.value = state.margins[index]; input.disabled = locked();
          input.addEventListener('change', () => { const value = Math.max(0, Math.min(100, Math.round(input.valueAsNumber || 0)));
            if (value !== state.margins[index]) { state.margins[index] = value; revise(); render(); } });
          fields.append(field(label + '边扩展 (%)', input));
        });
      } else {
        const input = document.createElement('textarea'); input.maxLength = 240; input.value = state.text; input.disabled = locked();
        input.placeholder = task === 'generativeRemove' ? '可选：描述要移除的内容' : task === 'changeClothes' ? '例如：蓝色外套' : '例如：海边日落';
        input.dataset.focus = '画面要求';
        input.addEventListener('compositionstart', () => { composing = true; });
        input.addEventListener('compositionend', () => { composing = false; render(); });
        input.addEventListener('input', () => {
          const interrupted = run || preview || picking;
          state.text = input.value;
          message = '';
          revise();
          if (interrupted && !composing) render();
          else syncMaskStatus();
        });
        fields.append(field('画面要求', input));
      }
      configNote.append(fields);
      if (task !== 'outpaint') configNote.append(draftControls());
      const refRow = el('div', 'ai-gen-reference');
      if (reference?.thumb) { const image = document.createElement('img'); image.src = reference.thumb; image.alt = '已选参考图'; refRow.append(image); }
      refRow.append(note(reference ? '脱敏参考图 · ' + reference.width + ' × ' + reference.height + ' · ' + reference.bytes + ' 字节' : '未选择参考图'));
      if (task === 'changeClothes' || task === 'backgroundGen') {
        if (task === 'changeClothes' && ctx.openMaterials)
          refRow.append(button('从素材中心选…',event => { if (event.isTrusted) ctx.openMaterials(); },locked() || !!picking));
        refRow.append(button('选择参考图…', chooseReference, locked() || !!picking), button('清除参考图', clearReference, locked() || (!reference && !picking)));
        configNote.append(refRow);
      }
      const confirm = document.createElement('input'); confirm.type = 'checkbox'; confirm.checked = state.confirm8bit; confirm.disabled = !!run || !high;
      confirm.addEventListener('change', () => { state.confirm8bit = confirm.checked; });
      configNote.append(field('高位照片确认 8 位副本（仅本次）', confirm));
      const actions = el('div', 'ai-gen-actions');
      if (run?.applying) actions.append(button('应用中…', () => {}, true));
      else if (run) actions.append(button('生成预览', generate, true, true), button('取消生成', () => cancel()));
      else if (preview) actions.append(button('确认应用生成结果', apply, false, true), button('放弃预览', () => { releasePreview(); message = '已放弃预览，当前照片没有变化。'; render(); }));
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
      ctx.panel.replaceChildren(root);
      ctx.panel.scrollTop = top;
      if (key) {
        const next = [...root.querySelectorAll('button,input,textarea,select')].find(node => (node.dataset.focus || node.textContent) === key && !node.disabled);
        if (next) next.focus({preventScroll: true});
        else if (draftFocus && !surface.hidden) surface.focus({preventScroll: true});
        if (caret && next?.tagName === 'TEXTAREA') next.setSelectionRange(...caret);
      }
      syncMaskStatus();
    }
    function leave() {
      if (!alive) return;
      alive = false;
      revise({preflight: false, clearReference: true});
      lifetime.abort();
      geometry.disconnect();
      frame.disconnect();
      resetView();
      surface.remove();
      if (activeMount?.leave === leave) activeMount = null;
    }
    const invalidate = () => {
      draft = blank(); undo = []; redo = [];
      outsideProtection = false; confirmPreview8bit = false; dimensions = null;
      selectionMode = 'selection'; message = '';
      resetView();
      revise({clearReference: true});
      render();
    };
    activeMount = {leave, invalidate, useMaterialReference, clearReference};
    render();
    if (imagePro && typeof ctx.analyze === 'function') void ctx.analyze();
    return {leave, invalidate};
  }

  window.AIGenUI = Object.freeze({mount, useMaterialReference:source=>activeMount?.useMaterialReference(source), discardMaterialReference:()=>activeMount?.clearReference(), leave: () => activeMount?.leave?.(), invalidate: () => activeMount?.invalidate?.(), tasks: Object.freeze({...TASKS}), isImageProfile});
})();
