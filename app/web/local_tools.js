/* 本地AI：选区和候选只驻内存，应用由原生单票事务提交。 */
(() => {
  'use strict';

  const MODELS = {
    remove: {id:'migan-512-fp16', task:'智能消除', name:'MI-GAN-512 FP16',
      source:'Picsart MI-GAN 2b793c5ece43f4253e32d4afc257120a5deed6f5 / andraniksargsyan/migan 406830d0fa60666da0071c342ad2fbc8f30c5c64',
      quality:'格纹和长细线仍可能出现伪纹。',
      explanation:'Repair 用周围的颜色和纹理补上小物，复杂纹理可能变模糊。MI-GAN 会推测背景，格纹和长细线仍可能出现伪纹。'},
    upscale: {id:'espcn-3x-fp16', task:'高清放大', name:'ESPCN 3× FP16',
      source:'onnxmodelzoo/super-resolution-10 395472c4b6b92f788357237983d83fd913cfe7e3',
      quality:'ESPCN 仅支持 3×，采用与 Lanczos 的相位校准保边亮度融合，平滑区颗粒已压低。',
      explanation:'Lanczos 按原有像素放大，不能找回丢失的细节。ESPCN 尝试增强细节。'},
  };
  const MODEL_TASKS = Object.keys(MODELS);
  const TASK_NAMES = {remove:'智能消除',upscale:'高清放大',denoise:'降噪',restore:'照片修复'};
  const NO_MODEL = '当前提供离线经典算法，暂无达标可分发本地模型';
  const NEW_TASKS = ['denoise','restore'];
  const TASKS = Object.keys(TASK_NAMES);
  const localSpec = () => {
    const spec=window.AIParser?.localSpec;
    return spec?.min===0 && spec.max===100 && spec.light===20 && spec.medium===50 &&
      spec.strong===80 && spec.defaultStrength===50 && spec.step===10 &&
      spec.denoiseModes?.join() === 'balanced,luma,chroma' && spec.restoreModes?.join() === 'deblur,scratch' &&
      spec.scopes?.join() === 'full,shadows,selection,person,background' ? spec : null;
  };
  const ENGINES = {
    'denoise-v1': {task:'denoise',engine:'classic',label:()=> '经典算法：纹理保留降噪'},
    'deblur-v1': {task:'restore',engine:'classic',label:()=> '经典算法：轻度去模糊'},
    'scratch-v1': {task:'restore',engine:'classic',label:()=> '经典算法：划痕与污点修复'},
    'repair-v1': {task:'remove', engine:'classic', label:()=> '经典算法：基础消除 Repair'},
    'lanczos3-v1': {task:'upscale', engine:'classic', label:s=> '经典算法：经典插值 Lanczos '+s+'×'},
    'migan-512-fp16': {task:'remove', engine:'model', label:()=> '本地模型：MI-GAN-512 FP16'},
    'espcn-3x-fp16': {task:'upscale', engine:'model', label:()=> '本地模型：ESPCN 3× FP16'},
  };
  const RESEARCH = '仅本机非商业研究验证，商用许可待核查。';
  const HIGH_DEPTH = '本地AI 只处理 8 位 sRGB 照片。暂不支持 16 位 PNG/TIFF、HEIC、RAW 或广色域照片。';
  const READ_ONLY = '当前工程暂不可编辑，请等工程载入完成或重新打开工程。';
  const UNKNOWN = '无法确认安装状态，请刷新后重试。';
  const UNLOADED = '当前选中的模型已卸载。请重新导入，或改用经典算法预览。';
  const ONLY_3X = 'ESPCN 仅支持 3×。需要 2× 或 4× 时，请选择经典算法。';
  const STATUS = {missing:'未安装 · 可直接用经典算法', installed:'已安装可用', invalid:'已损坏 · 需先卸载重装',
    unsupported:'当前设备不兼容', loading:'正在读取安装状态…', unknown:UNKNOWN};
  const MODEL_STATES = new Set(['missing','installed','invalid','unsupported']);
  const FALLBACK = new Set(['MODEL_MISSING','MODEL_INVALID','TIMEOUT','WORKER_EXIT','RESOURCE']);
  const WARNINGS = new Map([
    ['透明边缘使用经典插值','transparent-edge'],
    ['该图的模型增强未产生可见变化，预览像素与 Lanczos 一致','lanczos-identical'],
  ]);
  const ERRORS = {
    MODEL_MISSING:'这个模型尚未安装。', MODEL_INVALID:'模型校验未通过，请核对安装状态。',
    UNSUPPORTED:'当前处理方式不适用于这张照片或这组编辑。',
    ISOLATION:'无法确认离线进程的安全状态，本次处理已停止。', TIMEOUT:'处理超时。', WORKER_EXIT:'离线进程意外退出。',
    RESOURCE:'当前可用资源不足。请释放内存或存储空间后再试。',
    STORAGE:'无法保存结果。请检查可用空间和写入权限。', STALE:'照片或记录已变化，请核对当前画面。',
    EMPTY_SELECTION:'目标全部被擦除或保护，请重新绘制。', NO_CONTEXT:'选区周围没有可参考的背景。请缩小目标范围后再试。',
    HIGH_DEPTH, LIMIT:'当前数据超出处理上限。', BUSY:'上一项本地操作尚未结束。',
    CANCELLED:'已取消，照片没有改变。', ASSET_INVALID:'这一步的本地结果文件损坏，无法显示。可回到之前的步骤继续编辑。',
    INVALID:'本地处理未完成，请核对后重新预览。', EXPIRED:'预览已过期，请重新预览。',
    COPY_REQUIRED:'请另存副本保留原工程。旧版 0.8.0/0.8.1 无法编辑新版历史。',
    ANALYSIS_FAILED:'未能核对保护范围，请重新预览。',
    RELEASE:'无法确认上一项本地操作已释放。请重试。',
  };
  const IMPORT_REASONS = {
    untrusted:['校验未通过','影简不支持这个模型包或版本。请核对模型和版本。','choose'],
    missingFiles:['校验未通过','缺少模型或许可文件。请重新解包后再选。','choose'],
    mismatch:['校验未通过','文件可能已损坏或被改动。请重新解包完整的受信模型包。','choose'],
    structure:['校验未通过','文件夹含有不允许的内容。请使用完整、未改动的模型包。','choose'],
    restricted:['无法读取这个位置','请选择本机可读取的真实文件夹，不要选替身或网络位置。','choose'],
    scanLimit:['未能检查全部文件夹','请直接选择单个模型文件夹，或只放模型包的上一级文件夹。','choose'],
    managedInvalid:['已损坏 · 需先卸载重装','影简中的副本已损坏。请先卸载副本，再导入完整模型包。','repair'],
    selfTest:['模型自检未通过','这个模型未启用。请检查设备兼容性后重试。','refresh'],
    storage:['未能安装模型','请检查本机可用空间和写入权限后重试。','choose'],
    unsupported:['当前设备不兼容','这台电脑暂时不能使用该模型。可返回使用经典算法。','close'],
    duplicate:['校验未通过','所选文件夹内有重复的模型包。请直接选择其中一个完整模型包。','choose'],
  };
  const IMPORT_RESULTS = {
    installed:['新安装','新安装成功'], skipped:['已跳过','已是最新（跳过）'],
    failed:['未安装成功','校验未通过'], unprocessed:['未处理','未处理'],
  };
  const TOOLS = {target:['目标笔','B'], protect:['保护笔','G'], erase:['橡皮','E'], rect:['矩形','R']};
  const LIMIT = 80000000;
  const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
  const SHA = /^[0-9a-f]{64}$/;
  const el = (tag, value, className) => {
    const node = document.createElement(tag);
    if (value != null) node.textContent = value;
    if (className) node.className = className;
    return node;
  };
  const button = (key, label, action, disabled = false) => {
    const b = el('button', label, 'small');
    b.dataset.f = key;
    b.type = 'button'; b.disabled = disabled;
    b.addEventListener('click', action);
    return b;
  };
  const algorithmFor = (task,engine,mode) => engine==='model' ? MODELS[task]?.id :
    {remove:'repair-v1',upscale:'lanczos3-v1',denoise:'denoise-v1',restore:mode==='scratch'?'scratch-v1':'deblur-v1'}[task];
  const periodicLabel = '本地模型：MI-GAN-512 FP16 + 周期校正';
  const adjustmentLabel = kind => ['global-color','adjust-face'].includes(kind)?'内置调色':'内置人像调整';
  const stepLabel = step => step.task==='adjust' ? adjustmentLabel(step.kind) :
    ENGINES[algorithmFor(step.task,step.engine,step.params?.mode)]?.label(step.params?.scale);
  const planLabel = steps => steps.length>1 ? '组合处理（'+steps.length+' 步）' : stepLabel(steps[0]);
  const labelFor = r => {
    if (r?.version===2 && r.kind==='enhance' && r.steps?.length)
      return planLabel(r.steps.map(step=>({...step,params:{mode:step.mode}})));
    const spec = Object.hasOwn(ENGINES,r?.algorithm) && ENGINES[r.algorithm];
    if (!spec || spec.engine!==r.engine) return '';
    return r.version===2 && r.kind==='patch' && r.adapter==='periodic-v1' ? periodicLabel : spec.label(r.scale);
  };
  const taskLabel = (task,scale) => task==='upscale' ? '高清放大 '+scale+'×' : TASK_NAMES[task] || '';
  const resultTask = r => r.kind==='patch'?'remove':r.kind==='upscale'?'upscale':r.steps?.length===1?r.steps[0].task:null;
  const sameBinding = (binding, reply) => reply && Object.keys(binding).every(key => reply[key] === binding[key]);
  const replyError = reply => Object.hasOwn(ERRORS,reply?.code) ? reply : {code:'INVALID'};
  const call = (op, data) => window.YJ.call(op,data);
  const png = src => typeof src === 'string' && src.length <= 15000000 && /^data:image\/png;base64,[A-Za-z0-9+/]+={0,2}$/.test(src);
  async function image(src) {
    if (!png(src)) throw Error('invalid preview');
    const img = new Image();
    img.src = src;
    await img.decode();
    if (!img.naturalWidth || !img.naturalHeight) throw Error('empty preview');
    return img;
  }
  const digest = value => typeof value==='string' && SHA.test(value);
  const uuid = value => typeof value==='string' && UUID.test(value);
  const exact = (obj,keys) => obj && Object.keys(obj).length===keys.length && keys.every(k=>Object.hasOwn(obj,k));
  const blockedCounts = {
    transparentPixels:'全透明',semiTransparentBlockedPixels:'半透明保护',manualBlockedPixels:'手动保护',
    lockedPixels:'已有锁区',autoFaceBlockedPixels:'自动人脸保护',
  };
  const adjacentContact = 'adjacentContact';
  const adjacentContactMessage = '检测到同色接触的划痕与污点融合区域，自动模式无法可靠分离。建议改用「选区」限定目标，或用「保护笔」锁定无需修改的部位。';
  const isScratch = step => step?.task==='restore' && step.params?.mode==='scratch';
  function checkedDiagnosis(d,width,height,step) {
    if (!d) return false;
    const keys=['step','width','height','reason','selected','editable','partial',...Object.keys(blockedCounts),
      'autoFaceOverlapPixels','autoFaceBoxes','boxesTruncated'];
    if (Object.hasOwn(d,'advisory')) {
      if (d.advisory!==adjacentContact || !(d.editable>0)) return false;
      keys.push('advisory');
    }
    if (!exact(d,keys) ||
        !validSize(width,height) || d.width!==width || d.height!==height || d.step!==step ||
        !Number.isInteger(step) || step<1 || step>12) return false;
    const area=width*height, buckets=Object.keys(blockedCounts).map(key=>d[key]);
    if (![d.selected,d.editable,d.autoFaceOverlapPixels,...buckets].every(n=>Number.isInteger(n) && n>=0 && n<=area) ||
        d.editable+buckets.reduce((sum,n)=>sum+n,0)!==d.selected ||
        d.partial!==(d.editable>0 && d.editable<d.selected) ||
        d.autoFaceOverlapPixels<d.autoFaceBlockedPixels || d.autoFaceOverlapPixels>d.selected ||
        !Array.isArray(d.autoFaceBoxes) || d.autoFaceBoxes.length>32 ||
        typeof d.boxesTruncated!=='boolean' || d.boxesTruncated && d.autoFaceBoxes.length!==32 ||
        (d.autoFaceOverlapPixels>0)!==(d.autoFaceBoxes.length>0)) return false;
    let previous;
    for (const box of d.autoFaceBoxes) {
      if (!exact(box,['x','y','w','h','overlapPixels'])) return false;
      const {x,y,w,h,overlapPixels}=box;
      if (![x,y,w,h,overlapPixels].every(Number.isInteger) || x<0 || y<0 || w<1 || h<1 ||
          x+w>width || y+h>height || overlapPixels<1 || overlapPixels>Math.min(w*h,d.autoFaceOverlapPixels)) return false;
      const order=['y','x','w','h'].map(k=>box[k]-(previous?.[k]??0)).find(n=>n!==0);
      if (previous && !(order>0)) return false;
      previous=box;
    }
    const reason = !d.selected?'empty':d.editable ? d.partial?'partial':'clear' :
      d.autoFaceOverlapPixels===d.selected?'autoFaceAll':d.autoFaceOverlapPixels?'mixedAll':'otherAll';
    return d.reason===reason || d.editable>0 && d.reason==='noContext';
  }
  function checkedError(reply,binding,size,steps) {
    const code=replyError(reply).code;
    const d=reply?.details;
    const structured=code==='EMPTY_SELECTION' || code==='NO_CONTEXT';
    if (structured && (!sameBinding(binding,reply) || !checkedDiagnosis(d,size?.w??d?.width,size?.h??d?.height,d?.step) ||
        (steps && Object.hasOwn(d,'advisory') && !isScratch(steps[d.step-1])) ||
        (code==='NO_CONTEXT' ? d.reason!=='noContext' : d.editable!==0))) return {ok:false,code:'ANALYSIS_FAILED',message:ERRORS.ANALYSIS_FAILED};
    if (code==='COPY_REQUIRED' && !sameBinding(binding,reply)) return {ok:false,code:'STALE',message:ERRORS.STALE};
    return {ok:false,code,message:ERRORS[code],...(structured?{details:d}:{}),
      ...(typeof reply?.retryable==='boolean'?{retryable:reply.retryable}:{})};
  }
  async function checkedPreview(reply,binding,steps,planId) {
    const first=steps[0], scale=first.params?.scale??1, {baseWidth,baseHeight,width,height}=reply;
    const needsTexture=first.params?.textureMode==='periodic';
    const t=reply.texture;
    const validTexture=needsTexture ?
      t?.applied===true ? exact(t,['applied','periodX','periodY','support']) &&
        [t.periodX,t.periodY].every(n=>Number.isInteger(n)&&n>=4&&n<=32) &&
        Number.isInteger(t.support)&&t.support>=16&&t.support<=width*height :
        t?.applied===false && exact(t,['applied','skipReason']) &&
        ['insufficientSupport','notPeriodic','poorFit'].includes(t.skipReason) : !Object.hasOwn(reply,'texture');
    const algo=steps.length>1?'plan-v1':first.task==='adjust'?'adjust-v1':algorithmFor(first.task,first.engine,first.params?.mode);
    const label=t?.applied?periodicLabel:planLabel(steps);
    const details=first.task==='upscale' && !Object.hasOwn(reply,'details')?[]:reply.details;
    if (!sameBinding(binding,reply) || !uuid(reply.previewId) || (planId && reply.planId!==planId) ||
        reply.engine!==(steps.length>1?'classic':first.engine??'classic') || reply.algorithm!==algo || reply.label!==label ||
        !validSize(baseWidth,baseHeight) || !validSize(width,height) || width!==baseWidth*scale || height!==baseHeight*scale ||
        !validTexture || !Array.isArray(reply.warnings) || reply.warnings.some(w=>!WARNINGS.has(w)) ||
        !Array.isArray(details) || details.length!==(first.task==='upscale'?0:steps.length) ||
        !details.every((d,i)=>checkedDiagnosis(d,baseWidth,baseHeight,i+1) && ['clear','partial'].includes(d.reason) &&
          (!Object.hasOwn(d,'advisory') || isScratch(steps[i]))) ||
        reply.selected!==(details[0]?.selected??0) || reply.editable!==(details[0]?.editable??0)) throw Error('preview metadata');
    const [beforeImage,afterImage]=await Promise.all([image(reply.before),image(reply.after)]);
    const factor=Math.min(1,1600/Math.max(width,height));
    if (beforeImage.naturalWidth!==afterImage.naturalWidth || beforeImage.naturalHeight!==afterImage.naturalHeight ||
        Math.abs(afterImage.naturalWidth-width*factor)>1 || Math.abs(afterImage.naturalHeight-height*factor)>1 ||
        Math.max(afterImage.naturalWidth,afterImage.naturalHeight)>1600) throw Error('preview image');
    return {...reply,details,warnings:[...new Set(reply.warnings)],beforeImage,afterImage};
  }
  function checkedResult(r,ticket) {
    const c=['version','kind','originDigest','baseDigest','resultDigest','baseWidth','baseHeight','width','height'];
    if (!r || !['originDigest','baseDigest','resultDigest'].every(k=>digest(r[k])) ||
        !['width','height','baseWidth','baseHeight'].every(k=>r[k]===ticket[k])) return false;
    const steps=ticket.steps, task=steps[0].task, periodic=ticket.texture?.applied===true;
    const keys=[...c];
    if (Object.hasOwn(r,'lockAsset')) {
      if (r.version!==2 || !digest(r.lockAsset)) return false;
      keys.push('lockAsset');
    }
    if (ticket.planId || NEW_TASKS.includes(task)) {
      return r.version===2 && exact(r,[...keys,'frameAsset','steps']) && r.kind==='enhance' &&
        r.frameAsset===r.resultDigest && Array.isArray(r.steps) && r.steps.length===steps.length &&
        r.steps.every((fact,i)=>{
          const step=steps[i];
          return step.task==='adjust' ?
            exact(fact,['task','kind']) && fact.task===step.task && fact.kind===step.kind :
            exact(fact,['task','mode','engine','algorithm','strength']) && fact.task===step.task &&
              fact.mode===step.params.mode && fact.strength===step.params.strength && fact.engine==='classic' &&
              fact.algorithm===algorithmFor(step.task,'classic',step.params.mode);
        });
    }
    if (r.version!==(periodic?2:1) || r.engine!==ticket.engine || r.algorithm!==ticket.algorithm) return false;
    keys.push('engine','algorithm');
    if (r.engine==='model') {
      if (r.modelVersion!=='1.0.0') return false;
      keys.push('modelVersion');
    }
    if (task==='upscale') return exact(r,[...keys,'scale','frameAsset']) && r.kind==='upscale' &&
      r.scale===steps[0].params.scale && r.frameAsset===r.resultDigest;
    if (periodic) {
      if (r.adapter!=='periodic-v1') return false;
      keys.push('adapter');
    }
    if (!exact(r,[...keys,'baseAsset','rect','patchAsset','maskAsset']) || r.kind!=='patch' ||
        r.baseAsset!==r.baseDigest || ![r.patchAsset,r.maskAsset].every(digest) ||
        !Array.isArray(r.rect) || r.rect.length!==4 || !r.rect.every(Number.isInteger)) return false;
    const [x,y,w,h]=r.rect;
    return x>=0 && y>=0 && w>0 && h>0 && x+w<=r.width && y+h<=r.height;
  }
  function faceOverlay(parent) {
    const layer=el('div',null,'yj-auto-faces');
    layer.hidden=true;layer.setAttribute('aria-hidden','true');parent.append(layer);
    let previous;
    return {
      show(details) {
        const boxes=details.flatMap(d=>d.autoFaceBoxes.map(b=>[
          100*b.x/d.width,100*b.y/d.height,100*b.w/d.width,100*b.h/d.height]));
        const key=JSON.stringify(boxes);
        if (key===previous) return;
        previous=key;layer.hidden=!boxes.length;
        layer.replaceChildren(...Array.from(new Set(boxes.map(b=>b.join(','))),key=>{
          const mark=el('span');
          const [left,top,width,height]=key.split(',').map(n=>n+'%');
          Object.assign(mark.style,{left,top,width,height});return mark;
        }));
      },
      remove:()=>layer.remove(),
    };
  }
  function diagnosisCard(d,show,toggle,adjust) {
    const adjacent=d.advisory===adjacentContact;
    const title=d.reason==='noContext' && adjacent?'同色接触的划痕与污点无法自动分离':
      d.reason==='autoFaceAll'?'自动人脸保护覆盖了整个选区':
      d.reason==='mixedAll'?'多项保护覆盖了整个选区':
      d.reason==='noContext'?'未找到可靠的参考区域或修复点':
      d.autoFaceOverlapPixels?'自动人脸保护覆盖了部分选区':'当前选区无法完整处理';
    const card=el('section',null,'yj-local-card yj-local-diagnosis');
    card.dataset.reason=d.reason;
    card.tabIndex=-1;
    card.setAttribute('role',d.editable?'status':'alert');
    const summary=el('p','选中 '+d.selected+' 个像素 · 可处理 '+d.editable+' 个像素','tiny');
    card.append(el('strong',title),summary);
    if (adjacent) {
      card.dataset.code='adjacent-contact';
      card.append(el('p',adjacentContactMessage));
    }
    if (d.autoFaceOverlapPixels) {
      card.append(el('p','与自动人脸保护重叠 '+d.autoFaceOverlapPixels+' 个像素','tiny'));
      const control=button('local-face-toggle',show?'隐藏标记':'查看保护范围',toggle);
      control.setAttribute('aria-expanded',String(show));card.append(control);
      if (show) {
        const zones=el('ul',null,'tiny');
        const bands=['上','中','下'];
        d.autoFaceBoxes.forEach(({x,y,w,h})=>{
          const row=bands[Math.min(2,Math.floor(3*(y+h/2)/d.height))];
          const col=['左','中','右'][Math.min(2,Math.floor(3*(x+w/2)/d.width))];
          zones.append(el('li','保护范围：'+row+col+'，左上 '+x+'、'+y+'，'+w+' × '+h+' 像素'));
        });
        if (d.boxesTruncated) zones.append(el('li','还有其他自动保护区域，均继续受到保护。'));
        card.append(zones);
      }
    }
    for (const [key,name] of Object.entries(blockedCounts))
      if (d[key]) card.append(el('p',name+'拦截 '+d[key]+' 个像素','tiny'));
    if (adjust) {
      if (!adjacent || d.autoFaceOverlapPixels) card.append(el('p','请缩小选区，或将目标移到保护框外。','tiny'));
      card.append(button('local-adjust-selection','调整选区',adjust));
    }
    return card;
  }
  const layer = ops => ops.length ? {ops} : {};
  const board = () => ({selection:[],protection:[],featherPx:4});
  const bounded = (n, min, max) => Math.max(min,Math.min(max,n));
  const validSize = (w,h) => [w,h].every(n=>Number.isInteger(n)&&n>0&&n<=65500) && w*h<=LIMIT;
  const modelRow = (row,task) => row?.task===task && row.modelId===MODELS[task].id &&
    row.modelVersion==='1.0.0' && row.use==='research-only' && MODEL_STATES.has(row.status) &&
    Object.keys(row).length===9 && Number.isSafeInteger(row.bytes) && row.bytes>0 &&
    ['publisher','license','notice'].every(key=>typeof row[key]==='string' && row[key].length>0);
  function importReport(reply) {
    const received=Array.isArray(reply?.items) ? reply.items : null;
    const items=(received ?? []).flatMap((item,i)=>{
      if (!item || item.candidateIndex!==i+1 || i>=256 || !Object.hasOwn(IMPORT_RESULTS,item.result)) return [];
      const known=MODEL_TASKS.includes(item.task) && item.modelId===MODELS[item.task].id && item.modelVersion==='1.0.0';
      if (!known && (item.modelId!==null || item.modelVersion!==null || item.task!==null)) return [];
      if (item.result!=='failed' && item.reason!==null) return [];
      return [{task:known?item.task:null,index:item.candidateIndex,result:item.result,
        reason:Object.hasOwn(IMPORT_REASONS,item.reason)?item.reason:null}];
    });
    const outcome=reply?.outcome;
    const valid=received && received.length===items.length &&
      (outcome==='interrupted' || (outcome==='completed' && items.length>0) || (outcome==='notFound' && items.length===0));
    return {items,outcome:valid?outcome:'unconfirmed',
      fault:reply?.ok!==true ? replyError(reply).code : valid && reply.cancelled===false ? null : 'INVALID',
      reason:Object.hasOwn(IMPORT_REASONS,reply?.reason)?reply.reason:null};
  }
  const isHigh = m => !!(m?.legacyWide || m?.highPrecision || m?.bitDepth>8 || m?.space?.rank>1 ||
    (m?.declared && m.space?.key!=='srgb' && !m.space?.assumed) || ['raw','heic'].includes(m?.format));
  function dimensions(p,pro) {
    let w = pro.localResult?.width ?? pro.generated?.asset?.width ?? p.width;
    let h = pro.localResult?.height ?? pro.generated?.asset?.height ?? p.height;
    if (pro.turn % 2) [w,h] = [h,w];
    const crop = pro.crop ?? [0,0,1,1];
    const parts = crop.map((n,i)=>n*(i%2?h:w));
    [w,h] = parts.slice(2).map(n=>Math.max(1,Math.round(n)));
    if (pro.expand?.enabled) {
      const {direction,ratio} = pro.expand;
      if (!['top','bottom'].includes(direction)) w = Math.round(w * ratio);
      if (!['left','right'].includes(direction)) h = Math.round(h * ratio);
    }
    return {w,h,parts};
  }
  function removeGuard(pro,parts) {
    if (pro.expand?.enabled) return ['当前照片已启用扩图。请关闭扩图后再使用智能消除。','extend','前往扩图'];
    if (pro.liquify?.strokes?.length) return ['当前照片用了液化，消除位置可能偏移。请先在人像里清除液化。','portrait','前往人像'];
    if (pro.angle) return ['当前照片做了倾斜拉直，请先在专业里把角度归零。','pro','前往专业'];
    if (pro.tiltX || pro.tiltY) return ['当前照片做了透视校正，请先在专业里将透视归零。','pro','前往专业'];
    if (parts.some(n=>Math.abs(Math.round(n)-n)>=1e-9) || parts[2]<1 || parts[3]<1)
      return ['当前裁剪需要重新采样。请先回到精确像素裁剪。','pro','前往专业'];
    return null;
  }

  // One native slot. Retiring a ticket always precedes issuing its replacement.
  let active, parked, retiring = Promise.resolve(true), pendingRelease;
  function cancelNative(binding,retry=false) {
    if (pendingRelease===binding && !retry) return retiring;
    pendingRelease=binding;
    retiring=retiring.then(async()=>{
      try {
        const reply=await call('localCancel',binding);
        return reply?.ok===true && sameBinding(binding,reply) && reply.cancelled===true;
      } catch { return false; }
    }).then(released=>{
      if (released && pendingRelease===binding) pendingRelease=null;
      return released;
    });
    return retiring;
  }
  const release = () => pendingRelease ? cancelNative(pendingRelease,true) : retiring;
  function planMask(p,history,epoch) {
    const saved=parked?.p===p && parked.history===history && parked.projectEpoch===epoch ? parked : null;
    const draft=NEW_TASKS.includes(saved?.task) ? saved.enhancementBoards[saved.task] : null;
    return draft ? {selection:layer(draft.selection),protection:layer(draft.protection),featherPx:draft.featherPx} :
      {selection:{},protection:{},featherPx:0};
  }
  function clearParked() { parked = null; }

  function mount(ctx) {
    if (active?.matches(ctx)) { active.render(); return; }
    active?.leave();
    const {p, history, photoEl, panel} = ctx;
    const {pro={}} = history;
    const saved = parked?.p===p && parked.history===history && parked.projectEpoch===ctx.projectEpoch ? parked : null;
    clearParked();
    let draft=saved?.draft ?? board(), task=saved?.task ?? 'remove', scale=saved?.scale ?? 2;
    const engines=saved?.engines ?? {remove:'classic',upscale:'classic',denoise:'classic',restore:'classic'};
    const edits=saved?.edits ?? {
      denoise:{mode:'balanced',scope:'full',strength:50,preserveTexture:true,preserveEdges:true,shadowPolicy:'prefer',targetLabel:''},
      restore:{mode:'deblur',scope:'full',strength:50,targetLabel:''},
    };
    const enhancementBoards=saved?.enhancementBoards ?? {denoise:board(),restore:board()};
    let removeBoard=saved?.removeBoard ?? board(), periodic=saved?.periodic ?? false;
    let showFaces=false, targetsBusy=false, targetFacts;
    const enhanced=()=>NEW_TASKS.includes(task);
    const needsSelection=()=>task==='remove' || enhanced() && edits[task].scope==='selection';
    let engine=engines[task], tool=saved?.tool ?? 'target', target=saved?.target ?? 'selection', radius=saved?.radius ?? .04;
    let gesture, keyboardRect, error, noteText='', modelDetails=false;
    let flight, candidate, applying=false, management, modelBusy=false;
    let catalogSequence=0, catalogState='loading', models={}, alive=true, compared=new Set(), timer;
    const unloaded=saved?.unloaded ?? new Set();
    let latestImport;
    const lifetime = new AbortController();
    const current = () => alive && ctx.isCurrent();
    const size = dimensions(p,pro);
    const high = isHigh(p.meta);
    const geometryGuard = removeGuard(pro,size.parts);
    const effect = photoEl.querySelector('#effect');
    const labels = photoEl.querySelector('#labels');
    const split = photoEl.querySelector('#split');
    const after = photoEl.querySelector('#after');
    const surface = el('canvas',null,'yj-local-surface');
    const compare = el('div',null,'yj-local-compare');
    const beforeCanvas = el('canvas'), afterCanvas = el('canvas');
    compare.append(beforeCanvas,afterCanvas);
    surface.tabIndex=0;
    surface.setAttribute('aria-label','本地处理选区画布');
    photoEl.querySelector('#line').before(compare);
    photoEl.append(surface);
    const faces=faceOverlay(photoEl);
    const busy = () => !!(flight || applying || modelBusy);
    const blocked = () => ctx.readOnly() || high || (task!=='upscale' && !!geometryGuard);
    const scaleIssue = n => !validSize(size.w*n,size.h*n) ?
      (Math.max(size.w*n,size.h*n)>65500 ? '边长超过 65,500 像素' : '超过单张 8,000 万像素上限') : '';
    const statusFor = name => catalogState==='ready'?models[name]?.status:catalogState;
    const focus = (node,scroll=true) => {
      if (!node || !current()) return;
      node.focus({preventScroll:true});
      if (scroll) node.scrollIntoView({block:'nearest'});
    };
    const focusKey = (key,root=panel,scroll=true) =>
      focus(root.querySelector('[data-f="'+CSS.escape(key)+'"]:not([disabled])'),scroll);
    const ready = () => after.dataset.id===String(p.id) && !effect.classList.contains('stale');
    const original = () => ctx.view()==='orig';
    const spec = (forEngine=engine) => algorithmFor(task,forEngine,edits[task]?.mode);
    const chosenLabel = (forEngine=engine) => ENGINES[spec(forEngine)].label(scale);
    const canDraw = () => current() && task!=='upscale' && !blocked() && !busy() && ready() && !original();
    const matches = next => next.p===p && next.history===history && next.projectEpoch===ctx.projectEpoch;
    const frameObserver = new MutationObserver(syncSurface);
    frameObserver.observe(effect,{attributes:true,attributeFilter:['style','class']});
    frameObserver.observe(after,{attributes:true,attributeFilter:['data-id','width','height']});
    const textObserver = new MutationObserver(syncLabels);
    textObserver.observe(labels,{childList:true});
    const hintObserver = new MutationObserver(syncHint);
    hintObserver.observe(ctx.hintEl,{childList:true});
    const resize = new ResizeObserver(()=>{
      if (gesture && gestureBoxChanged()) abortGesture();
      syncSurface();
    });
    resize.observe(photoEl);
    const on = (node,type,fn,options={}) => node.addEventListener(type,fn,{...options,signal:lifetime.signal});

    function syncHint() {
      if (!current() || !candidate) return;
      const text = '仅预览 · '+candidate.label+' · 应用后才写入记录';
      if (ctx.hintEl.textContent!==text) ctx.setHint(text);
    }
    function syncLabels() {
      if (!current() || !candidate) return;
      const dual = ctx.view()==='dual';
      const names = dual ? ['应用前','候选'] : [original()?'应用前':'候选'];
      if (labels.children.length===names.length && names.every((name,i)=>labels.children[i].textContent===name)) return;
      labels.replaceChildren(...names.map(name=>el('span',name)));
    }
    function syncSurface() {
      if (!current()) return;
      const drawing = canDraw();
      if (!drawing) abortGesture();
      surface.hidden = !drawing;
      const start=panel.querySelector('[data-f="local-preview"]');
      if (start) {
        const reason=previewIssue();
        start.disabled=modelBusy || !!reason || (engine==='model' && models[task]?.status!=='installed');
        const explain=panel.querySelector('[data-f="local-preview-issue"]');
        if (explain && explain.textContent!==reason) explain.textContent=reason;
      }
      compare.hidden = !candidate;
      faces.show(showFaces ? candidate?.details ?? [error?.details].filter(Boolean) : []);
      if (candidate) {
        const dual = ctx.view()==='dual';
        beforeCanvas.hidden = !dual && !original() && (!enhanced() || edits[task].strength!==0);
        afterCanvas.hidden = original();
        afterCanvas.style.clipPath = dual ? effect.style.clipPath : '';
        beforeCanvas.style.clipPath = dual ? 'inset(0 '+(100-Number(split.value))+'% 0 0)' : '';
        syncHint();
        syncLabels();
      }
      surface.style.clipPath = effect.style.clipPath;
      draw();
    }
    on(split,'input',syncSurface);
    function imageTo(canvas,img) {
      canvas.width=img.naturalWidth;canvas.height=img.naturalHeight;
      const pen=canvas.getContext('2d');
      pen.imageSmoothingEnabled=false;
      pen.drawImage(img,0,0);
    }

    // The overlay describes the draft. Native rasterization is authoritative for eligibility and output.
    const ink = document.createElement('canvas');
    function draw() {
      if (surface.hidden) return;
      const w = Math.max(1,photoEl.clientWidth), h = Math.max(1,photoEl.clientHeight);
      if (surface.width!==w || surface.height!==h) { surface.width=w;surface.height=h;ink.width=w;ink.height=h; }
      const pen=surface.getContext('2d'), brush=ink.getContext('2d');
      pen.clearRect(0,0,w,h);
      if (candidate) return;
      for (const [key,color] of [['selection','#fa6666'],['protection','#57d698']]) {
        brush.clearRect(0,0,w,h);
        for (const shape of [...draft[key], ...(key===gesture?.layer && shapeOf(gesture) ? [shapeOf(gesture)] : [])]) {
          brush.globalCompositeOperation=shape.op==='erase'?'destination-out':'source-over';
          brush.fillStyle=brush.strokeStyle=color;
          if (shape.rect) {
            const [x,y,a,b]=shape.rect;
            brush.fillRect(x*w,y*h,a*w,b*h);
          } else {
            const {r,pts}=shape.stroke;
            const [x,y]=pts[0];
            brush.save();
            brush.scale(w/size.w,h/size.h);
            const short=Math.min(size.w,size.h);
            brush.lineWidth=2*r*short;
            brush.lineCap=brush.lineJoin='round';
            brush.beginPath();
            if (pts.length===1) {
              brush.arc(x*size.w,y*size.h,r*short,0,2*Math.PI);
              brush.fill();
            } else {
              brush.moveTo(x*size.w,y*size.h);
              for (const [u,v] of pts.slice(1)) brush.lineTo(u*size.w,v*size.h);
              brush.stroke();
            }
            brush.restore();
          }
        }
        brush.globalCompositeOperation='source-over';
        pen.globalAlpha=.42;
        pen.drawImage(ink,0,0);
      }
      if (keyboardRect) {
        pen.globalAlpha=1;pen.strokeStyle='#fff';pen.setLineDash([5,3]);
        const [x,y,a,b]=keyboardRect;pen.strokeRect(x*w,y*h,a*w,b*h);pen.setLineDash([]);
      }
    }

    function disarm() {
      const ticket = (flight?.sent ? flight.binding : null) ?? candidate?.binding;
      const hadPreview=!!(flight || candidate);
      flight = candidate = null;
      clearTimeout(timer);
      if (ticket) {
        document.querySelector('.yj-local-region-body')?.closest('dialog[open]')?.close();
        void cancelNative(ticket);
        compare.hidden=true;
        beforeCanvas.width=afterCanvas.width=1;
        if (current()) ctx.restoreView();
      }
      return hadPreview;
    }
    function resetComparison() { disarm();compared.clear();error=null;showFaces=false; }
    function draftChanged() {
      resetComparison();
      render();
    }
    function abortGesture() {
      const g=gesture;
      gesture=null;
      if (g && surface.hasPointerCapture(g.id)) surface.releasePointerCapture(g.id);
    }
    function shapeOf(g) {
      const op=g.tool==='erase'?'erase':'add';
      if (g.tool!=='rect') return {op,stroke:{r:g.radius,pts:g.points}};
      const [[x,y],[u,v]]=[g.points[0],g.points.at(-1)];
      return x===u || y===v ? null : {op,rect:[Math.min(x,u),Math.min(y,v),Math.abs(x-u),Math.abs(y-v)]};
    }
    function addShape(key,shape) {
      if (!shape || !current()) return;
      const ops=[...draft[key],shape];
      const other=draft[key==='selection'?'protection':'selection'];
      const strokes=ops.filter(s=>s.stroke);
      const total=[...strokes,...other.filter(s=>s.stroke)].reduce((sum,s)=>sum+s.stroke.pts.length,0);
      if (!draft[key].length && shape.op==='erase') noteText='空选区无法擦除，请先画出目标或保护区。';
      else if (strokes.length>64 || ops.length-strokes.length>16 || total>4096 || shape.stroke?.pts.length>512)
        noteText='已到选区上限，本笔未加入。请清空部分草稿后继续。';
      else { draft={...draft,[key]:ops};noteText='';draftChanged();return; }
      render();
    }
    function point(event,box) {
      return [bounded((event.clientX-box.left)/box.width,0,1),bounded((event.clientY-box.top)/box.height,0,1)];
    }
    on(surface,'pointerdown',event=>{
      if (!canDraw() || gesture || !event.isPrimary || event.button!==0) return;
      event.stopPropagation();event.preventDefault();
      surface.focus({preventScroll:true});
      const box=surface.getBoundingClientRect();
      if (!box.width || !box.height) return;
      if (tool==='target' && !needsSelection()) return;
      if (candidate || error) { resetComparison(); syncSurface(); }
      keyboardRect=null;
      gesture={id:event.pointerId,box,points:[point(event,box)],tool,radius,layer:tool==='rect'?(event.altKey || !needsSelection()?'protection':'selection'):target};
      surface.setPointerCapture(event.pointerId);
      draw();
    });
    function gestureBoxChanged() {
      const box=surface.getBoundingClientRect();
      return ['left','top','width','height'].some(k=>box[k]!==gesture.box[k]);
    }
    function updateGesture(event) {
      if (gesture?.id!==event.pointerId) return false;
      event.stopPropagation();
      if (!canDraw() || gestureBoxChanged()) { abortGesture();draw();return false; }
      const g=gesture;
      for (const sample of [...(event.getCoalescedEvents?.() || []),event]) {
        const xy=point(sample,g.box);
        if (g.tool==='rect') g.points[1]=xy;
        else if (xy.some((n,i)=>n!==g.points.at(-1)[i])) g.points.push(xy);
        if (g.points.length>512) {
          abortGesture();noteText='单笔超过 512 点，本笔未加入。请分成较短的笔划。';render();return false;
        }
      }
      draw();
      return true;
    }
    on(surface,'pointermove',updateGesture);
    on(surface,'pointerup',event=>{
      if (!updateGesture(event)) return;
      const {layer}=gesture, shape=shapeOf(gesture);
      abortGesture();
      if (shape) addShape(layer,shape);else render();
    });
    for (const type of ['pointercancel','lostpointercapture']) on(surface,type,event=>{
      if (gesture?.id===event.pointerId) { abortGesture();draw(); }
    });
    on(window,'blur',()=>{abortGesture();draw();});

    function selectionIssue() {
      const {selection,protection}=draft;
      if (!selection.some(s=>s.op==='add')) return task==='remove'?'先用目标笔或矩形标出要消除的区域。':'先用目标笔或矩形标出要处理的区域。';
      // Only prove empty for simple coverage. Exact pixel boundaries, alpha and people are checked by native.
      const shields=protection.some(s=>s.op==='erase')?[]:protection.filter(s=>s.rect).map(s=>s.rect);
      const empty=selection.filter(s=>s.op==='add').every(s=>{
        const pointBounds=s.rect || s.stroke?.pts.reduce(([x,y,u,v],[a,b])=>
          [Math.min(x,a),Math.min(y,b),Math.max(u,a),Math.max(v,b)],[1,1,0,0]);
        if (!pointBounds) return false;
        const [x,y,a,b]=pointBounds;
        const rx=(s.stroke?.r || 0)*Math.min(size.w,size.h)/size.w;
        const ry=(s.stroke?.r || 0)*Math.min(size.w,size.h)/size.h;
        const later=selection.slice(selection.indexOf(s)+1);
        return later.some(v=>v.op==='erase' && v.stroke && JSON.stringify(v.stroke)===JSON.stringify(s.stroke)) ||
          shields.some(([u,v,w,h])=>x-rx>=u && y-ry>=v && (s.rect?x+a:a)+rx<=u+w && (s.rect?y+b:b)+ry<=v+h);
      });
      return empty ? '目标全部被擦除或保护，请重新绘制。' : '';
    }
    function previewIssue(forEngine=engine) {
      if (ctx.readOnly()) return READ_ONLY;
      if (high) return HIGH_DEPTH;
      if (!ready()) return '正在等待当前画面就绪。';
      const sizeReason=scaleIssue(1);
      if (sizeReason) return sizeReason+'。请换用尺寸更小的照片。';
      if (geometryGuard && task!=='upscale') return geometryGuard[0];
      if (pro.localResult?.lockAsset && (task==='upscale' || task==='remove' && (forEngine!=='model' || !periodic)))
        return '当前结果含持久保护区，所选方式无法保留它。';
      if (enhanced()) {
        if (!localSpec()) return '本地工具规格尚未就绪。';
        const edit=edits[task];
        if (!edit.strength) return '强度为 0，仅查看原图。';
        if (edit.scope==='person' && !targetFacts?.persons.some(f=>f.label===edit.targetLabel)) return '请先确认一位有可用范围的人物。';
        if (edit.scope==='background' && !targetFacts?.background) return '没有可确认的背景范围，请重新识别或选择其他范围。';
      }
      const issue=needsSelection() ? selectionIssue() : task==='upscale' ? scaleIssue(scale) : '';
      if (issue) return issue;
      if (forEngine==='model') {
        if (task==='upscale' && scale!==3) return ONLY_3X;
        if (statusFor(task)!=='installed') return unloaded.has(task) && statusFor(task)==='missing' ? UNLOADED : STATUS[statusFor(task)];
      }
      return '';
    }
    function selectEngine(next) {
      engine=engines[task]=next;
    }
    function setEngine(next) {
      if (next===engine || busy() || (next==='model' && (statusFor(task)!=='installed' ||
          (task==='upscale' && scaleIssue(3))))) return;
      const replaced=!!candidate;
      resetComparison();
      selectEngine(next);
      noteText=replaced?'处理方式已更改，请重新预览。':'';
      if (task==='upscale' && engine==='model' && scale!==3) {
        scale=3;
        noteText=['已改为 3×，ESPCN 只支持 3×。',noteText].filter(Boolean).join(' ');
      }
      render();
    }
    async function refreshModels({afterWrite=false}={}) {
      if (!current() || flight || applying || (modelBusy && !afterWrite)) return false;
      const seq=++catalogSequence;
      const stillCurrent=()=>current() && seq===catalogSequence;
      catalogState='loading';
      render();management?.refresh();
      try {
        const res=await call('localModelList',{});
        if (!stillCurrent()) return false;
        if (res?.ok!==true || !Array.isArray(res.models) || res.models.length!==2 ||
            !MODEL_TASKS.every((key,i)=>modelRow(res.models[i],key))) throw Error('catalog');
        models=Object.fromEntries(res.models.map(m=>[m.task,m]));
        catalogState='ready';
        for (const key of MODEL_TASKS) if (models[key].status==='installed') unloaded.delete(key);
      } catch {
        if (!stillCurrent()) return false;
        catalogState='unknown';models={};
      }
      render();management?.refresh();
      return catalogState==='ready';
    }

    async function preview(next=engine,contrast=false) {
      if (!current() || busy() || previewIssue(next)) return;
      const previousEngine=engine;
      if (!contrast) compared.clear();
      const replaced=disarm();
      const released=replaced ? retiring : release();
      selectEngine(next);error=null;noteText='';showFaces=false;
      abortGesture();keyboardRect=null;
      const binding=ctx.transaction.binding();
      const mask={selection:needsSelection()?layer(draft.selection):{},protection:layer(draft.protection),
        featherPx:needsSelection()?draft.featherPx:0};
      let params;
      if (task==='upscale') params={scale};
      else if (task==='remove') params={...mask,...(engine==='model' && periodic?{textureMode:'periodic'}:{})};
      else {
        const {mode,strength,scope,preserveTexture,preserveEdges,shadowPolicy,targetLabel}=edits[task];
        params={...mask,mode,strength,scope,
          ...(task==='denoise'?{preserveTexture,preserveEdges}:{}),
          ...(scope==='shadows'?{shadowPolicy}:{}),...(scope==='person'?{targetLabel}:{})};
      }
      const request={...binding,v:history.v,pro,task,engine,params};
      if (engine==='model') Object.assign(request,{modelId:models[task].modelId,modelVersion:models[task].modelVersion});
      const job={binding,sent:false};
      flight=job;
      render();focusKey('local-cancel');
      let confirmedRelease=false;
      try {
        const confirmed=confirmedRelease=await released;
        if (!current() || flight!==job) return;
        if (!confirmed) { error={code:'RELEASE'};return; }
        if (previewIssue(next)) return;
        await ctx.prepare();
        if (!current() || flight!==job) return;
        if (previewIssue(next)) return;
        job.sent=true;
        const reply=await call('localPreview',request);
        if (!current() || flight!==job) return;
        if (reply?.ok!==true) {
          error=checkedError(reply,binding,size,[request]);
          showFaces=!!error.details?.autoFaceOverlapPixels && !error.details.editable;
          if (['MODEL_MISSING','MODEL_INVALID'].includes(error.code)) {
            ++catalogSequence;catalogState='unknown';models={};
          }
          if (error.code==='CANCELLED') { ctx.toast('已取消，照片没有改变。');error=null; }
          return;
        }
        const decoded=await checkedPreview(reply,binding,[request]);
        if (!current() || flight!==job) return;
        const {beforeImage:before,afterImage:after}=decoded;
        candidate={...decoded,binding,steps:[request]};
        showFaces=false;
        compared.add(engine);
        imageTo(beforeCanvas,before);imageTo(afterCanvas,after);
        const ticket=candidate;
        timer=setTimeout(()=>{
          if (candidate!==ticket || applying) return;
          disarm();error={code:'EXPIRED'};render();management?.refresh();
        },120000);
        ctx.showAfter();
      } catch {
        if (current() && flight===job) error={code:'INVALID'};
      } finally {
        if (current() && flight===job) {
          flight=null;
          if (!candidate && job.sent) void cancelNative(binding);
          if (contrast && !candidate) {
            selectEngine(previousEngine);
            if (confirmedRelease) noteText='上一次预览已结束。可重新预览上一种处理方式。';
          }
          render();management?.refresh();
          if (!management) focus(panel.querySelector(error?.details ? '.yj-local-diagnosis' :
            candidate?'[data-f="local-candidate"]':
            '[data-f="local-fallback"]:not([disabled]),[data-f="local-preview"]:not([disabled])'));
          if (['MODEL_MISSING','MODEL_INVALID'].includes(error?.code)) void refreshModels();
        }
      }
    }

    async function apply() {
      if (!current() || busy() || !candidate || blocked()) return;
      const ticket=candidate;
      applying=true;error=null;clearTimeout(timer);render();
      try {
        const ack=await ctx.transaction.apply(ticket,()=>{candidate=null;});
        if (ack.ok===true) { candidate=null;return; }
        if (current()) error=ack;
      } finally {
        if (current()) { disarm();applying=false;render(); }
      }
    }
    function dialog(title,trigger,onClose) {
      const box=el('dialog',null,'yj-local-dialog');
      box.dataset.localDialog='';
      const head=el('header');
      const heading=el('h2',title);
      heading.id='local-dialog-title';
      heading.tabIndex=-1;
      const close=button('local-close','关闭',()=>box.close());
      head.append(heading,close);box.append(head);
      box.setAttribute('aria-labelledby',heading.id);
      document.body.append(box);
      box.addEventListener('keydown',event=>{
        if (event.key!=='Tab' || document.querySelector('#busy[open]')) return;
        const stops=[...box.querySelectorAll('button:not([disabled]),summary,[tabindex="0"]')].filter(node=>node.getClientRects().length);
        const first=stops[0], last=stops.at(-1);
        if (!first || (event.shiftKey ? document.activeElement===first : document.activeElement===last)) {
          event.preventDefault();focus((event.shiftKey?last:first) || heading);
        }
      });
      box.addEventListener('close',()=>{
        box.remove();
        if (onClose?.()===false || !current()) return;
        const key=trigger?.dataset.f;
        const previous=trigger?.isConnected?trigger:key?panel.querySelector('[data-f="'+CSS.escape(key)+'"]:not([disabled])'):null;
        if (!previous && panel.contains(document.activeElement) && document.activeElement!==trigger) return;
        focus(previous || panel.querySelector('[data-f="local-model-import-shortcut"]:not([disabled])') ||
          panel.querySelector('[data-f="local-models"]:not([disabled])') || panel.querySelector('.yj-local h2'));
      },{once:true});
      return {box,close,heading};
    }
    function openModels(trigger,destination='local-model-import') {
      if (management?.box.open || applying || !current()) return;
      management?.box.remove();latestImport=null;
      const {box,close,heading}=dialog('本地模型管理',trigger,()=>{
        if (management?.box!==box) return false;
        management=null;latestImport=null;render();
      });
      const body=el('div',null,'yj-local-dialog-body');
      box.append(body);
      const expanded=new Set();
      let notice, phase='', waitingRelease=false;

      const locked=()=>ctx.readOnly() || busy() || !!candidate || waitingRelease;
      const quietStatus=(message,code,alert=false)=>{
        const node=el('p',message,'notice'+(alert?' warn':''));
        node.dataset.code=code;node.tabIndex=-1;
        node.setAttribute('role',alert?'alert':'status');
        return node;
      };
      function results() {
        const card=el('section',null,'yj-local-card yj-local-import-result');
        const {items,outcome,fault,reason}=latestImport;
        const actions=new Set();
        const repairs=new Set();
        const counts=Object.keys(IMPORT_RESULTS).flatMap(key=>{
          const count=items.filter(item=>item.result===key).length;
          return count?[IMPORT_RESULTS[key][0]+' '+count+' 个']:[];
        });
        const summary=el('h3',counts.length?'本次导入 · '+counts.join('，'):
          outcome==='notFound' && !fault?'未发现受信包':outcome==='interrupted'?'本次导入已中断':'无法确认导入结果');
        summary.dataset.f='local-import-summary';
        summary.dataset.code=fault && outcome==='unconfirmed'?(reason || fault):outcome;
        summary.tabIndex=-1;summary.setAttribute('role','status');card.append(summary);
        if (outcome==='notFound' && !fault) {
          card.append(el('p','请选择解包后含 manifest.json 的模型文件夹，或它的上一级文件夹。','tiny'));
          actions.add('choose');
        }
        if (outcome==='interrupted') {
          card.append(el('p','本次导入已中断。请先刷新状态。','tiny'));
          actions.add('refresh');
        }
        if (fault) {
          const [title,detail,action]=IMPORT_REASONS[reason] ||
            [fault==='INVALID'?'无法确认导入结果':ERRORS[fault],'请刷新安装状态后再决定是否重新导入。','refresh'];
          const problem=quietStatus(title+'。'+detail,reason || fault,true);
          card.append(problem);actions.add(action==='repair'?'refresh':action);
        }
        const order=item=>item.task===null?2:TASKS.indexOf(item.task);
        for (const item of [...items].sort((a,b)=>order(a)-order(b) || a.index-b.index)) {
          const model=MODELS[item.task];
          const row=el('div',null,'yj-local-result-row');
          row.dataset.code=item.result;row.dataset.candidateIndex=item.index;
          row.append(el('strong',model?model.task+' · '+model.name:'候选 '+item.index));
          let title=IMPORT_RESULTS[item.result][1], detail='';
          if (item.result==='installed') detail=model?'已通过自检。回到「'+model.task+'」可选择本地模型。':'已通过自检。';
          if (item.result==='skipped') detail='与影简当前支持的版本一致，无需重复安装。';
          if (item.result==='unprocessed') detail='本次导入已中断。请先刷新状态。';
          if (item.result==='failed') {
            let action;
            [title,detail,action]=IMPORT_REASONS[item.reason] ||
              [title,'未能核对模型包。请检查文件是否完整，或重新选择文件夹。','choose'];
            if (action==='repair' && model && statusFor(item.task)==='invalid') repairs.add(item.task);
            else actions.add(action==='repair'?'refresh':action);
          }
          const label=el('p',title);
          label.dataset.code=item.reason ?? item.result;
          row.append(label,el('p',detail,'tiny'));card.append(row);
        }
        if (actions.has('choose') && !MODEL_TASKS.every(name=>statusFor(name)==='unsupported'))
          card.append(button('local-import-retry','重新选择文件夹…',event=>mutate('import',event.currentTarget.dataset.f),locked()));
        if (actions.has('refresh'))
          card.append(button('local-import-check','刷新状态',()=>refreshModels(),busy() || waitingRelease));
        for (const name of repairs)
          card.append(button('local-import-repair-'+name,'卸载并修复…',()=>focusKey('local-uninstall-'+name,box),locked()));
        return card;
      }
      function refresh() {
        if (!box.isConnected) return;
        const focused=box.contains(document.activeElement)?document.activeElement:null;
        const activeKey=focused?.dataset.f;
        const top=body.scrollTop;
        body.replaceChildren();
        body.append(el('p','降噪和照片修复：'+NO_MODEL+'。','tiny'));
        box.setAttribute('aria-busy',String(!!phase || waitingRelease || catalogState==='loading'));
        close.disabled=modelBusy || waitingRelease;
        body.append(el('p','请选择已解包的模型文件夹，或同时装有多个模型文件夹的上一级文件夹。只检查当前文件夹和下一层。'),
          el('p','影简会安装其中所有校验通过的受信模型，不会修改源文件夹。模型包不随影简提供，也不会联网下载。','tiny'),
          el('p',RESEARCH,'tiny'));
        const canImport=!MODEL_TASKS.every(name=>statusFor(name)==='unsupported');
        if (canImport) body.append(button('local-model-import','选择文件夹导入…',()=>mutate('import','local-model-import'),locked()));
        if (phase) {
          const progress=el('div',null,'yj-local-card');
          progress.append(quietStatus(phase,'working'),el('progress'));body.append(progress);
        } else if (flight || candidate || waitingRelease) {
          body.append(quietStatus(waitingRelease?'正在等待当前预览结束…':flight?'预览结束后可更新模型状态。':
            '导入或卸载前，请先取消当前预览。选区会保留。','preview-active'));
          if (!waitingRelease) body.append(button('local-model-cancel-preview','取消当前预览',async()=>{
            waitingRelease=true;
            disarm();render();refresh();
            const released=await retiring;
            if (!current()) return;
            waitingRelease=false;
            if (!released) notice=[ERRORS.RELEASE,'release',true];
            refresh();focusKey('local-model-import',box);
          }));
        }
        if (notice) {
          const message=quietStatus(...notice);
          message.dataset.f='local-model-notice';body.append(message);
        }
        if (latestImport) body.append(results());
        if (catalogState==='unknown') body.append(quietStatus(UNKNOWN,'unknown'));
        if (MODEL_TASKS.every(name=>statusFor(name)==='missing'))
          body.append(el('p','还没有安装模型。现在就能用经典算法消除或放大。','tiny'));
        const cards=el('div',null,'yj-local-model-grid');
        for (const name of MODEL_TASKS) {
          const row=models[name], item=MODELS[name], state=statusFor(name);
          const card=el('section',null,'yj-local-card');
          const status=el('p',STATUS[state],'tiny');
          status.dataset.f='local-model-status-'+name;status.dataset.code=state;
          card.append(el('h3',item.task+' · '+item.name),status);
          if (state==='missing') card.append(button('local-import-'+name,'导入模型…',()=>mutate('import','local-import-'+name),locked()));
          if (state==='installed' || state==='invalid') {
            const repair=state==='invalid';
            card.append(button('local-uninstall-'+name,repair?'卸载并修复…':'卸载…',
              ()=>mutate(repair?'repair':'remove','local-uninstall-'+name,name,row),locked()));
            if (repair) card.append(el('p','请备好完整模型包。先卸载损坏的副本，再从文件夹导入。取消导入后，模型将保持未安装。','tiny'));
          }
          const details=el('details');
          const summary=el('summary','来源、版本与许可');
          summary.dataset.f='local-model-details-'+name;
          // Capture the current value before rebuilding, including a just-opened details.
          details.open=expanded.has(name);
          details.addEventListener('toggle',()=>{if (details.isConnected) {
            if (details.open) expanded.add(name);else expanded.delete(name);
          }});
          details.append(summary,el('p',item.source,'tiny'),
            el('p',row?'版本 '+row.modelVersion+' · '+(row.bytes/1048576).toFixed(2)+' MiB · '+row.license:'版本与大小等待读取','tiny'),
            el('p',name==='remove'?'Co-Mod-GAN / Places2 商用权利链待核查。':'BSD300 非商业研究条款影响待核查。','tiny'),
            el('p',item.quality,'tiny'));
          card.append(details);cards.append(card);
        }
        body.append(cards,button('local-model-refresh','刷新状态',()=>refreshModels(),busy() || waitingRelease || catalogState==='loading'));
        body.scrollTop=top;
        if (activeKey && !focused.isConnected) {
          const restored=box.querySelector('[data-f="'+CSS.escape(activeKey)+'"]:not([disabled])');
          focus(restored || (modelBusy?heading:box.querySelector('[data-f="local-model-refresh"]:not([disabled])')) || close,false);
        }
      }
      async function mutate(kind,triggerKey,name,row) {
        if (!current() || locked() || (row && (catalogState!=='ready' || models[name]!==row))) return;
        modelBusy=true;
        render();refresh();
        const oldNotice=notice;
        let focusAfter=triggerKey;
        try {
          const released=await release();
          if (!current()) return;
          if (!released) { notice=[ERRORS.RELEASE,'release',true];focusAfter='local-model-notice';return; }
          async function write(op,data,label) {
            ++catalogSequence;
            phase=label;render();refresh();
            try { return await ctx.exclusive(label,()=>call(op,data)); }
            finally {
              phase='';
              if (current()) { catalogState='loading';models={};render();refresh(); }
            }
          }
          if (kind!=='import') {
            const repair=kind==='repair';
            const reply=await write('localModelRemove',{modelId:row.modelId,modelVersion:row.modelVersion,...(repair?{repair:true}:{})},
              '正在处理模型卸载…');
            if (!current()) return;
            if (reply?.ok===true && reply.cancelled===true) {
              notice=oldNotice;
              if (!await refreshModels({afterWrite:true})) focusAfter='local-model-refresh';
              return;
            }
             const removed=reply?.ok===true && reply.cancelled===false && modelRow(reply.model,name) && reply.model.status==='missing';
             if (removed) { latestImport=null;unloaded.add(name); }
             const confirmed=await refreshModels({afterWrite:true});
          if (!current()) return;
          if (!confirmed || !removed || statusFor(name)!=='missing') {
              notice=['无法确认卸载结果，请刷新状态。','remove-unconfirmed',true];
              focusAfter='local-model-refresh';return;
            }
            if (!repair) {
              notice=['模型已卸载。已应用的结果不受影响。','removed'];focusAfter='local-model-notice';return;
            }
            notice=['已卸载损坏的副本。请选择文件夹重新导入。','repair-removed'];
          }
          if (kind==='import') notice=null;
          const reply=await write('localModelImport',{scope:'packageOrParent'},'正在处理模型导入…');
          if (!current()) return;
          const cancelled=reply?.ok===true && reply.cancelled===true;
          if (!cancelled) latestImport=importReport(reply);
          const confirmed=await refreshModels({afterWrite:true});
          if (!current()) return;
          if (kind==='repair') {
            const model=MODELS[name].name;
            notice=cancelled?['已卸载，尚未重新安装。可稍后导入模型。','repair-cancelled']:
              !confirmed?['无法确认修复结果，请刷新状态。','repair-unconfirmed',true]:
              statusFor(name)==='installed'?[model+' 已修复。','repaired']:
              [model+' 尚未安装。请重新选择包含它的文件夹。','repair-missing'];
          } else if (cancelled) notice=oldNotice;
          if (!confirmed) focusAfter='local-model-refresh';
          else if (cancelled && kind==='repair') focusAfter='local-import-'+name;
          else if (!cancelled) {
            focusAfter=!latestImport.fault && !['notFound','interrupted'].includes(latestImport.outcome) &&
              !latestImport.items.some(item=>item.result==='failed')?'local-import-summary':
              ['local-import-retry','local-import-check',...MODEL_TASKS.map(key=>'local-import-repair-'+key)]
                .find(key=>box.querySelector('[data-f="'+key+'"]')) || 'local-import-summary';
          }
        } catch {
          if (!current()) return;
          notice=kind==='import'?['无法确认导入结果。请刷新安装状态后再决定是否重新导入。','import-unconfirmed',true]:
            ['无法确认卸载结果，请刷新状态。','remove-unconfirmed',true];
          await refreshModels({afterWrite:true});focusAfter='local-model-refresh';
        } finally {
          modelBusy=false;
          if (current()) {
            render();refresh();
            const node=box.querySelector('[data-f="'+CSS.escape(focusAfter)+'"]:not([disabled])');
            focus(node || box.querySelector('[data-f="local-model-refresh"]:not([disabled])') || close);
          }
        }
      }
      box.addEventListener('cancel',event=>{if (modelBusy || waitingRelease) event.preventDefault();});
      management={box,refresh};
      refresh();box.showModal();
      const destinationNode=()=>box.querySelector('[data-f="'+destination+'"]:not([disabled])');
      focus(destinationNode() || box.querySelector('[data-f="local-model-refresh"]:not([disabled])') || close);
    }

    function openRegion(trigger) {
      const ticket=candidate;
      if (!ticket || busy()) return;
      const upscale=task==='upscale';
      const {box}=dialog('100% 局部对比',trigger);
      const body=el('div',null,'yj-local-region-body');
      const pair=el('div',null,'yj-local-region-pair');
      const left=el('canvas'), right=el('canvas'), nav=el('img');
      const pos=el('p',null,'tiny');
      const cells=[upscale?'放大前 · 原图按倍率对齐':'应用前 · 当前画面','候选 · '+ticket.label].map((title,i)=>{
        const cell=el('div',null,'yj-local-region-cell');
        const canvas=i?right:left;
        canvas.tabIndex=0;canvas.setAttribute('aria-label',title+'，用方向键平移');
        cell.append(el('p',title,'tiny'),canvas);pair.append(cell);
        return cell;
      });
      nav.src=ticket.after;nav.alt='点击缩略图选择对比位置';
      const bottom=el('div',null,'yj-local-region-nav');
      bottom.append(nav,el('p',(upscale?'左侧使用最近邻对齐。':'两侧按同一像素位置显示。')+'方向键移动 32 像素，⇧ 加速。','tiny'),pos);
      body.append(pair,bottom);box.append(body);box.showModal();left.focus();
      let x=ticket.width/2,y=ticket.height/2,seq=0,running=false,pending=null,drag;
      function request() {
        if (!box.open || candidate!==ticket) return;
        const widths=cells.map(cell=>{
          const style=getComputedStyle(cell);
          return cell.getBoundingClientRect().width-parseFloat(style.paddingLeft)-parseFloat(style.paddingRight);
        });
        const w=Math.max(1,Math.min(1024,ticket.width,Math.floor(Math.min(...widths))));
        const h=Math.max(1,Math.min(1024,ticket.height,body.clientHeight-145));
        x=bounded(Math.round(x),Math.floor(w/2),ticket.width-Math.ceil(w/2));
        y=bounded(Math.round(y),Math.floor(h/2),ticket.height-Math.ceil(h/2));
        const region=[x-Math.floor(w/2),y-Math.floor(h/2),w,h];
        pending={region,seq:++seq};void drain();
      }
      async function drain() {
        if (running) return;
        running=true;
        while (pending && box.open && candidate===ticket) {
          const work=pending;pending=null;
          const data={...ticket.binding,previewId:ticket.previewId,region:work.region};
          try {
            const res=await call('localPreview',data);
            if (!box.open || candidate!==ticket || seq!==work.seq) continue;
            if (res?.ok!==true || !sameBinding({...ticket.binding,previewId:ticket.previewId},res) ||
                JSON.stringify(work.region)!==JSON.stringify(res.region)) throw Error('region');
            const [a,b]=await Promise.all([image(res.before),image(res.after)]);
            if (!box.open || candidate!==ticket || seq!==work.seq) continue;
            const [i,j,w,h]=work.region;
            if ([a,b].some(img=>img.naturalWidth!==w || img.naturalHeight!==h)) throw Error('region size');
            imageTo(left,a);imageTo(right,b);pos.textContent='位置：x '+i+' · y '+j+'（输出像素）';
          } catch {
            if (box.open && seq===work.seq) { left.width=right.width=1;pos.textContent='无法读取这片局部预览。请移动位置或重新预览。'; }
          }
        }
        running=false;
      }
      nav.addEventListener('click',event=>{
        const [u,v]=point(event,nav.getBoundingClientRect());x=u*ticket.width;y=v*ticket.height;request();
      });
      for (const canvas of [left,right]) {
        canvas.addEventListener('keydown',event=>{
          const delta={ArrowLeft:[-1,0],ArrowRight:[1,0],ArrowUp:[0,-1],ArrowDown:[0,1]}[event.key];
          if (!delta) return;
          event.preventDefault();const n=event.shiftKey?256:32;x+=delta[0]*n;y+=delta[1]*n;request();
        });
        canvas.addEventListener('pointerdown',event=>{
          if (!event.isPrimary || event.button!==0) return;
          drag={id:event.pointerId,x:event.clientX,y:event.clientY};canvas.setPointerCapture(event.pointerId);
        });
        canvas.addEventListener('pointermove',event=>{
          if (drag?.id!==event.pointerId) return;
          x+=drag.x-event.clientX;y+=drag.y-event.clientY;
          drag={id:event.pointerId,x:event.clientX,y:event.clientY};request();
        });
        canvas.addEventListener('lostpointercapture',()=>{drag=null;});
      }
      const observer=new ResizeObserver(request);
      observer.observe(pair);
      box.addEventListener('close',()=>observer.disconnect(),{once:true});
      request();
    }

    function failure(f) {
      const card=el('div',null,'notice warn yj-local-error');
      card.setAttribute('role','alert');card.dataset.code=f.code;card.dataset.f='local-error';
      card.append(el('strong',ERRORS[f.code] || '本地处理未完成'));
      return card;
    }
    function radioGroup(name,items,selected,choose,showSelection=false) {
      const row=el('div',null,'yj-local-options');
      row.setAttribute('role','radiogroup');row.setAttribute('aria-label',name);
      const reasons=[];
      for (const {id,label,reason,reasonId} of items) {
        const b=button('local-'+id,label,()=>{if (!reason && !busy()) choose(id);});
        b.setAttribute('role','radio');b.setAttribute('aria-checked',String(id===selected));b.tabIndex=id===selected?0:-1;
        if (showSelection && id===selected) {
          const marker=el('span','已选','yj-local-selected');
          marker.setAttribute('aria-hidden','true');b.append(marker);
        }
        if (reason) {
          b.setAttribute('aria-disabled','true');b.title=reason;
          const description=reasonId || 'local-disabled-'+id;
          b.setAttribute('aria-describedby',description);
          if (!reasonId) {
            const detail=el('p',id+'× · '+reason,'tiny yj-local-option-reason');
            detail.id=description;reasons.push(detail);
          }
        }
        row.append(b);
      }
      row.append(...reasons);
      row.addEventListener('keydown',event=>{
        const direction={ArrowLeft:-1,ArrowUp:-1,ArrowRight:1,ArrowDown:1}[event.key];
        if (!direction || busy()) return;
        event.preventDefault();event.stopPropagation();
        const available=items.filter(i=>!i.reason);
        if (!available.length) return;
        const idx=available.findIndex(i=>i.id===selected);
        const id=available[(idx<0?0:(idx+direction+available.length)%available.length)].id;
        choose(id);
        panel.querySelector('[data-f="local-'+id+'"]')?.focus();
      });
      return row;
    }
    function range(key,name,value,min,max,step,change) {
      const field=el('label',null,'yj-local-range');
      const text=el('span',name+' '+value);
      const input=el('input');
      Object.assign(input,{type:'range',min,max,value,step,disabled:busy()});
      input.dataset.f=key;
      input.addEventListener('input',()=>{text.textContent=name+' '+input.value;change(Number(input.value));});
      input.addEventListener('change',()=>render());
      field.append(text,input);return field;
    }
    function selectTask(next) {
      if (task===next || busy()) return;
      resetComparison();
      if (enhanced()) enhancementBoards[task]=draft;
      else if (task==='remove') removeBoard=draft;
      task=next;engine=engines[next];noteText='';keyboardRect=null;
      draft=enhanced()?enhancementBoards[task]:removeBoard;
      if (enhanced() && !needsSelection()) { tool='protect';target='protection'; }
      ctx.showOriginal(enhanced() && edits[task].strength===0);
      ctx.restoreView();render();
    }
    function selectTool(next,keepCandidate=false) {
      if (busy() || blocked() || task==='upscale' || !needsSelection() && next==='target') return;
      if (candidate && !keepCandidate) { disarm();compared.clear(); }
      tool=next;keyboardRect=null;noteText='';
      if (tool==='target') target='selection';
      if (tool==='protect') target='protection';
      render();
    }
    function render() {
      if (!current()) return;
      const top=panel.scrollTop;
      const key=panel.contains(document.activeElement)?document.activeElement?.dataset.f:'';
      const root=el('section',null,'yj-local');
      root.setAttribute('aria-busy',String(busy()));
      const topbar=el('header',null,'yj-local-header');
      const manage=button('local-models','模型管理',event=>openModels(event.currentTarget),applying||ctx.readOnly());
      const title=el('h2','本地AI');title.tabIndex=-1;
      const identity=el('div',null,'yj-local-heading');
      identity.append(title,el('p','离线 · 不上传','yj-local-badge'));
      topbar.append(identity,manage);
      const classicIntro=el('div',null,'yj-local-intro');
      classicIntro.append(el('strong','经典算法已内置，无需安装'),
        el('p','Repair 消除小物，Lanczos 放大 2×/3×/4×，并提供降噪和照片修复。','tiny'));
      const modelIntro=el('div',null,'yj-local-intro');
      modelIntro.append(el('strong','本地模型可选，按需导入'),
        el('p','MI-GAN 补画背景，ESPCN 仅放大 3×。','tiny'),el('p',RESEARCH,'tiny'));
      root.append(topbar,classicIntro,modelIntro);
      if (ctx.readOnly() || high) {
        const msg=ctx.readOnly()?'当前工程暂不可编辑，请等工程载入完成或重新打开工程。':'当前照片为高精度或非 sRGB 来源（含 16 位 PNG/TIFF、HEIC、RAW 或广色域），本地工具只处理 8 位 sRGB。';
        const message=el('p',msg,'notice warn');
        message.dataset.code=ctx.readOnly()?'read-only':'high-depth';
        root.append(message,button('local-quick','回到快修',()=>ctx.jump('quick')));
      } else {
        root.append(radioGroup('本地AI 工具',
          TASKS.map(id=>({id,label:id==='remove' && geometryGuard?'智能消除 ⚠':TASK_NAMES[id],
            ...(NEW_TASKS.includes(id) && !localSpec()?{reason:'本地工具规格尚未就绪。'}:{})})),task,selectTask));
        if (task!=='upscale' && geometryGuard) {
          root.querySelector('[data-f="local-'+task+'"]').title=geometryGuard[0];
          const [message,mode,label]=geometryGuard;
          root.append(el('p',message,'notice warn'),button('local-fix-geometry',label,()=>ctx.jump(mode)));
        } else {
          if (enhanced()) renderEnhance(root);
          else {
            const state=statusFor(task);
            const reason=state!=='installed'?STATUS[state]:
              task==='upscale' && scaleIssue(3)?'3× '+scaleIssue(3):'';
            root.append(el('h3','处理方式'),radioGroup('处理方式',[
              {id:'classic',label:chosenLabel('classic')},
              {id:'model',label:chosenLabel('model'),reason,reasonId:'local-engine-reason'},
            ],engine,setEngine,true));
            const modelStatus=el('p',STATUS[state],'tiny');
            modelStatus.dataset.f='local-current-model-status';modelStatus.dataset.code=state;
            modelStatus.setAttribute('role','status');
            if (state!=='installed') modelStatus.id='local-engine-reason';
            root.append(modelStatus);
            if (state==='installed' && reason) {
              const limitation=el('p',reason,'tiny');
              limitation.id='local-engine-reason';root.append(limitation);
            }
            if (state==='missing' || state==='invalid')
              root.append(button('local-model-import-shortcut',state==='missing'?'导入模型…':'卸载并修复…',
                event=>openModels(event.currentTarget,state==='invalid'?'local-uninstall-'+task:undefined),applying));
            if (state==='unknown')
              root.append(button('local-model-refresh-shortcut','刷新状态',()=>refreshModels(),busy() || !!candidate));
            const detail=el('details');
            const summary=el('summary','模型说明');
            summary.dataset.f='local-model-explanation';
            detail.open=modelDetails;detail.addEventListener('toggle',()=>{if (detail.isConnected) modelDetails=detail.open;});
            detail.append(summary,el('p',MODELS[task].explanation,'tiny'),el('p',MODELS[task].quality,'tiny'));
            root.append(detail);
            if (engine==='model') {
              root.append(el('p',MODELS[task].quality,'tiny'));
              if (state==='missing' && unloaded.has(task)) {
                const message=el('p',UNLOADED,'notice');
                message.dataset.code='selected-model-unloaded';message.setAttribute('role','status');
                root.append(message);
              }
            }
            if (task==='remove') {
              if (engine==='model') {
                root.append(check('local-periodic','尝试周期校正',periodic,on=>{
                  periodic=on;resetComparison();render();
                }),el('p','遮挡内的独特图案可能变差，可关闭后重新预览。','tiny'));
              }
              renderRemove(root);
            } else renderUpscale(root);
          }
          if (noteText) {
            const status=el('p',noteText,'notice');
            status.setAttribute('role','status');root.append(status);
          }
          renderActions(root);
        }
      }
      panel.replaceChildren(root);panel.scrollTop=top;
      if (key) root.querySelector('[data-f="'+CSS.escape(key)+'"]:not([disabled])')?.focus({preventScroll:true});
      syncSurface();
    }
    function check(key,label,on,change) {
      const field=el('label',null,'yj-local-check');
      const input=el('input');
      Object.assign(input,{type:'checkbox',checked:on,disabled:busy()});
      input.dataset.f=key;input.addEventListener('change',()=>change(input.checked));
      field.append(input,document.createTextNode(label));return field;
    }
    function renderEnhance(root) {
      const choices=localSpec(), edit=edits[task];
      if (!choices) return;
      const set=(key,value,rerender=true)=>{
        if (edit[key]===value) return;
        resetComparison();edit[key]=value;
        if (key==='scope' && !needsSelection()) {tool='protect';target='protection';}
        if (key==='scope' && needsSelection()) {tool='target';target='selection';}
        if (key==='strength') ctx.showOriginal(value===0);
        if (rerender) render();
        else {
          rootActions();
          syncSurface();
        }
      };
      const names={balanced:'均衡',luma:'亮度噪声',chroma:'色彩噪声',deblur:'轻度去模糊',scratch:'划痕与污点',
        full:'全图',shadows:'暗部',selection:'选区',person:'人物',background:'背景',prefer:'暗部优先',only:'仅暗部'};
      const group=(title,key,values)=>radioGroup(title,values.map(id=>({id,label:names[id]??id})),edit[key],id=>set(key,id));
      root.append(el('strong',chosenLabel()),el('p',NO_MODEL,'tiny'),
        group('模式','mode',task==='denoise'?choices.denoiseModes:choices.restoreModes),
        range('local-strength','强度',edit.strength,choices.min,choices.max,1,n=>set('strength',n,false)),
        group('强度档位','strength',[choices.light,choices.medium,choices.strong]),
        group('范围','scope',choices.scopes.filter(x=>x!=='shadows'||task==='denoise')));
      if (edit.scope==='shadows') root.append(group('暗部策略','shadowPolicy',['prefer','only']),
        el('p',edit.shadowPolicy==='prefer'?'优先处理暗部，亮部也可能变化。':'只处理暗部，保护亮部。','tiny'));
      if (edit.scope==='person' || edit.scope==='background') {
        root.append(button('local-identify',targetsBusy?'正在识别…':'识别可用范围',async()=>{
          targetsBusy=true;render();
          try {const facts=await ctx.identify(); if (current()) targetFacts=facts;}
          catch { if (current()) noteText='无法确认范围，请重新识别。'; }
          finally { if (current()) { targetsBusy=false;render(); } }
        },busy()||targetsBusy));
        if (edit.scope==='person' && targetFacts?.persons.length) {
          root.append(radioGroup('人物',targetFacts.persons.map(f=>({id:f.label,label:'人物 '+f.label})),edit.targetLabel,id=>set('targetLabel',id)));
        }
      }
      if (task==='denoise') root.append(check('local-preserve-texture','保留纹理',edit.preserveTexture,on=>set('preserveTexture',on)),
        check('local-preserve-edges','保留边缘',edit.preserveEdges,on=>set('preserveEdges',on)));
      renderRemove(root);
    }
    function renderRemove(root) {
      root.append(el('h3',needsSelection()?'选区':'本次保护区'));
      const tools=el('div',null,'yj-local-tools');
      for (const [id,[name,key]] of Object.entries(TOOLS)) {
        const b=button('local-tool-'+id,name,()=>selectTool(id),busy() || !needsSelection() && id==='target');
        b.title=name+' ('+key+')';b.setAttribute('aria-pressed',String(tool===id));tools.append(b);
      }
      root.append(tools);
      if (tool==='erase') root.append(el('p',target==='selection'?'橡皮正在擦除目标区':'橡皮正在擦除保护区','tiny'));
      root.append(range('local-radius','画笔半径',Math.round(radius*1000),4,250,1,n=>{radius=n/1000;}));
      if (needsSelection()) root.append(range('local-feather','内缩柔化（像素）',draft.featherPx,0,64,1,n=>{
          if (n===draft.featherPx) return;
          resetComparison();draft={...draft,featherPx:n};syncSurface();
        }));
      root.append(el('p','红色为目标，绿色为保护。自动保护人物，柔化只向选区内部。按住 ⌥ 拖矩形可添加保护区。','tiny'),
        el('p','目标 '+draft.selection.length+' 笔 · 保护 '+draft.protection.length+' 笔','tiny'),
        button('local-clear','清空选区',()=>{draft=board();keyboardRect=null;noteText='';draftChanged();},busy()||(!draft.selection.length&&!draft.protection.length)));
    }
    function renderUpscale(root) {
      const modelOnly=ONLY_3X;
      root.append(el('h3','倍率'),radioGroup('倍率',[2,3,4].map(n=>({
        id:n,label:n+'×',reason:engine==='model' && n!==3?modelOnly:scaleIssue(n),
      })),scale,n=>{if (n===scale) return;resetComparison();scale=n;noteText='';render();}));
      const w=size.w*scale,h=size.h*scale,issue=scaleIssue(scale);
      root.append(el('p','放大对象：当前画面（已含裁剪、扩图） '+size.w+' × '+size.h,'tiny'),
        el('p','输出尺寸：'+w+' × '+h+' · '+(w*h).toLocaleString('zh-CN')+' 像素'+(issue?' · '+issue:''),issue?'notice warn':'tiny'),
        el('p','单张输出像素约 '+Math.ceil(w*h*4/1048576)+' MiB。画布为适屏预览，细节可用 100% 局部对比查看。','tiny'));
      if (ctx.watermark()) root.append(el('p','水印在导出时按放大后的尺寸加一次。','tiny'));
    }
    function rootActions() {
      const root=panel.querySelector('.yj-local');
      root.querySelector('.yj-local-actions')?.remove();
      root.querySelector('[data-f="local-candidate"]')?.parentElement.remove();
      root.querySelector('.yj-local-error,.yj-local-diagnosis')?.remove();
      renderActions(root);
    }
    function adjustSelection() {
      showFaces=true;
      if (needsSelection()) selectTool('target',true);
      else render();
      focus(needsSelection()?surface:panel.querySelector('[aria-label="范围"] [tabindex="0"]'));
    }
    function renderActions(root) {
      if (flight || applying) {
        const progress=el('div',null,'yj-local-actions');
        const status=el('p',applying?'正在保存本地结果…':'正在用 '+chosenLabel()+' 预览…');
        status.setAttribute('role','status');
        progress.append(status,el('progress'));
        if (flight) progress.append(button('local-cancel','取消（Esc）',cancel));
        root.append(progress);return;
      }
      const action=el('div',null,'yj-local-actions');
      const reason=previewIssue();
      if (!candidate) {
        if (error) {
          const box=error.details ? diagnosisCard(error.details,showFaces,toggleFaces,adjustSelection) : failure(error);
          if (error.code==='COPY_REQUIRED')
            box.append(button('local-copy','另存副本…',()=>ctx.transaction.offerCopy()));
          if (task==='remove' && draft.selection.length) box.append(el('p','选区已保留，可以修改后重新预览。','tiny'));
          if (error.code==='HIGH_DEPTH') box.append(button('local-quick','回到快修',()=>ctx.jump('quick')));
          root.append(box);
        }
        const short=task==='remove'?(engine==='classic'?'Repair':'MI-GAN'):
          task==='upscale'?(engine==='classic'?'Lanczos '+scale+'×':'ESPCN 3×'):TASK_NAMES[task];
        const explain=el('p',reason,'tiny');
        explain.dataset.f='local-preview-issue';explain.id='local-preview-issue';
        const start=button('local-preview',(error?'重新预览 · ':'预览 · ')+short,()=>preview(),busy() || !!reason);
        if (reason) start.setAttribute('aria-describedby',explain.id);
        action.append(explain,start);
        if (engine==='model' && (statusFor(task)!=='installed' || FALLBACK.has(error?.code))) {
          const classicIssue=previewIssue('classic');
          action.append(button('local-fallback','改用经典算法预览',()=>preview('classic'),busy() || !!classicIssue));
          if (classicIssue && classicIssue!==reason) action.append(el('p',classicIssue,'tiny'));
        }
        root.append(action);return;
      }
      const other=engine==='model'?'classic':'model';
      const card=el('div',null,'yj-local-card');
      const title=el('h3','候选 · '+candidate.label);
      title.dataset.f='local-candidate';title.tabIndex=-1;
      card.append(title,el('p','对比基准：应用前的当前画面','tiny'));
      if (candidate.selected) card.append(el('p','可处理 '+candidate.editable+' / '+candidate.selected+' 个目标像素','tiny'));
      if (engine==='model') card.append(el('p',MODELS[task].quality,'tiny'));
      for (const warning of candidate.warnings) {
        const message=el('p',warning,'notice warn');
        message.dataset.code=WARNINGS.get(warning);card.append(message);
      }
      card.append(button('local-region','100% 局部对比',event=>openRegion(event.currentTarget)));
      if (candidate.texture?.applied===false) {
        const reasons={insufficientSupport:'合法参考像素不足',notPeriodic:'未检测到稳定周期',poorFit:'周期重建误差过高'};
        card.append(el('p','未启用周期校正，保留原模型结果。'+reasons[candidate.texture.skipReason]+'。','notice'));
      }
      const partial=candidate.details.some(d=>d.partial);
      const adjacent=candidate.details.some(d=>d.advisory===adjacentContact);
      for (const d of candidate.details) {
        if (d.partial) card.append(diagnosisCard(d,showFaces,toggleFaces,adjustSelection));
        else if (d.advisory===adjacentContact) {
          const notice=el('section',null,'notice');
          notice.dataset.code='adjacent-contact';
          notice.append(el('p',adjacentContactMessage),button('local-adjust-selection','调整选区',adjustSelection));
          card.append(notice);
        }
      }
      if (!enhanced()) {
        const state=statusFor(task);
        if (task==='upscale' && scale!==3)
          card.append(button('local-contrast','对照需 3×',()=>{},true));
        else if (other==='model' && state!=='installed') {
          if (state==='missing' || state==='invalid')
            card.append(button('local-contrast-models',state==='missing'?'导入模型后可对照':'修复模型后可对照',
              event=>openModels(event.currentTarget,state==='invalid'?'local-uninstall-'+task:undefined)));
          else card.append(el('p',STATUS[state],'tiny'));
        } else {
          const detail=el('p','对照会替换当前预览。要看上一次效果，需重新预览。','tiny');
          detail.id='local-contrast-note';
          const alternate=button('local-contrast',(compared.has(other)?'重新预览：':'对照：')+chosenLabel(other),
            ()=>preview(other,true),!!previewIssue(other));
          alternate.setAttribute('aria-describedby',detail.id);
          card.append(detail,alternate);
        }
      }
      root.append(card);
      const confirm=button('local-apply',partial?'仅应用可处理区域':adjacent?'应用':'应用 ⌘↵',apply);
      confirm.classList.add('main');action.classList.add('yj-local-confirm');
      action.append(button('local-cancel','取消',cancel),confirm);root.append(action);
    }
    function toggleFaces() { showFaces=!showFaces;render(); }
    function cancel() {
      if (!current() || applying || !disarm()) return;
      noteText='';error=null;showFaces=false;ctx.toast('已取消，照片没有改变。');render();focusKey('local-preview');
    }
    on(document,'keydown',event=>{
      if (!current() || document.querySelector('dialog[open]')) return;
      const typing=event.target.matches?.('input,textarea,select,[contenteditable]');
      const eat=()=>{event.preventDefault();event.stopImmediatePropagation();};
      if (event.key==='Escape' && (flight || candidate) && !applying) {eat();cancel();return;}
      if ((event.metaKey || event.ctrlKey) && event.key==='Enter' && !typing && !blocked()) {
        if (candidate?.details.some(d=>d.advisory)) {eat();return;}
        if (candidate?.details.some(d=>d.partial) || candidate?.warnings.length) return;
        eat();if (candidate) void apply();else void preview();return;
      }
      if (typing || event.metaKey || event.ctrlKey || event.altKey || blocked() || task==='upscale') return;
      const command=Object.keys(TOOLS).find(k=>TOOLS[k][1].toLowerCase()===event.key.toLowerCase());
      if (command) {eat();selectTool(command);return;}
      if (['[',']'].includes(event.key) && !busy()) {
        eat();radius=bounded(Math.round(radius*1000)+(event.key==='['?-4:4),4,250)/1000;render();return;
      }
      if (event.target!==surface || tool!=='rect' || !canDraw()) return;
      if (event.key==='Enter') {
        eat();
        if (!keyboardRect) { keyboardRect=[.4,.4,.2,.2];draw(); }
        else {
          const rect=keyboardRect;keyboardRect=null;
          addShape(needsSelection()?'selection':'protection',{op:'add',rect});
        }
      } else if (keyboardRect && event.key.startsWith('Arrow')) {
        eat();
        const [x,y,w,h]=keyboardRect,delta={ArrowLeft:[-.01,0],ArrowRight:[.01,0],ArrowUp:[0,-.01],ArrowDown:[0,.01]}[event.key];
        if (event.shiftKey) keyboardRect=[x,y,bounded(w+delta[0],.01,1-x),bounded(h+delta[1],.01,1-y)];
        else keyboardRect=[bounded(x+delta[0],0,1-w),bounded(y+delta[1],0,1-h),w,h];
        draw();
      }
    },{capture:true});
    function leave(keep=false) {
      if (!alive) return;
      if (enhanced()) enhancementBoards[task]=draft;
      else if (task==='remove') removeBoard=draft;
      if (keep) parked={p,history,projectEpoch:ctx.projectEpoch,draft,task,scale,engines,tool,target,radius,unloaded,edits,
        enhancementBoards,removeBoard,periodic};
      if (disarm()) ctx.toast('未应用的本地预览已取消。');
      alive=false;abortGesture();
      management?.box.close();
      document.querySelectorAll('.yj-local-dialog[open]').forEach(box=>box.close());
      lifetime.abort();resize.disconnect();frameObserver.disconnect();textObserver.disconnect();hintObserver.disconnect();
      compare.remove();surface.remove();faces.remove();
      if (active?.leave===leave) active=null;
    }
    active={matches,render,leave,cancel,hasTicket:()=>!!(flight||candidate),busy,wait:()=>retiring};
    render();void refreshModels();
  }

  window.LocalTools=Object.freeze({
    mount,labelFor,taskLabel,resultTask,localSpec,planMask,faceOverlay,diagnosisCard,
    checkedPreview,checkedResult,checkedError,sameBinding,image,uuid,isHigh,cancelNative,release,
    error:code=>({ok:false,code,message:ERRORS[code]??ERRORS.INVALID}),
    leave:()=>active?.leave(true),
    invalidate:()=>{clearParked();active?.leave();},
    cancel:()=>active?.cancel(),
    hasTicket:()=>active?.hasTicket()===true,
    wait:()=>retiring,
  });
})();
