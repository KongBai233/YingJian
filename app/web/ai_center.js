/* 影简 · AI 接入中心。档案、授权、密钥与用量由原生管理。 */
(() => {
  'use strict';
  const kinds = {ollama:'Ollama', openai:'OpenAI 兼容 API（含 LM Studio）', anthropic:'Anthropic 兼容 API',
    claude:'Claude Code', codex:'Codex CLI', gemini:'Gemini CLI', agnesImage:'Agnes Image 2.5 Flash',
    openaiImage:'OpenAI 图像编辑', geminiImage:'Gemini 图像编辑'};
  const cli = {claude:'claude auth login', codex:'codex login', gemini:'运行 gemini，选择 Sign in with Google'};
  const cliStates = {missing:'未发现', invalid:'文件校验失败', unsupported:'已发现，暂不支持推理',
    verified:'暂不支持登录复用', simulated:'模拟检测'};
  const imageTasks = [['outpaint','生成式扩图'],['generativeRemove','选区消除'],['changeClothes','参考图换装'],['backgroundGen','背景生成']];
  const tasks = {imageEdit:'图像编辑',imageTest:'图像连接测试',...Object.fromEntries(imageTasks)};
  const imageKinds = new Set(['agnesImage','openaiImage','geminiImage']);
  const errorText = {
    OK:'成功', INVALID:'参数不符合要求', NOT_FOUND:'档案不存在', CONFLICT:'设置冲突',
    STORAGE:'存储失败', KEYCHAIN:'系统钥匙串不可用', OFFLINE:'离线模式', CONSENT_REQUIRED:'尚未授权此云端',
    NO_KEY:'缺少本档密钥', AUTH:'认证失败，请检查本档密钥', FORBIDDEN:'服务拒绝访问',
    RATE_LIMIT:'服务限流或额度不足', MODEL:'模型不可用', NETWORK:'无法连接', TIMEOUT:'请求超时',
    HTTP:'服务返回错误', BAD_RESPONSE:'响应格式异常', TLS:'证书或安全连接失败', REDIRECT:'已拒绝重定向',
    TOO_LARGE:'响应超过大小限制', UNSAFE_INPUT:'输入含敏感或越权内容', UNSAFE_PLAN:'方案超出允许的编辑范围',
    CANCELLED:'已取消', STALE:'请求已失效', CLI_MISSING:'未发现 CLI', CLI_INVALID:'CLI 校验失败',
    CLI_UNSUPPORTED:'CLI 推理暂未支持', CLI_FAILED:'CLI 运行失败',
  };
  const sources = {rules:'本地规则',local:'本机模型',localImage:'本地图像模型',cloud:'云端模型',cloudImage:'云端图像模型',simulated:'模拟图像模型',cli:'CLI'};
  const fmt = value => Number.isSafeInteger(value) && value >= 0 ? String(value) : '未返回';
  const elapsed = value => fmt(value) + (fmt(value) === '未返回' ? '' : ' 毫秒');
  const profiles = () => config?.profiles || [];
  const profileName = id => {
    const p = profiles().find(item => item.id === id);
    if (!p) return '已移除的档案';
    const sameName = profiles().filter(item => item.name === p.name);
    return p.name + (sameName.length > 1 ? '（同名 ' + (sameName.indexOf(p)+1) + '）' : '');
  };
  let config = null, configRead = 0;
  function node(tag, text, cls) {
    const e = document.createElement(tag);
    if (text != null) e.textContent = text;
    if (cls) e.className = cls;
    return e;
  }
  function button(text, action, disabled = false) {
    const b = node('button', text, 'small');
    b.type = 'button';
    b.disabled = disabled;
    b.onclick = action;
    return b;
  }
  function field(title, input) {
    const label = node('label', title);
    label.append(input);
    return label;
  }
  function input(value, type = 'text') {
    const e = node('input');
    e.type = type;
    if (type === 'checkbox') e.checked = value;
    else e.value = value;
    return e;
  }
  function select(entries, value) {
    const e = node('select');
    for (const [key, label] of entries) {
      const op = node('option', label);
      op.value = key;
      e.append(op);
    }
    e.value = value;
    return e;
  }
  function group(parent, title) {
    const section = node('section', null, 'ai-card');
    section.append(node('h3', title));
    parent.append(section);
    return section;
  }
  function row(...children) {
    const div = node('div', null, 'ai-actions');
    div.append(...children);
    return div;
  }
  async function op(name, data = {}) {
    try { return await YJ.call(name, data); }
    catch { return {ok:false, message:'原生 AI 接口暂不可用，可使用本地规则。'}; }
  }
  function failure(result) {
    return result?.message || (Object.hasOwn(errorText,result?.code) && errorText[result.code]) || '请求未完成，请重试。';
  }
  async function read() {
    const index = ++configRead;
    const r = await op('aiGetConfig');
    if (index === configRead) {
      config = r?.ok === true ? r : null;
    }
    return r;
  }
  function cancel(requestId) { if (requestId) void op('aiCancelRequest', {requestId}); }
  function resultView(res) {
    const root = node('div', null, 'ai-source');
    const source = res.source;
    if (source && Object.hasOwn(sources,source.type)) {
      root.append(node('strong', sources[source.type] + (source.model ? ' · ' + source.model : '')));
      if (source.simulated === true) root.append(node('strong','模拟','ai-simulated'));
    }
    if (res.elapsedMs != null) root.append(node('p', '本次耗时 ' + elapsed(res.elapsedMs), 'ai-note'));
    if (Array.isArray(res.attempts) && res.attempts.length) {
      const list = node('ol', null, 'ai-list');
      for (const a of res.attempts) {
        const status = Object.hasOwn(errorText,a.code) ? errorText[a.code] : '未完成';
        list.append(node('li', profileName(a.id) + ' · ' + (a.sent === true ? '已发送' : '未发送') + ' · ' + status + ' · ' + elapsed(a.elapsedMs)));
      }
      root.append(list);
    }
    if (res.usageSaved === false) root.append(node('p','本次用量保存失败。','ai-note ai-warn'));
    return root;
  }

  function mount(root) {
    let alive = true, loading = true, writing = false, editId = '', testing = null, tested = null, selected = '', removeId = '';
    let usage = null, detected = null, cliId = null, profileDraft = null, routeDraft = null, message = '正在读取配置…';
    const live = () => alive && root.isConnected && root.closest('dialog')?.open;
    const available = () => !loading && !writing && !testing && !cliId;
    const show = (text, warn = false) => {
      message = text;
      if (live()) {
        const status = root.querySelector('[role="status"]');
        status.textContent = message;
        status.classList.toggle('ai-warn',warn);
      }
    };
    async function write(name, data, onSuccess) {
      if (!available()) return;
      writing = true;
      message = '正在更新…';
      render();
      const r = await op(name,data);
      if (r?.ok === true) {
        onSuccess?.(r);
        const fresh = await read();
        message = fresh?.ok ? '已更新。' : '操作已完成，重新读取配置失败。';
      } else message = failure(r);
      writing = false;
      render();
      show(message, r?.ok !== true);
    }
    async function refreshUsage() {
      const r = await op('aiGetUsage');
      if (!live()) return;
      usage = r?.ok ? r.rows : null;
      render();
      if (!r?.ok) show(failure(r),true);
    }
    async function test(id) {
      if (!available() || config?.offline !== false) return;
      const requestId = crypto.randomUUID();
      testing = requestId;
      tested = null;
      message = '正在测试这一档案…';
      render();
       const image = imageKinds.has(profiles().find(item => item.id === id)?.kind);
       const r = await op(image ? 'aiTestImage' : 'aiTestConnection',{id,requestId});
      if (!live() || testing !== requestId) return;
      testing = null;
      tested = r?.requestId === requestId ? r : null;
       message = tested?.ok === true && (tested.available === true || tested.capability === 'imageEdit')
        ? (tested.source?.simulated === true ? '模拟测试通过。' : '连接测试通过，该档案返回了可用方案。')
        : failure(r);
      render();
      await refreshUsage();
    }
    function stopTest() {
      const id = testing;
      testing = null;
      if (!id) return;
      cancel(id);
      message = '已取消连接测试。';
      render();
    }

    function renderProfiles(parent, disabled) {
      const section = group(parent,'模型档案');
      const all = profiles();
      const list = select([['','选择档案…'], ...all.map(p => [p.id,profileName(p.id) + ' · ' + p.model])], selected);
      list.disabled = disabled;
      list.onchange = () => {
        if (list.value !== selected) { selected = list.value; editId = ''; profileDraft = null; removeId = ''; tested = null; render(); }
      };
      section.append(row(field('现有档案',list), button('新增档案', () => {
        editId = 'new'; profileDraft = null; removeId = ''; render();
        root.querySelector('.ai-profile-form input')?.focus();
      }, disabled || all.length >= 32)));
      const p = all.find(item => item.id === selected);
      if (p) {
         const canSecret = ['openai','anthropic',...imageKinds].includes(p.kind);
         const remote = canSecret && p.local === false && !imageKinds.has(p.kind);
        const cliProfile = Object.hasOwn(cli,p.kind);
         section.append(node('p',kinds[p.kind] + ' · ' + (p.local ? '本机回环' : remote ? '云端' : imageKinds.has(p.kind) ? '图像模型' : 'CLI 暂未支持'), 'ai-note'),
          node('p',p.baseURL,'ai-address'));
        if (canSecret) section.append(node('p',p.hasSecret ? '密钥已设置' : '密钥未设置','ai-note'),
          row(button(p.hasSecret ? '替换密钥…' : '设置密钥…', () => write('aiSaveSecret',{id:p.id}),disabled),
            button('清除密钥', () => write('aiClearSecret',{id:p.id}),disabled || !p.hasSecret)));
        if (remote) section.append(node('p',p.cloudConsent ? '本次运行已同意此档云端调用。' : '此档云端尚未授权。','ai-note'),
          button(p.cloudConsent ? '撤回本次云端同意' : '阅读说明并同意…',
            () => { stopTest(); void write('aiGrantCloudConsent',{id:p.id,granted:!p.cloudConsent}); },writing || !!cliId || config.offline));
        section.append(row(
          button('编辑档案', () => { editId=p.id; profileDraft=null; render(); },disabled),
          button('删除档案…', () => { removeId=p.id; render(); },disabled),
          button('测试此档连接', () => test(p.id),disabled || config.offline || cliProfile || (remote && !p.cloudConsent)),
          ...(testing ? [button('取消连接测试',stopTest)] : [])));
        if (removeId === p.id) section.append(node('p','删除会清除这一档案的密钥和用量记录。','ai-note ai-warn'),
          row(button('确认删除',() => write('aiDeleteProfile',{id:p.id},() => {
            selected=''; removeId=''; routeDraft=null; tested=null;
            if (editId===p.id) { editId=''; profileDraft=null; }
          }),disabled), button('保留档案',() => { removeId=''; render(); },disabled)));
        if (tested) section.append(resultView(tested));
      }
      if (!editId) return;
      const saved = all.find(item => item.id === editId);
      const draft = profileDraft ??= {name:saved?.name ?? '',kind:saved?.kind ?? 'ollama',baseURL:saved?.baseURL ?? '',model:saved?.model ?? ''};
       const name = input(draft.name);
       name.maxLength = 40;
       const kind = select(Object.entries(kinds),draft.kind);
       if (saved) {
         const wasImage = imageKinds.has(saved.kind);
         for (const option of kind.options) {
           option.disabled = imageKinds.has(option.value) !== wasImage;
         }
       }
       const isCLI = Object.hasOwn(cli,kind.value);
      const base = input(draft.baseURL);
      base.maxLength = 512;
      base.placeholder = {ollama:'http://127.0.0.1:11434',openai:'http://127.0.0.1:1234/v1',anthropic:'HTTPS 服务根地址'}[kind.value] || '';
       const model = input(draft.model);
       model.maxLength = 128;
       if (kind.value === 'agnesImage') { draft.model = 'agnes-image-2.5-flash'; model.value = draft.model; }
        [name,kind,base,model].forEach(e => { e.disabled=disabled || kind.value === 'agnesImage' && e === model; e.autocomplete='off'; });
      name.oninput = () => { draft.name=name.value; };
      base.oninput = () => { draft.baseURL=base.value; };
      model.oninput = () => { draft.model=model.value; };
       kind.onchange = () => {
         if (saved && imageKinds.has(saved.kind) !== imageKinds.has(kind.value)) return;
         draft.kind=kind.value; draft.baseURL=''; if (kind.value === 'agnesImage') draft.model='agnes-image-2.5-flash'; render(); root.querySelector('.ai-profile-form select')?.focus();
       };
      const fields = node('div',null,'ai-profile-form ai-setting-fields');
      fields.append(field('名称',name),field('接口类型',kind),...(isCLI ? [] : [field('服务基础地址',base)]),field('模型名',model));
      section.append(fields, row(button('保存档案',() => write('aiSaveProfile',{
        ...(saved ? {id:saved.id} : {}), name:draft.name.trim(), kind:draft.kind,
        baseURL:isCLI ? '' : draft.baseURL.trim(), model:draft.model.trim(),
      },r => { selected=r.profile.id; editId=''; profileDraft=null; tested=null; }),disabled),
      button('取消编辑',() => { editId=''; profileDraft=null; render(); },disabled)));
    }

    function renderRouting(parent, disabled) {
      const section = group(parent,'中文指令路由');
      const route = routeDraft ??= {...config.routing, backups:config.routing.backups.slice()};
       const choices = profiles().filter(p => !imageKinds.has(p.kind)).map(p => [p.id,profileName(p.id) + ' · ' + p.model + (Object.hasOwn(cli,p.kind) ? '（未支持）' : '')]);
      const primary = select([['','本地规则'], ...choices],route.primary || '');
      const timeout = input(route.timeoutMs,'number');
      Object.assign(timeout,{min:500,max:60000,step:1});
      const fallback = input(route.fallbackLocal,'checkbox');
      primary.onchange = () => { route.primary=primary.value || null; if (!route.primary) route.backups=[]; render(); root.querySelector('.ai-route-fields select')?.focus(); };
      timeout.oninput = () => { route.timeoutMs=timeout.value; };
      fallback.onchange = () => { route.fallbackLocal=fallback.checked; };
      const fields = node('div',null,'ai-route-fields ai-setting-fields');
      fields.append(field('主选',primary));
      for (let i=0;i<3;i++) {
        const backup = select([['','无'],...choices],route.backups[i] || '');
        backup.disabled = disabled || !route.primary;
        backup.onchange = () => { route.backups[i]=backup.value; };
        fields.append(field('备用 ' + (i+1),backup));
      }
      [primary,timeout,fallback].forEach(e => { e.disabled=disabled; });
      fields.append(field('每档超时（毫秒）',timeout),field('全部失败时回退本地规则',fallback));
      section.append(fields,
        node('p','仅按顺序尝试已获准的备用档案。超时后切换云端备用可能产生额外费用。','ai-note'),
        button('保存路由',() => {
          const backups = route.backups.filter(Boolean), timeoutMs = Number(route.timeoutMs);
          if (new Set([route.primary,...backups]).size !== 1+backups.length ||
              !Number.isInteger(timeoutMs) || timeoutMs < 500 || timeoutMs > 60000) {
            show('主选与备用须不同，每档超时须为 500 到 60000 的整数。',true); return;
          }
          void write('aiSetRouting',{primary:route.primary,backups,fallbackLocal:route.fallbackLocal,timeoutMs},() => { routeDraft=null; });
        },disabled));
    }

    function renderImageRouting(parent, disabled) {
      const section = group(parent, '图像生成路由');
      const route = {...(config.imageRouting || {})};
       const choicesFor = task => [['', '未配置']].concat(profiles().filter(p => imageKinds.has(p.kind) &&
         (!Array.isArray(p.capabilities) || p.capabilities.includes(task))).map(p => [p.id,profileName(p.id) + ' · ' + p.model]));
       const fields = node('div',null,'ai-setting-fields');
       for (const [key,label] of imageTasks) {
         const box = select(choicesFor(key), route[key] || '');
        box.disabled = disabled;
        box.onchange = () => { route[key] = box.value || null; };
        fields.append(field(label,box));
      }
      section.append(fields,
        node('p','每次图像生成都重新确认发送范围。无路由、离线或缺密钥时不会构造图像请求；本机回环也不能保证服务不转发。','ai-note'),
        button('保存图像路由',() => void write('aiSetImageRouting',Object.fromEntries(imageTasks.map(([key]) => [key,route[key] || null]))),disabled));
    }

    async function cliAction(name, data) {
      if (!available()) return;
      cliId = name;
      render();
      const r = await op(name,data);
      if (!live()) return;
      cliId = null;
      if (r?.ok) {
        if (name==='aiDetectCLI') detected=r.tools;
        else detected=[...(detected || []).filter(v => v.tool!==data.tool),r.tool];
        message='已更新 CLI 检测结果。';
      } else message=failure(r);
      render();
      show(message,r?.ok!==true);
    }
    function renderCLI(parent, disabled) {
      const section = group(parent,'CLI 检测与定位');
      section.append(node('p','CLI 登录复用暂未支持。发现或定位文件只表示检测结果。请使用本地模型或兼容 API 推理。','ai-note'),
        button('检测 CLI',() => cliAction('aiDetectCLI',{}),disabled));
      for (const [tool, hint] of Object.entries(cli)) {
        const entry = detected?.find(item => item.tool === tool);
        const state = entry && Object.hasOwn(cliStates,entry.status) ? cliStates[entry.status] : '未检测';
        const status = entry?.simulated === true ? '模拟 · '+state : state;
        const line = row(node('strong',kinds[tool]),node('span',status,entry?.simulated ? 'ai-simulated' : ''),
          button('定位 '+kinds[tool]+'…',() => cliAction('aiLocateCLI',{tool}),disabled));
        section.append(line,node('p','登录指引 '+hint,'ai-note'));
      }
    }
    function renderUsage(parent, disabled) {
      const section = group(parent,'实际用量');
      section.append(button('刷新用量',refreshUsage,disabled));
      if (!usage?.length) {
        section.append(node('p',usage ? '暂无请求记录。' : '尚未读取用量。','ai-note'));
        return;
      }
      const table = node('table');
      const heads = ['档案','用途','请求','成功','失败','取消','最近耗时（毫秒）','输入 tokens','输出 tokens','总 tokens'];
      const head = table.createTHead().insertRow();
      heads.forEach(label => head.append(node('th',label)));
      for (const item of usage) {
        const tr = table.createTBody().insertRow();
        const nums = ['requests','success','failed','cancelled','lastMs','prompt_tokens','completion_tokens','total_tokens'];
         [profileName(item.id),item.task==='test' ? '连接测试' : (tasks[item.task] || '中文指令'), ...nums.map(key => fmt(item[key]))]
          .forEach(value => tr.append(node('td',value)));
      }
      const container = node('div',null,'ai-usage');
      container.append(table);
      section.append(container);
    }
    function render() {
      if (!live()) return;
      const box = node('div',null,'ai-center');
      const disabled = !available();
      const notice = node('p',message,'ai-note');
      notice.setAttribute('role','status');
      box.append(notice);
      if (loading) {
        box.append(node('p','正在读取配置，请稍候…','ai-note'));
        root.replaceChildren(box);
        return;
      }
      const mode = group(box,'连接模式');
      mode.append(node('p','可用路径为本机模型（Ollama、LM Studio）和兼容 API。只使用可信本地推理服务，回环地址只说明首次连接在本机。localhost 固定连接 127.0.0.1。','ai-note'),
        node('p','每次启动默认离线。退出离线本身不会发送请求，也不代表同意云端调用。调用云端前请逐档点击「阅读说明并同意…」，在系统面板确认。模型仅接收指令、人物编号和调色值。','ai-note'));
      if (config) {
        const hasAPI = profiles().some(p => !Object.hasOwn(cli,p.kind));
        mode.append(node('strong',config.offline ? '当前离线 · 中文指令使用本地规则' : '已退出离线 · 本机可调用，云端需逐档原生同意'),
          button(config.offline ? '退出离线模式' : '返回离线模式',
            () => { stopTest(); void write('aiSetOffline',{offline:!config.offline}); },writing || !!cliId || (config.offline && !hasAPI)));
        if (config.offline && !hasAPI) mode.append(node('p','请先添加一个本机模型或兼容 API 档案。','ai-note'));
         renderProfiles(box,disabled);
         renderRouting(box,disabled);
         renderImageRouting(box,disabled);
      } else mode.append(button('重试读取配置',load,disabled));
      renderCLI(box,disabled);
      renderUsage(box,disabled);
      root.replaceChildren(box);
    }
    async function load() {
      if (writing || testing || cliId) return;
      writing = true;
      render();
      const r = await read();
      if (!live()) return;
      writing = false;
      loading = false;
      message = r?.ok ? '' : failure(r);
      render();
      if (r?.ok) void refreshUsage();
    }
    void load();
    return () => { alive=false; stopTest(); };
  }

  window.AICenter = Object.freeze({mount,read,op,failure,cancel,resultView,useModels:() => config?.offline === false && !!config.routing?.primary});
})();
