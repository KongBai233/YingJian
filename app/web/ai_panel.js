/* 影简 · 中文指令。所有预览都由面板持有，只有确认应用才写入宿主历史。 */
(() => {
  'use strict';
  const EXAMPLES = [
    '只提亮左边的人，淡一点黑眼圈，别改脸型和背景',
    '提亮她并去掉右侧路人',
    '先减少噪点再增加对比度10',
  ];
  const LIMIT = 500;
  const IMAGE = /^data:image\/(?:png|jpeg);base64,/i;
  const SVG = 'http://www.w3.org/2000/svg';
  const drafts = new WeakMap();
  let session = null;
  let activeRun = null;
  let nextId = 0;
  let rejectedLate = 0;

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function button(key, title, action, options = {}) {
    const b = el('button', options.primary ? 'main small' : 'small', title);
    b.type = 'button';
    b.dataset.f = 'ai-' + key;
    b.disabled = !!options.disabled;
    if (options.pressed !== undefined) b.setAttribute('aria-pressed', String(options.pressed));
    b.addEventListener('click', action);
    return b;
  }

  function note(text, tone) {
    return el('p', 'ai-note' + (tone ? ' ai-' + tone : ''), text);
  }

  function actions() { return el('div', 'ai-actions'); }

  function card(at, title) {
    const root = el('section', 'ai-card');
    if (title) root.append(el('h3', '', title));
    at.append(root);
    return root;
  }

  function current(s) {
    return session === s && s.ctx.isCurrent() && s.ctx.p.id === s.photoId && s.ctx.baseIdx === s.baseIdx &&
      s.ctx.projectEpoch === s.projectEpoch && s.ctx.history === s.history;
  }

  function binding(s) {
    return JSON.stringify([s.draft.text, s.draft.resolved, s.ctx.state,
      s.analysis?.faces.map(face => [face.label, face.box])]);
  }

  function running(s, run) {
    return current(s) && activeRun === run && run.owner === s &&
      run.photoId === s.photoId && run.baseIdx === s.baseIdx &&
      run.projectEpoch === s.ctx.projectEpoch && run.history === s.ctx.history && run.binding === binding(s);
  }

  function forgetRun(s) {
    const run = activeRun;
    if (run?.owner === s) {
      activeRun = null;
      if (run.pending) window.AICenter.cancel(run.requestId);
      run.wait?.cancel();
    }
    s.frame.replaceChildren();
    s.frame.hidden = true;
    s.done = [];
    s.failure = null;
    s.busy = false;
    s.region = null;
    s.regionDrag = null;
    s.confirmWarn = false;
  }

  function cancel(s, message) {
    forgetRun(s);
    s.hideMarks = true;
    if (s.model || s.result && s.result.source?.type !== 'rules') {
      s.model = null;
      s.result = null;
      s.plan = null;
      s.questions = [];
      s.draft.parsed = false;
      s.draft.controls.clear();
    }
    s.message = message;
    render(s);
  }

  function switchMode(s, mode) {
    if (!current(s)) return;
    forgetRun(s);
    s.marks.replaceChildren();
    s.ctx.jumpMode(mode);
  }

  function fallback(at, s, choices) {
    if (!choices?.length) return;
    const row = actions();
    for (const {mode, label} of choices) row.append(button('go-' + mode, label, () => switchMode(s, mode)));
    at.append(row);
  }

  function recognize(s) {
    if (!current(s) || s.analyzing) return;
    s.analyzing = true;
    s.analysisError = false;
    const pending = ++s.analysisId;
    render(s);
    Promise.resolve().then(() => s.ctx.analyze()).then(analysis => {
      if (!current(s) || pending !== s.analysisId) return;
      if (analysis && Array.isArray(analysis.faces)) s.analysis = analysis;
      else s.analysisError = true;
    }, () => {
      if (!current(s) || pending !== s.analysisId) return;
      s.analysisError = true;
    }).finally(() => {
      if (!current(s) || pending !== s.analysisId) return;
      s.analyzing = false;
      if (s.draft.parsed && !s.analysisError && !s.model) parse(s, false);
      else render(s);
    });
  }

  function parse(s, reset, preparedPlan) {
    if (!current(s)) return;
    forgetRun(s);
    if (reset) {
      s.model = null;
      s.result = null;
      s.draft.resolved = {};
      s.questions = [];
      s.draft.controls.clear();
    }
    s.message = '';
    s.hideMarks = false;
    s.plan = null;
    s.draft.parsed = !s.model && !!s.draft.text.trim();
    if (!s.draft.text.trim()) {
      s.message = '请先输入要调整的内容。';
    } else if (!s.analysis) {
      if (!s.analysisError) recognize(s);
    } else {
      try {
        const plan = preparedPlan || planFor(s, s.draft.resolved);
        s.plan = plan;
        s.planBinding = binding(s);
        if (!['ready','clarify'].includes(plan.status)) {
          s.questions = [];
          s.draft.resolved = {};
          s.draft.controls.clear();
          s.message = plan.conflicts[0] || plan.summary;
        }
        for (const q of plan.clarifications) {
          const previous = s.questions.findIndex(item => item.id === q.id);
          if (previous === -1) s.questions.push(q);
          else s.questions[previous] = q;
        }
        for (const step of plan.steps) for (const control of step.controls) {
          const saved = s.draft.controls.get(controlKey(step, control));
          if (saved !== undefined && !control.explicit) control.value = Math.min(control.max, Math.max(control.min, saved));
        }
      } catch {
        s.questions = [];
        s.draft.resolved = {};
        s.draft.controls.clear();
        s.message = '无法确认当前方案，请重新提交并写明要调整的内容和人物。';
      }
    }
    render(s);
  }

  function planFor(s, resolved) {
    const base = {text:s.draft.text,state:s.ctx.state,analysis:s.analysis,resolved};
    return s.model ? window.AIParser.modelPlan(s.model.plan,{...base,context:s.model.context}) : window.AIParser.parse(base);
  }

  function newRun(s) {
    const run = {id:++nextId, owner:s, photoId:s.photoId, baseIdx:s.baseIdx,
      projectEpoch:s.ctx.projectEpoch, history:s.ctx.history, binding:binding(s), wait:null};
    activeRun = run;
    return run;
  }

  async function submit(s) {
    if (!current(s) || s.busy || s.changingLocal) return;
    if (window.AIParser.localOnly(s.draft.text)) { await submitLocal(s); return; }
    if (s.localPlan || s.localPreview || s.lastDraft) {
      if (!(await cancelLocal(s,''))) return;
    }
    if (!window.AICenter.useModels()) { parse(s,true); return; }
    forgetRun(s);
    s.plan = s.result = s.model = null;
    s.questions = [];
    s.draft.parsed = false;
    s.draft.resolved = {};
    s.draft.controls.clear();
    s.hideMarks = true;
    if (s.ctx.broken() || !s.analysis) {
      s.message = s.ctx.broken() ? '只读工程无法提交模型指令。' : '请等待人物识别完成，再点解析指令。';
      render(s);
      return;
    }
    let input;
    try { input = window.AIParser.modelInput(s.draft.text,s.analysis,s.ctx.state); }
    catch (error) { s.message = error.message; render(s); return; }
    const run = newRun(s);
    const {photoId,baseIdx,projectEpoch} = run;
    const requestId = run.requestId = crypto.randomUUID();
    run.pending = true;
    s.busy = true;
    s.message = '正在请求指令方案…';
    render(s);
    const r = await window.AICenter.op('aiPlanCommand',{requestId,photoId,baseIdx,projectEpoch,...input});
    if (!running(s,run)) { rejectedLate++; return; }
    run.pending = false;
    activeRun = null;
    s.busy = false;
    if (r?.ok !== true) {
      s.result = r?.requestId === requestId ? r : null;
      s.message = window.AICenter.failure(r?.requestId && !s.result ? null : r);
    } else if (r.requestId !== requestId || r.photoId !== photoId || r.baseIdx !== baseIdx || r.projectEpoch !== projectEpoch) {
      rejectedLate++;
      s.message = '方案已失效，请重新提交。';
    } else if (r.source?.type === 'rules' && r.plan === null) {
      s.result = r;
      parse(s,false);
      return;
    } else {
      try {
        if (!['local','cloud','cli'].includes(r.source?.type) || typeof r.source.id !== 'string' ||
            typeof r.source.model !== 'string' || !r.source.model ||
            typeof r.source.simulated !== 'boolean') throw new TypeError();
        const model = {plan:r.plan,context:input.context};
        const plan = window.AIParser.modelPlan(model.plan,{...input,analysis:s.analysis,state:s.ctx.state});
        s.result = r;
        s.model = model;
        parse(s,false,plan);
        return;
      } catch {
        s.message = '模型方案与原句、保护项或人物不符，请重新写明要执行的动作和目标。';
      }
    }
    render(s);
  }

  const LOCAL_SCOPE = {full:'全图',shadows:'暗部',selection:'所选区域',background:'背景'};
  const LOCAL_KEEP = {
    reshape:'保留脸型和五官', background:'保留背景', otherPeople:'保留其他人物',
    features:'保留痣、雀斑和眉眼', skinTone:'保留肤色', clothes:'保留衣物', geometry:'保留构图',
    faces:'锁定人脸', noDenoise:'禁止降噪', noRestore:'禁止修复', noBrighten:'禁止提亮',
    noSmooth:'禁止磨皮和平滑', scratchOnly:'只修划痕', dustOnly:'只修污点', skinTexture:'保留皮肤纹理和边缘',
  };
  const CONTROL_LABELS = {
    exposure:'曝光', brightness:'亮度', temperature:'色温', saturation:'饱和度', contrast:'对比度',
    highlights:'高光', shadows:'阴影', vibrance:'自然饱和度', clarity:'清晰度', darkCircle:'淡黑眼圈',
    smooth:'磨皮', blemish:'祛痘淡斑', teeth:'牙齿提亮', eyeBright:'眼周提亮', skinTone:'匀肤',
    faceSlim:'瘦脸', jaw:'下颌', eyeSize:'大眼', noseSlim:'瘦鼻', lipFull:'丰唇', neckShoulder:'肩颈',
  };
  const LOCAL_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
  const TEXT_UNDO = /^(?:撤销上一步|取消刚才的降噪)$/;
  const TEXT_REFINE = /^(?:再?(?:弱|强|轻|重)一点|改成[+−-]?\d+(?:\.\d+)?|和刚才一样|只处理右(?:边|侧|面)那个人)$/;
  const TEXT_STRENGTH = /^(?:再?(?:弱|强|轻|重)一点|改成)/;
  const localText = text => text.normalize('NFKC').replace(/\s+/g,'').replace(/[。!?]+$/,'');
  const stablePlan = value => JSON.stringify(value,(_,item)=> item && typeof item === 'object' && !Array.isArray(item)
    ? Object.fromEntries(Object.keys(item).sort().map(key=>[key,item[key]])) : item);
  const personLabel = label => label === 'global' ? '全图' : '人物 ' + label;
  const focusableStep = step => step.task !== 'adjust' || step.controls.length === 1;
  function localStep(step) {
    if (step.task === 'adjust') {
      const values = step.controls.map(({key,value})=> `${CONTROL_LABELS[key]} ${value}`).join('、');
      const mode = step.kind?.startsWith('portrait-') ? '内置人像调整' : '内置调色';
      return {title:values + ' · ' + personLabel(step.targetLabel), engine:mode, text:'以上为本次目标值。'};
    }
    const p = step.params;
    const scope = p.scope === 'person' ? personLabel(p.targetLabel) : (LOCAL_SCOPE[p.scope] ?? '');
    const shadows = p.scope === 'shadows' ? p.shadowPolicy === 'only' ? '仅暗部' : '暗部优先，亮部也可能变化' : scope;
    const task = step.task === 'denoise'
      ? ({balanced:'降噪',luma:'亮度降噪',chroma:'彩噪降噪'})[p.mode]
      : p.mode === 'deblur' ? '轻度去模糊' : '划痕与污点修复';
    const engine = step.task === 'denoise' ? '经典算法：纹理保留降噪' : '经典算法：' + task;
    return {title:task + ' · ' + shadows, engine, text:'强度 ' + p.strength +
      (step.task === 'denoise' ? ' · 保留纹理和边缘' : '')};
  }

  function historyStep(step) {
    if (step.task === 'adjust') return step.kind?.startsWith('portrait-') ? '内置人像调整' : '内置调色';
    if (step.task === 'denoise') return '经典算法：纹理保留降噪 · 强度 ' + step.strength;
    if (step.task === 'restore') {
      return '经典算法：' + (step.mode === 'deblur' ? '轻度去模糊' : '划痕与污点修复') + ' · 强度 ' + step.strength;
    }
    return '本地处理';
  }

  // 诊断只有对应步骤是划痕修复（restore/scratch）且确有可编辑像素时，才可携带同色接触提示；否则丢弃详情并报分析失败。
  const LOCAL_ANALYSIS_FAILED = '未能核对保护范围，请重新预览。';
  function localAdvisoryValid(details, steps) {
    if (!details || typeof details !== 'object' || !Object.hasOwn(details,'advisory')) return true;
    const step = Array.isArray(steps) && Number.isSafeInteger(details.step) ? steps[details.step - 1] : null;
    return details.advisory === 'adjacentContact' && Number.isSafeInteger(details.editable) && details.editable > 0 &&
      step?.task === 'restore' && step.params?.mode === 'scratch';
  }
  function analysisFailed(s) {
    s.showLocalProtection = undefined;
    s.localProblem = {status:'unsupported', code:'ANALYSIS_FAILED', message:LOCAL_ANALYSIS_FAILED, details:null, planSteps:null};
    s.localPreview = null;
    s.localConfirm = null;
  }
  function localError(s, reply, fallback, steps) {
    const details = reply?.details && typeof reply.details === 'object' && !Array.isArray(reply.details) ? reply.details : null;
    if (details && !localAdvisoryValid(details,steps)) { analysisFailed(s); return; }
    s.showLocalProtection = undefined;
    s.localProblem = {status:'unsupported', message:typeof reply?.message === 'string' ? reply.message : fallback,
      details, planSteps:details ? steps : null};
    s.localPreview = null;
    s.localConfirm = null;
  }

  async function submitLocal(s) {
    if (!current(s) || s.busy || s.changingLocal) return;
    const text = s.draft.text;
    const adapter = s.ctx.local;
    forgetRun(s);
    s.plan = s.model = s.result = null;
    s.questions = [];
    s.draft.parsed = false;
    s.hideMarks = true;
    s.message = '';
    s.localPlan = s.localPreview = s.localConfirm = s.localControl = s.localProblem = null;
    s.localRemainder = null;
    if (!adapter || typeof adapter.context !== 'function' || typeof adapter.plan !== 'function') {
      localError(s,null,'当前工作台无法核对本机计划。');
      render(s);
      return;
    }
    if (TEXT_UNDO.test(localText(text))) { confirmLocalControl(s,text,adapter); return; }
    const run = {};
    s.localRun = run;
    s.changingLocal = 'plan';
    s.message = '正在本机核对整条指令…';
    render(s);
    try {
      const context = adapter.context();
      if (!context) throw new Error();
      const refining = TEXT_REFINE.test(localText(text));
      const focusStep = refining && context.previous ? s.localFocus ?? context.focusStep : undefined;
      const localContext = refining ? {...context} :
        {...context,v:s.ctx.state.v,pro:s.ctx.state.pro ?? {}};
      if (focusStep !== undefined) localContext.focusStep = focusStep;
      const expected = window.AIParser.localPlan(text,localContext);
      if (focusStep === undefined && expected.reason === 'ambiguous' && TEXT_STRENGTH.test(localText(text))) {
        const choices = (context.previous?.steps ?? []).map((step,index)=>({step,index})).filter(item=>focusableStep(item.step));
        if (choices.length > 1) {
          s.localProblem = {...expected,message:'请选择要调整的一步。',choices};
          return;
        }
      }
      const candidate = expected.status === 'ready' ? expected.plan : {};
      const input = {text,candidate};
      if (focusStep !== undefined) input.focusStep = focusStep;
      if (!refining) s.localFocus = undefined;
      const reply = await adapter.plan(input);
      if (!current(s) || s.draft.text !== text || s.localRun !== run) { rejectedLate++; return; }
      s.lastDraft = null;
      if (reply?.ok === true && reply.status === 'ready' && expected.status === 'ready' &&
          LOCAL_ID.test(reply.planId) && stablePlan(reply.plan) === stablePlan(expected.plan)) {
        s.localPlan = {id:reply.planId,plan:reply.plan,text};
        s.lastDraft = s.localPlan;
      } else if (reply?.ok === true && ['clarify','conflict','unsupported','empty'].includes(reply.status) &&
          Array.isArray(reply.steps) && !reply.steps.length && !reply.planId && !reply.plan) {
        // 规划阶段的失败诊断同样只能用本句已核对计划中的划痕步骤来核对提示归属；没有计划步骤即丢弃。
        const steps = expected?.status === 'ready' ? expected.plan.steps : null;
        if (reply.details && !localAdvisoryValid(reply.details,steps)) {
          localError(s,reply,'无法核对本机计划，请重新解析。',steps);
        } else s.localProblem = {...reply, planSteps: reply.details ? steps : null};
      } else if (reply?.ok === false) {
        localError(s,reply,'无法核对本机计划，请重新解析。',expected?.status === 'ready' ? expected.plan.steps : undefined);
      } else {
        localError(s,null,'方案与原句、保护项或人物不符，请重新解析。');
      }
    } catch {
      if (current(s) && s.draft.text === text && s.localRun === run) {
        localError(s,null,'本机计划未能核对，请重新解析。');
      }
    } finally {
      if (current(s) && s.localRun === run) {
        s.localRun = null;
        s.changingLocal = null;
        s.message = '';
        render(s);
      }
    }
  }

  function confirmLocalControl(s,text,adapter) {
    const cancelDenoise = localText(text) === '取消刚才的降噪';
    const draft = s.lastDraft;
    const history = adapter.history?.();
    const count = entry => entry?.steps?.filter(step=>step.task === 'denoise').length ?? 0;
    if (cancelDenoise && draft) {
      const denoiseCount = count(draft.plan);
      if (denoiseCount === 1) s.localControl = {kind:'cancel',draft,
        label:draft.plan.steps.length > 1 ? '取消整次预览？其余步骤需重新核对后预览。' : '取消这次降噪预览？'};
      else localError(s,null,denoiseCount > 1 ? '请明确要取消哪一步降噪。' : '当前没有可取消的降噪。');
    } else if (history && Number.isInteger(history.idx) && history.idx === s.baseIdx &&
        (!cancelDenoise || count(history) === 1)) {
      const items = Array.isArray(history.steps) ? history.steps : [];
      s.localControl = {kind:'undo',history,
        label:(draft ? '本次预览尚未应用。放弃预览并' : '') + '撤销「' + history.label + '」？' +
          (items.length > 1 ? '这会撤销同一记录中的全部 ' + items.length + ' 步。' : '')};
    } else localError(s,null,cancelDenoise ? '当前没有可核对的降噪记录。' : '当前没有可撤销的记录。',draft?.plan.steps);
    render(s);
  }

  async function cancelLocal(s,message) {
    if (s.changingLocal === 'apply' || s.changingLocal === 'cancel') return false;
    const pending = s.changingLocal || s.localPlan || s.lastDraft || s.localPreview;
    s.localRun = null;
    s.localPlan = s.localPreview = s.localConfirm = s.localControl = s.localProblem = s.lastDraft = null;
    s.localFocus = undefined;
    if (!pending) { if (current(s)) { s.message = message; render(s); } return true; }
    s.changingLocal = 'cancel';
    s.message = '正在取消…';
    render(s);
    try {
      const result = await s.ctx.local.cancel();
      if (!current(s)) return false;
      if (result?.ok !== true || result?.cancelled !== true) {
        localError(s,result,'无法确认已取消，请先核对历史记录。');
        s.message = '';
        return false;
      }
      s.message = message;
      return true;
    } catch {
      if (current(s)) { localError(s,null,'无法确认已取消，请先核对历史记录。'); s.message = ''; }
      return false;
    } finally {
      if (current(s) && s.changingLocal === 'cancel') { s.changingLocal = null; render(s); }
    }
  }

  async function cancelDenoiseDraft(s,control) {
    if (s.localControl !== control) return;
    const {steps,keepRules} = control.draft.plan;
    if (await cancelLocal(s,'已取消整次预览，照片没有改变。') && current(s) && steps.length > 1) {
      s.localRemainder = {steps:steps.filter(step=>step.task !== 'denoise'),keepRules};
      render(s);
    }
  }

  async function undoLocal(s,control) {
    if (!current(s) || s.changingLocal || stablePlan(s.ctx.local.history?.()) !== stablePlan(control.history)) return;
    if (s.lastDraft && !(await cancelLocal(s,''))) return;
    if (!current(s) || stablePlan(s.ctx.local.history?.()) !== stablePlan(control.history)) return;
    s.localControl = null;
    s.changingLocal = 'undo';
    s.message = '正在撤销整次调整…';
    render(s);
    try {
      const result = await s.ctx.local.undo();
      if (current(s)) s.message = result?.ok === true ? '已撤销整次调整。' : '无法确认已撤销，请核对历史记录。';
    } catch {
      if (current(s)) s.message = '无法确认已撤销，请核对历史记录。';
    } finally { if (current(s)) { s.changingLocal = null; render(s); } }
  }

  function validLocalDetails(details,steps) {
    return Array.isArray(details) && details.length === steps && details.every((d,i)=>
      d?.step === i+1 && Number.isSafeInteger(d.selected) && Number.isSafeInteger(d.editable) &&
      d.editable > 0 && d.selected >= d.editable && d.partial === (d.editable < d.selected));
  }
  async function previewLocal(s) {
    const plan = s.localPlan;
    if (!current(s) || !plan || s.changingLocal || s.draft.text !== plan.text) return;
    const run = {};
    s.localRun = run;
    s.changingLocal = 'preview';
    s.localConfirm = null;
    s.message = '正在预览全部步骤…';
    render(s);
    try {
      const result = await s.ctx.local.preview(plan.id);
      if (!current(s) || s.localRun !== run || s.localPlan !== plan) { rejectedLate++; return; }
      if (result?.ok === true && LOCAL_ID.test(result.previewId) && result.planId === plan.id &&
          stablePlan(result.plan) === stablePlan(plan.plan) && validLocalDetails(result.details,plan.plan.steps.length) &&
          result.details.every(d=>localAdvisoryValid(d,plan.plan.steps))) {
        s.localPreview = result;
        s.showLocalProtection = false;
        s.ctx.local.showProtection?.(false);
        s.message = '全部 ' + plan.plan.steps.length + ' 步已预览。';
      } else {
        s.localPlan = null;
        const illegal = result?.ok === true && Array.isArray(result.details) &&
          !result.details.every(d=>localAdvisoryValid(d,plan.plan.steps));
        if (illegal) analysisFailed(s);
        else localError(s,result,'未生成完整预览，请重新解析。',plan.plan.steps);
        s.message = '';
      }
    } catch {
      if (current(s) && s.localRun === run) {
        s.localPlan = null;
        localError(s,null,'未生成完整预览，请重新解析。');
        s.message = '';
      }
    } finally {
      if (current(s) && s.localRun === run) {
        s.localRun = null;
        s.changingLocal = null;
        render(s);
      }
    }
  }

  async function applyLocal(s) {
    const preview = s.localPreview, plan = s.localPlan;
    if (!current(s) || !s.localConfirm || !plan || !preview || s.changingLocal || s.ctx.broken() ||
        s.draft.text !== plan.text || !validLocalDetails(preview.details,plan.plan.steps.length)) return;
    s.localConfirm = null;
    s.localPreview = s.localPlan = s.lastDraft = null;
    s.changingLocal = 'apply';
    s.message = '正在应用全部步骤…';
    render(s);
    try {
      const result = await s.ctx.local.apply(preview.previewId);
      if (!current(s)) return;
      if (result?.ok === true && result.accepted === true) {
        s.message = '已应用 ' + plan.plan.steps.length + ' 步，合为一条记录。按 ⌘Z 可撤销。';
      } else {
        s.message = '';
        localError(s,result,'还不能确认是否已应用。请先核对历史记录。',plan.plan.steps);
      }
    } catch {
      if (current(s)) {
        s.message = '';
        localError(s,null,'还不能确认是否已应用。请先核对历史记录。');
      }
    } finally { if (current(s)) { s.changingLocal = null; render(s); } }
  }

  function renderLocal(s) {
    if (s.localProblem) {
      const c = card(s.content,s.localProblem.status === 'clarify' ? '还需确认' : '整条指令未执行');
      c.append(note(s.localProblem.message,'warn'));
      for (const {step,index} of s.localProblem.choices ?? []) {
        c.append(button('choose-local-step-'+(index+1),'第 ' + (index+1) + ' 步 · ' + localStep(step).title,()=>{
          s.localFocus = index+1;
          void submitLocal(s);
        }));
      }
      if (s.localProblem.details) addLocalDetails(c,[s.localProblem.details],s,true);
      return;
    }
    if (s.localControl) {
      const c = card(s.content,'确认操作');
      c.append(note(s.localControl.label));
      const labels = s.localControl.draft?.plan.steps.map(step=>localStep(step).title) ??
        s.localControl.history?.steps?.map(historyStep) ?? [];
      if (labels.length > 1) for (const label of labels) c.append(note(label));
      return;
    }
    if (s.localRemainder) {
      const c = card(s.content,'可另行提交的步骤');
      c.append(note('请把要保留的步骤连同保护要求写成新指令，重新核对并预览。'));
      for (const step of s.localRemainder.steps) c.append(note(localStep(step).title));
      if (s.localRemainder.keepRules.length) {
        c.append(note(s.localRemainder.keepRules.map(rule=>LOCAL_KEEP[rule]).join('、')));
      }
      return;
    }
    const plan = s.localPlan.plan;
    const c = card(s.content,'执行计划 · ' + plan.steps.length + ' 步');
    c.append(note('这条指令只在本机解析和处理。'));
    const ordered = el('ol','ai-list');
    plan.steps.forEach((step,i) => {
      const item = el('li');
      const detail = localStep(step);
      item.append(el('h4','',detail.title),note(detail.engine),note(detail.text));
      if (!s.changingLocal && focusableStep(step)) {
        item.append(button('focus-'+(i+1),'调整这步',()=>{
          s.localFocus = i+1;
          setText(s,'再弱一点');
          s.input.focus();
        }));
      }
      ordered.append(item);
    });
    c.append(ordered);
    if (plan.keepRules.length) c.append(note(plan.keepRules.map(rule=>LOCAL_KEEP[rule]).join('、')));
    c.append(note('自动人脸保护始终生效。应用后合为一条记录，可一次撤销。'));
    if (s.localPreview) addLocalDetails(c,s.localPreview.details,s);
  }

  function addLocalDetails(cardNode, details, session, blocked = false) {
    let hasBoxes = false;
    const steps = blocked ? session.localProblem?.planSteps : session.localPlan?.plan?.steps;
    for (const d of details) {
      if (!Number.isSafeInteger(d?.step) || !Number.isSafeInteger(d.editable)) continue;
      const reasons = [
        ['autoFaceOverlapPixels','自动人脸保护覆盖'],['manualBlockedPixels','手绘保护拦截'],
        ['lockedPixels','锁定区域拦截'],['transparentPixels','透明区域拦截'],
        ['semiTransparentBlockedPixels','半透明区域拦截'],
      ].filter(([key])=>Number.isSafeInteger(d[key]) && d[key]>0)
        .map(([key,label])=>label + ' ' + d[key] + ' 像素');
      if (Array.isArray(d.autoFaceBoxes) && d.autoFaceBoxes.length && d.width > 0 && d.height > 0) {
        const locations = new Set();
        for (const box of d.autoFaceBoxes) {
          if (![box?.x,box?.y,box?.w,box?.h].every(Number.isSafeInteger)) continue;
          const column = Math.max(0,Math.min(2,Math.floor((box.x+box.w/2)*3/d.width)));
          const row = Math.max(0,Math.min(2,Math.floor((box.y+box.h/2)*3/d.height)));
          locations.add([['左上','正上','右上'],['左侧','中部','右侧'],['左下','正下','右下']][row][column]);
        }
        if (locations.size) {
          hasBoxes = true;
          reasons.push('保护框位置 ' + [...locations].join('、'));
        }
      }
      if (d.boxesTruncated === true) reasons.push('画面还有其他保护框');
      if (d.reason === 'noContext') reasons.push('缺少可用参考像素或没有可靠可修复点');
      if (d.advisory === 'adjacentContact' && localAdvisoryValid(d,steps)) reasons.push('检测到同色接触的划痕与污点融合区域，自动模式无法可靠分离。建议改用「选区」限定目标，或用「保护笔」锁定无需修改的部位。');
      if (reasons.length || d.partial || d.editable === 0) {
        cardNode.append(note('第 ' + d.step + ' 步 · ' + [...reasons,'可处理 ' + d.editable + ' 像素'].join('，'),'warn'));
      }
    }
    if (hasBoxes && typeof session.ctx.local.showProtection === 'function') {
      const shown = session.showLocalProtection ?? blocked;
      cardNode.append(button('local-protection',shown ? '隐藏标记' : '查看保护范围',()=>{
        session.showLocalProtection = !shown;
        session.ctx.local.showProtection(!shown);
        render(session);
      }),note('虚线框为大致范围，实际保护以像素统计为准。'));
    }
  }

  function localActions(s,row) {
    if (s.changingLocal) {
      if (['plan','preview'].includes(s.changingLocal)) {
        row.append(button('cancel-local','取消运行',()=>cancelLocal(s,'已取消，照片没有改变。')));
      }
      return;
    }
    if (s.localControl) {
      const control = s.localControl;
      row.append(button('return-local','返回',()=>{ s.localControl = null; render(s); }),
        button('confirm-local-control',control.kind === 'undo' ? '确认整次撤销' : '确认取消',
          () => control.kind === 'undo' ? undoLocal(s,control) : cancelDenoiseDraft(s,control)));
      return;
    }
    if (s.localProblem || s.localRemainder) {
      row.append(button('edit-local','修改指令',()=>s.input.focus()));
      return;
    }
    if (!s.localPlan) return;
    row.append(button('cancel-local',s.localPreview ? '取消预览' : '取消',
      ()=>cancelLocal(s,'已取消，照片没有改变。')));
    if (!s.localPreview) {
      row.append(button('preview-local','预览全部',()=>previewLocal(s),{primary:true}));
      return;
    }
    const partial = s.localPreview.details.some(d=>d.partial);
    if (!s.localConfirm) {
      row.append(button('apply-local',partial ? '仅应用可处理区域…' : '应用全部…',
        ()=>{ s.localConfirm = true; render(s); },{primary:true,disabled:s.ctx.broken()}));
      return;
    }
    row.append(button('back-local','返回预览',()=>{ s.localConfirm = null; render(s); }),
      button('confirm-apply-local',partial ? '确认仅应用可处理区域' : '确认应用全部',
        ()=>applyLocal(s),{disabled:s.ctx.broken()}));
  }

  function setText(s, value) {
    if (s.input.value !== value) s.input.value = value;
    const length = Array.from(value).length;
    s.count.textContent = length + ' / ' + LIMIT;
    if (value === s.draft.text) return;
    const cancelPending = ['plan','preview'].includes(s.changingLocal) ||
      !value.trim() && Boolean(s.localPlan || s.lastDraft);
    if (s.localPlan) s.lastDraft = s.localPlan;
    if (s.lastDraft) s.ctx.local?.showProtection?.(false);
    s.localPlan = s.localPreview = s.localProblem = s.localConfirm = s.localControl = null;
    s.localRemainder = null;
    if (!s.changingLocal) forgetRun(s);
    s.draft.text = value;
    s.draft.parsed = false;
    s.draft.resolved = {};
    s.draft.controls.clear();
    s.questions = [];
    s.plan = s.result = s.model = null;
    s.message = length > LIMIT || value.length > 1000 ? '指令超出 500 字，请缩短后再提交。' : '';
    if (cancelPending) {
      void cancelLocal(s,s.message);
      return;
    }
    render(s);
  }

  function resolveFace(s, q, id) {
    if (!current(s) || s.busy || !s.questions.includes(q) ||
        !['ready','clarify'].includes(s.plan?.status) || s.planBinding !== binding(s) ||
        !q.candidateFaces.includes(id)) return;
    s.draft.resolved[q.role === 'remove' ? 'removeFace' : 'subjectFace'] = id;
    if (q.role === 'remove') delete s.draft.resolved.removeBox;
    parse(s, false);
  }

  function renderQuestions(at, s) {
    const c = card(at, '先确认人物与区域');
    for (const q of s.questions) {
      const selection = q.role === 'remove' ? s.draft.resolved.removeFace : s.draft.resolved.subjectFace;
      const hasRegion = q.role === 'remove' && !!s.draft.resolved.removeBox;
      const field = el('fieldset', 'ai-question');
      field.append(el('legend', '', q.prompt));
      const faces = el('div', 'ai-faces');
      for (const id of q.candidateFaces) {
        const face = s.analysis.faces?.find(x => x.label === id);
        const b = button(q.id + '-' + id, id, () => resolveFace(s, q, id), {pressed: selection === id});
        b.setAttribute('aria-label', q.prompt + ' · 人物 ' + id);
        if (face?.thumb && IMAGE.test(face.thumb)) {
          const img = el('img');
          img.alt = '';
          img.src = face.thumb;
          b.prepend(img);
        }
        faces.append(b);
      }
      if (faces.childElementCount) field.append(faces);
      if (q.suggested) field.append(note('建议人物 ' + q.suggested + '，请点选确认。'));
      if (q.role === 'remove' && q.kind === 'confirm_region') {
        const proposed = s.plan.highlights.find(item => item.role === 'remove' && item.faceLabel == null);
        if (proposed && !hasRegion) field.append(button(q.id + '-confirm-region', '确认画面上的消除区域', () => {
          if (!current(s) || s.busy || s.plan?.status !== 'clarify' ||
              !s.questions.includes(q) || s.planBinding !== binding(s)) return;
          s.draft.resolved.removeFace = null;
          s.draft.resolved.removeBox = proposed.box.slice();
          parse(s, false);
        }));
        field.append(button(q.id + '-region', hasRegion ? '重画消除区域' : '在画布框选消除区域', () => {
          s.region = q;
          s.hideMarks = false;
          render(s);
        }, {pressed: s.region === q}));
        if (s.region === q) field.append(note('在画布上拖出消除范围，按 Esc 退出框选。'));
      }
      c.append(field);
    }
  }

  function editRegion(s, step) {
    if (!current(s) || s.busy || s.plan?.status !== 'ready' || !s.plan.steps.includes(step) || s.planBinding !== binding(s)) return;
    const box = s.draft.resolved.removeBox || step.inpaintSpec.regionBox;
    s.region = {step, box: box.slice(), error: ''};
    s.confirmWarn = false;
    s.frame.hidden = true;
    render(s);
    s.content.querySelector('[data-f="ai-region-0"]')?.focus();
  }

  function closeRegion(s) {
    s.region = null;
    s.regionDrag = null;
    s.frame.hidden = !s.frame.firstElementChild;
    render(s);
    s.buttons.querySelector('[data-f="ai-edit-region"]')?.focus();
  }

  function saveRegion(s, box) {
    if (!current(s) || s.busy || s.planBinding !== binding(s)) return;
    const {step} = s.region || {};
    const resolved = {...s.draft.resolved, removeFace: step?.targetLabel ?? null, removeBox: box};
    if (!step) {
      s.draft.resolved = resolved;
      parse(s, false);
      return;
    }
    // Let the parser rebuild the target and intersect it with its existing protection rules.
    try {
      const plan = planFor(s, resolved);
      if (plan.status !== 'ready') {
        s.region.error = plan.conflicts[0] || '当前选框无法用于消除，请调整区域。';
        render(s);
        return;
      }
      s.draft.resolved = resolved;
      parse(s, false, plan);
      s.message = '消除选框已更新，可以重新生成分步预览。';
      updateMessage(s);
      s.buttons.querySelector('[data-f="ai-preview"]')?.focus();
    } catch {
      s.region.error = '无法生成新的消除范围，请重新框选。';
      render(s);
    }
  }

  function regionEditor(at, s) {
    const c = card(at, '调整消除选框');
    c.append(note('在画布重画选框，或输入相对于原图的百分比。保存选框后可以重新预览。'));
    const grid = el('div', 'ai-region-fields');
    const inputs = ['左边距', '上边距', '宽度', '高度'].map((title, i) => {
      const label = el('label', '', title + ' (%)');
      const input = el('input');
      input.type = 'number';
      input.min = i < 2 ? '0' : '1';
      input.max = '100';
      input.step = '0.1';
      input.value = Number((s.region.box[i]*100).toFixed(1));
      input.dataset.f = 'ai-region-' + i;
      input.addEventListener('input', () => {
        s.region.box[i] = input.valueAsNumber / 100;
        draw(s);
      });
      label.append(input);
      grid.append(label);
      return input;
    });
    const row = actions();
    row.append(button('save-region', '保存选框', () => {
      const [x, y, w, h] = s.region.box;
      if (inputs.some(input => !input.value || !Number.isFinite(input.valueAsNumber))
        || x < 0 || y < 0 || w < .01 || h < .01 || x+w > 1.000001 || y+h > 1.000001) {
        s.region.error = '请填入原图范围内的有效百分比，宽和高至少为 1%。';
        render(s);
        return;
      }
      saveRegion(s, s.region.box.slice());
    }, {primary:true}), button('cancel-region', '取消调整', () => closeRegion(s)));
    c.append(grid, row);
    if (s.region.error) {
      const error = note(s.region.error, 'warn');
      error.setAttribute('role', 'status');
      c.append(error);
    }
  }

  function selectionSummary(plan) {
    const targets = plan.highlights.filter(h => h.role !== 'protect' && h.label)
      .map(h => h.role === 'remove' ? (h.faceLabel ? '消除' + h.label : h.label) : h.label);
    if (targets.length) return [...new Set(targets)].join('、');
    return [...new Set(plan.steps.map(x => x.targetLabel).filter(Boolean))]
      .map(x => x === 'global' ? '整张照片' : '人物 ' + x).join('、') || '当前照片';
  }

  function controlKey(step, control) {
    return JSON.stringify([step.id, step.kind, step.targetLabel, control.key]);
  }

  function controlValue(control) {
    if (control.unit === 'EV') {
      const ev = control.value * (control.scale ?? 1);
      return (ev > 0 ? '+' : '') + ev.toFixed(2) + ' EV';
    }
    const fmt = n => String(Number((n * (control.scale ?? 1)).toFixed(2)));
    const suffix = control.unit ? ' ' + control.unit : '';
    return Number.isFinite(control.before)
      ? fmt(control.before) + ' → ' + fmt(control.value) + suffix : fmt(control.value) + suffix;
  }

  function slider(at, s, step, control) {
    const field = el('label', 'ai-slider');
    const heading = el('span', 'ai-slider-heading');
    const output = el('span', 'ai-value');
    const input = el('input');
    input.type = 'range';
    input.dataset.f = 'ai-control-' + step.id + '-' + control.key;
    input.min = control.min;
    input.max = control.max;
    input.step = control.step;
    input.value = control.value;
    input.setAttribute('aria-label', control.label);
    input.disabled = s.busy || !!s.region || control.explicit;
    function display() {
      output.textContent = controlValue(control);
      input.setAttribute('aria-valuetext', output.textContent);
    }
    display();
    input.addEventListener('input', () => {
      if (s.busy || s.region || control.explicit || !current(s) || s.planBinding !== binding(s)) return;
      const value = input.valueAsNumber;
      if (!Number.isFinite(value) || value === control.value) return;
      control.value = value;
      s.draft.controls.set(controlKey(step, control), value);
      display();
      if (s.done.length || s.failure) {
        forgetRun(s);
        s.message = '数值已更新，请重新生成预览。';
        refreshSteps(s);
        refreshActions(s);
        updateMessage(s);
        draw(s);
      }
    });
    heading.append(el('span', '', control.label), output);
    field.append(heading, input);
    at.append(field);
  }

  function stepsCard(at, s) {
    const c = card(at, '分步计划');
    const list = el('ol', 'ai-steps');
    for (const [index, step] of s.plan.steps.entries()) {
      const item = el('li', 'ai-step');
      const top = el('div', 'ai-step-title');
      const state = el('span', 'ai-state');
      state.dataset.aiStep = step.id;
      top.append(el('strong', '', step.title), state);
      item.append(top);
      if (step.controls.length) for (const o of step.controls) slider(item, s, step, o);
      else if (step.description) item.append(note(step.description));
      const result = s.done[index] || (s.failure?.index === index ? s.failure : null);
      if (result?.warnings?.length) {
        const warnings = el('ul', 'ai-list ai-step-warnings');
        warnings.setAttribute('aria-label', '消除预览告警');
        for (const message of result.warnings) warnings.append(el('li', '', message));
        item.append(warnings);
      }
      if (result?.usedPersonMask === true) item.append(note('已使用本机人物分割辅助圈选。'));
      if (result?.usedPersonMask === false) item.append(note('本次仅使用局部选区，未采用人物分割扩选。'));
      list.append(item);
    }
    c.append(list);
    refreshSteps(s, list);
  }

  function refreshSteps(s, at = s.content) {
    at.querySelectorAll('[data-ai-step]').forEach((node, i) => {
      const done = s.done[i];
      const error = s.failure?.index === i ? s.failure : null;
      const status = done ? (done.warnings.length ? 'warn' : 'done') : error ? error.kind : s.busy && i === s.done.length ? 'running' : 'waiting';
      node.dataset.state = status;
      node.textContent = ({
        done: '已预览', warn: '消除需核对', blocked: '已阻止', timeout: '已超时', error: '失败', running: '处理中', waiting: '待预览',
      })[status];
    });
  }

  function updateMessage(s) {
    const notices = [];
    if (s.analyzing) notices.push('正在本机识别人物…');
    if (s.analysisError) notices.push('人物识别失败，原句已保留。可以重试识别或改用手动调整。');
    if (s.ctx.broken()) notices.push('当前工程为只读，可以查看预览，无法应用修改。');
    if (s.failure) notices.push('第 ' + (s.failure.index + 1) + ' 步：' + s.failure.message);
    if (s.busy && hasWarnings(s)) notices.push('消除效果需核对，详情见分步计划。');
    if (s.message) notices.push(s.message);
    const text = notices.join(' ');
    if (s.notice.textContent !== text) s.notice.textContent = text;
    s.notice.hidden = !text;
    s.notice.classList.toggle('ai-warn', !!s.failure || hasWarnings(s) || s.analysisError || s.ctx.broken());
  }

  function hasWarnings(s) {
    return s.done.some(step => step.warnings.length);
  }

  function safePrefix(s) {
    const firstWarning = s.done.findIndex(step => step.warnings.length);
    return firstWarning < 0 ? s.done.length : firstWarning;
  }

  function canApplyAll(s) {
    return !s.failure && s.done.length === s.plan.steps.length && s.done.every(step => step.hasPreview);
  }

  function refreshActions(s) {
    const row = s.buttons;
    row.replaceChildren();
    if (s.busy) {
      row.append(button('cancel', '取消运行', () => cancel(s, '已取消运行，画布恢复至已提交状态。')));
      return;
    }
    if (s.region) return;
    if (s.localPlan || s.localProblem || s.localControl || s.localRemainder || s.changingLocal) { localActions(s,row); return; }
    const ready = s.plan?.status === 'ready' && s.plan.steps.length > 0;
    const complete = ready && canApplyAll(s);
    const warning = hasWarnings(s);
    const broken = s.ctx.broken();
    const inpaint = s.plan?.steps.find(step => step.kind === 'inpaint-remove');
    const discard = () => button('discard', '放弃全部', () => cancel(s, '已放弃预览，画布恢复至已提交状态。'));
    if (s.failure || warning) {
      if (s.model && s.failure) {
        row.append(button('retry', '重新生成全部预览', () => start(s), {primary:true}), discard());
        return;
      }
      if (s.failure && s.failure.kind !== 'blocked') row.append(button('retry', '仅重试第 ' + (s.failure.index+1) + ' 步',
        () => start(s, true), {primary:!warning}));
      const k = s.model ? 0 : safePrefix(s);
      if (k) row.append(button('apply-prefix', k === 1 ? '仅保留第 1 步并应用' : '仅保留前 ' + k + ' 步并应用',
        () => apply(s, true), {primary:warning, disabled:broken}));
      if (warning || s.failure?.kind === 'blocked') row.append(button('manual-repair', '前往手动补选 / 修补', () => switchMode(s, 'portrait')));
      row.append(discard());
      if (inpaint) row.append(button('edit-region', '调整消除选框', () => editRegion(s, inpaint)));
      if (warning && complete && !s.confirmWarn) {
        row.append(button('apply', '核对预览后仍要应用全部…', () => {
          s.confirmWarn = true;
          render(s);
          s.buttons.querySelector('[data-f="ai-back-confirm"]')?.focus();
        }, {disabled:broken}));
      }
      if (warning && complete && s.confirmWarn) {
        const confirm = el('div', 'ai-confirm');
        const choices = actions();
        choices.append(button('back-confirm', '返回预览', () => {
          s.confirmWarn = false;
          render(s);
          s.buttons.querySelector('[data-f="ai-apply"]')?.focus();
        }), button('confirm-apply', '已核对，确认应用全部', () => apply(s), {disabled:broken}));
        confirm.append(note('请检查是否残留人物轮廓或背景模糊。确认后会把含告警的消除步骤一并写入。', 'warn'), choices);
        row.append(confirm);
      }
      return;
    }
    if (s.plan?.status === 'clarify') return;
    row.append(button('preview', '生成分步预览', () => start(s), {primary: !complete, disabled: !ready || complete}));
    row.append(button('apply', '应用本次指令（合为一步）', () => apply(s),
      {primary: complete, disabled: !complete || broken}));
    if (inpaint) row.append(button('edit-region', '调整消除选框', () => editRegion(s, inpaint)));
    if (s.done.length) row.append(discard());
  }

  function render(s) {
    if (!current(s)) return;
    const focused = s.ctx.panel.contains(document.activeElement) ? document.activeElement.dataset.f : null;
    const scroll = s.ctx.panel.scrollTop;
    s.content.replaceChildren();
    const {plan} = s;
    if (s.localPlan || s.localProblem || s.localControl || s.localRemainder) renderLocal(s);
    if (s.result) s.content.append(window.AICenter.resultView(s.result));
    if (s.analysisError) {
      const c = card(s.content, '人物识别');
      c.append(button('retry-analysis', '重试识别', () => recognize(s)));
      fallback(c, s, [{mode:'portrait', label:'前往人像手调'}, {mode:'color', label:'前往调色手调'}]);
    }
    if (plan?.status === 'clarify') {
      renderQuestions(s.content, s);
    }
    if (plan?.status === 'ready') {
      if (s.region?.step) regionEditor(s.content, s);
      const c = card(s.content, '确认指令');
      c.append(note('作用对象 · ' + selectionSummary(plan)));
      if (s.questions.length && !s.busy) c.append(button('choose-again', '重新选择人物', () => parse(s, true)));
      c.append(el('h4', '', '保持项'));
      const keeps = el('ul', 'ai-list');
      for (const keep of plan.keeps) keeps.append(el('li', '', keep.label));
      c.append(keeps, note(s.model ? '方案需本机预览并确认，照片留在本机。' : '本地规则生成编辑步骤。'));
      stepsCard(s.content, s);
    } else if (plan && plan.status !== 'clarify') {
      const headings = { conflict: '指令有冲突', unsupported: '本地解析无法执行', no_face: '未找到可用人物', empty: '请输入指令' };
      const c = card(s.content, headings[plan.status]);
      for (const message of [...plan.conflicts, ...plan.unsupported]) c.append(note(message, 'warn'));
      fallback(c, s, plan.fallbackModes);
    } else if (!plan && s.message && s.draft.parsed && !s.analyzing && !s.analysisError) {
      fallback(s.content, s, [{mode:'portrait', label:'前往人像手调'}, {mode:'color', label:'前往调色手调'}]);
    }
    renderCapabilities(s);
    updateMessage(s);
    refreshActions(s);
    draw(s);
    s.ctx.panel.scrollTop = scroll;
    if (focused && !s.ctx.panel.contains(document.activeElement)) {
      const replacement = s.ctx.panel.querySelector('[data-f="' + CSS.escape(focused) + '"]:not(:disabled)');
      const actionFocus = /^ai-(preview|apply|apply-prefix|retry|cancel|discard)$/.test(focused);
      (replacement || (actionFocus ? s.buttons.querySelector('button:not(:disabled)') : null))?.focus({preventScroll:true});
    }
  }

  function renderCapabilities(s) {
    const {capability, plan} = s;
    const caps = plan?.capabilities;
    if (s.caps === caps && capability.firstChild) return;
    s.caps = caps;
    const spec = window.AIParser.localSpec;
    capability.replaceChildren(
      note('本地规则在离线状态下可用。降噪、修复和微调只在本机处理。'),
      note('降噪和照片修复当前提供离线经典算法，暂无达标可分发本地模型。'),
      note(`降噪和修复强度 ${spec.min}–${spec.max}，轻 ${spec.light}、中 ${spec.medium}、强 ${spec.strong}。请注明全图、暗部、所选区域或明确的人物。`),
      note('启用外部文字模型后，仅符合条件的旧版指令可在点击「解析指令」时提交文字、人物编号和调色值。')
    );
    for (const [key, label] of [['supported', '当前支持'], ['limits', '当前边界']]) {
      if (!caps?.[key]?.length) continue;
      const list = el('ul', 'ai-list');
      for (const item of caps[key]) list.append(el('li', '', item));
      capability.append(el('h4', '', label), list);
    }
  }

  function compile(s, count) {
    if (!current(s) || s.plan?.status !== 'ready' || s.planBinding !== binding(s)) {
      throw new TypeError('照片、修订或人物框已变化，请重新解析。');
    }
    return window.AIParser.compileSteps({
      baseState: s.ctx.state, steps: s.plan.steps.slice(0, count), analysis: s.analysis,
    });
  }

  async function preview(s, index, usable) {
    const step = s.plan.steps[index];
    const final = compile(s, index + 1);
    let result;
    let usedPersonMask;
    const warnings = [];
    if (step.kind === 'inpaint-remove') {
      const req = final.inpaintRequests.find(item => item.stepId === step.id);
      if (!req) throw new Error('未能生成消除区域。');
      result = await s.ctx.previewInpaint({
        v: req.vBefore, pro: req.proBefore,
        target: req.target, protect: req.protect, protectPoints: req.protectPoints,
        allowFaces: req.allowFaces, usePersonMask: !!req.usePersonMask,
      });
      if (!usable()) return null;
      usedPersonMask = result?.usedPersonMask;
      if (Array.isArray(result?.warnings)) {
        for (const warning of result.warnings) {
          if (typeof warning === 'string' && warning.trim()) warnings.push(warning.trim());
        }
      }
      if (result?.blocked) return {blocked: true, reason: result.reason, warnings, usedPersonMask};
      if (!warnings.length && (result?.reliable === false || (req.usePersonMask && usedPersonMask === false))) {
        warnings.push('无法确认整人已被覆盖或背景已可靠补齐，请检查人物轮廓与背景。');
      }
    } else {
      result = await s.ctx.previewStep(final.v, final.pro);
    }
    if (!usable()) return null;
    const output = {final, warnings, usedPersonMask, partial: !!result?.partialOverlap};
    try {
      if (!IMAGE.test(result?.src || '')) throw new Error('没有收到可显示的本地预览。');
      const image = el('img');
      image.alt = '中文指令 · 第 ' + (index + 1) + ' 步预览';
      image.draggable = false;
      image.src = result.src;
      await image.decode();
      return {...output, image};
    } catch (error) {
      if (!warnings.length) throw error;
      warnings.push('没有可核对的候选图，此次无法应用全部步骤。');
      return output;
    }
  }

  function limited(s, run, index) {
    let finished = false;
    let timer;
    let abort;
    const stop = new Promise(resolve => {
      abort = resolve;
      timer = setTimeout(() => { finished = true; resolve({timeout: true}); }, s.ctx.stepTimeoutMs || 15000);
    });
    run.wait = {cancel() {
      finished = true;
      clearTimeout(timer);
      abort(null);
    }};
    const usable = () => !finished && running(s, run);
    const task = Promise.resolve().then(() => usable() ? preview(s, index, usable) : null).then(
      result => {
        if (finished || !running(s, run)) { rejectedLate++; return null; }
        return result;
      },
      error => {
        if (finished || !running(s, run)) { rejectedLate++; return null; }
        return {failed: true, error};
      },
    );
    return Promise.race([task, stop]).finally(() => {
      finished = true;
      clearTimeout(timer);
      run.wait = null;
    });
  }

  async function start(s, retry = false) {
    if (!current(s) || s.busy || s.plan?.status !== 'ready' || !s.plan.steps.length) return;
    if (!retry) forgetRun(s);
    else s.failure = null;
    s.confirmWarn = false;
    const run = newRun(s);
    s.busy = true;
    s.hideMarks = true;
    s.message = '';
    render(s);
    for (let i = s.done.length; i < s.plan.steps.length; i++) {
      const output = await limited(s, run, i);
      if (!running(s, run) || !output) return;
      if (output.timeout || output.failed || output.blocked) {
        const kind = output.timeout ? 'timeout' : output.blocked ? 'blocked' : 'error';
        const message = output.timeout ? '本机预览超时。' : output.blocked
          ? (typeof output.reason === 'string' && output.reason.trim()) || '目标完全落在保护区内，已阻止消除。'
          : '本机预览失败。' + (output.error?.message || '');
        s.failure = {index: i, kind, message, warnings: output.warnings, usedPersonMask: output.usedPersonMask};
        if (s.model) {
          s.done = [];
          s.frame.replaceChildren();
          s.frame.hidden = true;
        }
        s.message = s.done.length ? '画布保留前 ' + s.done.length + ' 步预览。' : '画布仍为已提交状态。';
        break;
      }
      const {image, ...status} = output;
      s.done.push({...status, hasPreview: !!image});
      if (image) {
        s.frame.replaceChildren(image);
        s.frame.hidden = false;
        syncClip(s);
      }
      if (status.warnings.length) render(s);
      else refreshSteps(s);
    }
    if (!running(s, run)) return;
    s.busy = false;
    if (hasWarnings(s)) {
      const warning = '消除效果需核对，人物可能有残留，背景也可能模糊。详情见分步计划。';
      s.message = s.failure ? s.message + ' ' + warning : warning;
      if (s.done.some(step => step.partial)) s.message += ' 已避开保护区。';
    } else if (!s.failure) {
      s.message = s.done.some(step => step.partial)
        ? '分步预览完成。消除已自动避开保护区，确认后才写入历史。'
        : '分步预览完成。确认后将作为一条记录写入历史。';
    }
    render(s);
  }

  function apply(s, prefix = false) {
    if (!current(s) || s.ctx.broken() || s.busy || s.plan?.status !== 'ready' || (prefix && s.model)) return;
    const warning = hasWarnings(s);
    if (s.region || (prefix ? !s.failure && !warning : !canApplyAll(s) || (warning && !s.confirmWarn))) return;
    const index = prefix ? safePrefix(s) - 1 : s.done.length - 1;
    const result = s.done[index];
    if (!result) return;
    s.busy = true;
    refreshActions(s);
    try {
      const summary = prefix
        ? s.plan.steps.slice(0, index + 1).map(step => step.title).join('，').slice(0, 48)
        : s.plan.summary;
      const verified = compile(s, index + 1);
      if (JSON.stringify(verified) !== JSON.stringify(result.final)) {
        forgetRun(s);
        s.message = '当前修改与已核对的预览不一致，请重新预览。';
        render(s);
        return;
      }
      const accepted = s.ctx.commit('AI指令：' + summary, verified.pro, verified.v);
      if (accepted) {
        forgetRun(s);
        s.marks.replaceChildren();
        s.hideMarks = true;
        s.plan = null;
        s.draft.parsed = false;
        s.draft.controls.clear();
        s.message = '已应用指令，可撤销整次修改。';
      } else {
        s.message = '未能写入修改。预览仍保留，可以重试或放弃。';
      }
    } catch (error) {
      if (error instanceof TypeError) {
        forgetRun(s);
        s.message = '照片、修订或人物框已变化，请重新解析。';
      } else s.message = '写入修改失败。预览仍保留，可以重试或放弃。';
    }
    s.busy = false;
    render(s);
  }

  function boxPoints(box) {
    const [x, y, w, h] = box;
    return [[x, y], [x+w, y], [x+w, y+h], [x, y+h]];
  }

  function paintBox(s, svg, box, role, label, pick) {
    if (!Array.isArray(box) || box.length !== 4 || !box.every(Number.isFinite)) return;
    const pro = s.ctx.state.pro;
    const [x, y, w, h] = s.ctx.geometry.cropOf(pro);
    const points = boxPoints(box).map(point => s.ctx.geometry.forward(point, s.ctx.p, pro))
      .map(point => point && [(point[0]-x)/w, (point[1]-y)/h]);
    if (points.some(point => !point)) return;
    const minX = Math.min(...points.map(p => p[0])), maxX = Math.max(...points.map(p => p[0]));
    const minY = Math.min(...points.map(p => p[1])), maxY = Math.max(...points.map(p => p[1]));
    if (maxX < 0 || maxY < 0 || minX > 1 || minY > 1) return;
    const poly = document.createElementNS(SVG, 'polygon');
    poly.setAttribute('points', points.map(p => p.map(n => n*1000).join(',')).join(' '));
    poly.setAttribute('vector-effect', 'non-scaling-stroke');
    poly.dataset.role = role;
    if (pick) {
      poly.classList.add('ai-pick');
      poly.addEventListener('click', pick);
    }
    svg.append(poly);
    if (!label) return;
    const tag = el('span', 'ai-mark-label', label);
    tag.dataset.role = role;
    tag.style.left = Math.min(.93, Math.max(0, minX)) * 100 + '%';
    tag.style.top = Math.min(.93, Math.max(0, minY)) * 100 + '%';
    s.marks.append(tag);
  }

  function dragRegion(s, event) {
    const g = s.ctx.geometry;
    const bounds = s.marks.getBoundingClientRect();
    if (!bounds.width || !bounds.height) return null;
    const [x, y, w, h] = g.cropOf(s.ctx.state.pro);
    const pos = g.inverse(x+(event.clientX-bounds.left)/bounds.width*w, y+(event.clientY-bounds.top)/bounds.height*h,
      s.ctx.p, s.ctx.state.pro);
    return pos?.map(n => Math.max(0, Math.min(1, n)));
  }

  function regionBox(start, end) {
    return [Math.min(start[0], end[0]), Math.min(start[1], end[1]), Math.abs(end[0]-start[0]), Math.abs(end[1]-start[1])];
  }

  function regionEvents(s) {
    s.marks.addEventListener('pointerdown', event => {
      if (!s.region || event.button !== 0) return;
      const point = dragRegion(s, event);
      if (!point) return;
      s.regionDrag = {id: event.pointerId, start: point, end: point};
      s.marks.setPointerCapture(event.pointerId);
      event.preventDefault();
    });
    s.marks.addEventListener('pointermove', event => {
      if (s.regionDrag?.id !== event.pointerId) return;
      s.regionDrag.end = dragRegion(s, event) || s.regionDrag.end;
      draw(s);
    });
    s.marks.addEventListener('pointerup', event => {
      if (s.regionDrag?.id !== event.pointerId) return;
      const {start, end} = s.regionDrag;
      s.regionDrag = null;
      const box = regionBox(start, dragRegion(s, event) || end);
      if (box[2] < .01 || box[3] < .01) { draw(s); return; }
      if (s.region?.step) {
        s.region.box = box;
        s.region.error = '';
        render(s);
      } else saveRegion(s, box);
    });
    s.marks.addEventListener('pointercancel', () => { s.regionDrag = null; draw(s); });
  }

  function draw(s) {
    s.marks.replaceChildren();
    s.marks.classList.toggle('ai-region', !!s.region);
    if (!s.plan || s.busy || (!s.region && (s.hideMarks || (!s.plan.highlights.length && s.plan.status !== 'clarify')))) return;
    const svg = document.createElementNS(SVG, 'svg');
    svg.setAttribute('viewBox', '0 0 1000 1000');
    svg.setAttribute('preserveAspectRatio', 'none');
    s.marks.append(svg);
    for (const mark of s.plan.highlights) {
      if (s.region?.step && mark.role === 'remove') continue;
      const label = mark.faceLabel && mark.role === 'remove' ? '消除 ' + mark.faceLabel : mark.faceLabel || mark.label;
      paintBox(s, svg, mark.box, mark.role, label);
    }
    if (s.plan.status === 'clarify' && !s.region) {
      const q = s.plan.clarifications[0];
      for (const id of q?.candidateFaces || []) {
        const face = s.analysis.faces?.find(item => item.label === id);
        if (face) paintBox(s, svg, face.box, q.role, id, () => resolveFace(s, q, id));
      }
    }
    if (s.regionDrag) paintBox(s, svg, regionBox(s.regionDrag.start, s.regionDrag.end), 'remove', '');
    else if (s.region?.step && s.region.box[2] > 0 && s.region.box[3] > 0) {
      paintBox(s, svg, s.region.box, 'remove', '调整后的选框');
    }
  }

  function syncClip(s) {
    s.frame.style.clipPath = s.effect?.style.clipPath || '';
  }

  function inputPanel(s) {
    const c = card(s.root);
    const label = el('label', 'ai-input-label', '用中文描述想调整的内容');
    s.input = el('textarea');
    s.input.dataset.f = 'ai-text';
    s.input.rows = 3;
    s.input.value = s.draft.text;
    s.input.placeholder = '例如：先减少噪点再增加对比度10';
    s.input.addEventListener('keydown', event => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'z') event.stopPropagation();
    });
    s.input.addEventListener('input', () => setText(s, s.input.value));
    const row = actions();
    s.count = el('span', 'ai-count', Array.from(s.draft.text).length + ' / ' + LIMIT);
    row.append(button('parse', '解析指令', () => submit(s), {primary: true}),
      button('local-rules', '用本地规则', () => window.AIParser.localOnly(s.draft.text) ? submitLocal(s) : (s.localPlan || s.lastDraft ? cancelLocal(s,'').then(ok=>{ if (ok) parse(s,true); }) : parse(s,true))),
      button('center', '接入设置', () => s.ctx.openCenter()),
      button('clear', '清空', () => {
        setText(s, '');
        s.message = '';
        updateMessage(s);
        s.input.focus();
      }), s.count);
    const examples = actions();
    examples.classList.add('ai-examples');
    EXAMPLES.forEach((example, i) => examples.append(button('example-' + (i+1), example, () => {
      setText(s, example);
      s.input.focus();
    })));
    label.append(s.input);
    c.append(label, row, el('h4', '', '试试这些指令'), examples);
  }

  function mount(ctx) {
    if (session?.ctx.p === ctx.p && session.baseIdx === ctx.baseIdx && session.ctx.history === ctx.history
      && session.ctx.projectEpoch === ctx.projectEpoch && session.ctx.photoEl === ctx.photoEl
      && session.ctx.panel === ctx.panel) {
      const before = binding(session);
      session.ctx = ctx;
      if (ctx.analysis && !ctx.analysis._compact) session.analysis = ctx.analysis;
      if (before !== binding(session)) {
        if (session.localPlan || session.lastDraft || session.changingLocal) void cancelLocal(session,'');
        forgetRun(session);
        session.plan = session.model = session.result = null;
        session.questions = [];
        session.draft.resolved = {};
        session.draft.controls.clear();
        session.message = '照片或人物框已变化，请重新解析。';
      }
      if (!ctx.panel.contains(session.root)) ctx.panel.replaceChildren(session.root);
      render(session);
      return;
    }
    leave();
    let draft = drafts.get(ctx.p);
    if (!draft) {
      draft = {text:'', parsed:false, resolved:{}, controls:new Map(), details:false};
      drafts.set(ctx.p, draft);
    }
    if (draft.baseIdx !== ctx.baseIdx || draft.history !== ctx.history || draft.epoch !== ctx.projectEpoch) {
      draft.parsed = false;
      draft.resolved = {};
      draft.controls.clear();
      draft.baseIdx = ctx.baseIdx;
      draft.history = ctx.history;
      draft.epoch = ctx.projectEpoch;
    }
    const s = {
      ctx, photoId: ctx.p.id, baseIdx: ctx.baseIdx, history: ctx.history, projectEpoch: ctx.projectEpoch, draft,
      analysis: ctx.analysis?._compact ? null : ctx.analysis || null, analysisId: 0,
      root: el('div', 'ai-panel'), notice: el('p', 'ai-note ai-notice'), content: el('div', 'ai-content'),
      buttons: actions(), frame: el('div', 'ai-frame'), marks: el('div', 'ai-marks'), done: [], questions: [],
    };
    session = s;
    void window.AICenter.read();
    s.root.append(el('h2', '', 'AI 中文指令'));
    inputPanel(s);
    s.notice.setAttribute('role', 'status');
    s.notice.setAttribute('aria-atomic', 'true');
    s.details = el('details', 'ai-card ai-details');
    s.details.open = draft.details;
    s.details.addEventListener('toggle', () => { draft.details = s.details.open; });
    s.capability = el('div');
    s.details.append(el('summary', '', '本地解析能力与边界'), s.capability);
    s.buttons.classList.add('ai-footer');
    s.root.append(s.notice, s.buttons, s.content, s.details);
    ctx.panel.replaceChildren(s.root);
    s.frame.hidden = true;
    s.marks.setAttribute('aria-hidden', 'true');
    ctx.photoEl.append(s.frame, s.marks);
    s.effect = ctx.photoEl.querySelector('.effect');
    if (s.effect) {
      s.observer = new MutationObserver(() => syncClip(s));
      s.observer.observe(s.effect, {attributes: true, attributeFilter: ['style']});
    }
    regionEvents(s);
    s.escape = event => {
      if (event.key !== 'Escape' || event.isComposing || !current(s)) return;
      if (s.localControl || s.localConfirm) { s.localControl = s.localConfirm = null; render(s); }
      else if (s.localPlan || s.lastDraft || ['plan','preview'].includes(s.changingLocal)) void cancelLocal(s,'已取消，照片没有改变。');
      else if (s.region) closeRegion(s);
      else if (s.confirmWarn) { s.confirmWarn = false; render(s); }
      else if (s.busy || s.done.length || s.failure) cancel(s, '已放弃预览，画布恢复至已提交状态。');
      else return;
      event.preventDefault();
    };
    document.addEventListener('keydown', s.escape);
    if (s.analysis && draft.parsed) parse(s, false);
    else if (!s.analysis) recognize(s);
    else render(s);
  }

  function leave() {
    if (!session) return;
    const s = session;
    session = null;
    if (s.changingLocal !== 'apply' && (s.localPlan || s.lastDraft || s.changingLocal)) {
      void Promise.resolve().then(() => s.ctx.local?.cancel()).catch(() => {});
    }
    forgetRun(s);
    s.observer?.disconnect();
    document.removeEventListener('keydown', s.escape);
    s.frame.remove();
    s.marks.remove();
  }

  function painted() {
    if (!session || !current(session)) return;
    syncClip(session);
    draw(session);
  }

  function invalidate() {
    if (!session) return;
    if (session.localPlan || session.lastDraft || session.changingLocal) void cancelLocal(session,'');
    else cancel(session,'');
  }

  window.AIUI = Object.freeze({mount, leave, invalidate, painted, stats: () => ({rejectedLate})});
})();
