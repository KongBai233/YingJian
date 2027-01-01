/* 影简 · 本地素材中心 */
'use strict';
(() => {
  const kinds = {recipe:'配方',cube:'色表',background:'背景',reference:'换装参考',sticker:'贴纸'};
  const licenses = {unknown:'未知',own:'自制',cc0:'CC0',commercial:'已购商用',noncommercial:'仅非商用'};
  const statuses = {ready:'可用',missing:'缺失',changed:'文件已变更',invalid:'格式无效',unsafe:'位置不可用'};
  const filterNames = {all:'全部',favorite:'收藏',invalid:'失效',duplicate:'重复'};
  const sel = ({id,version,kind}) => ({id,version,kind});
  const png = src => typeof src === 'string' && /^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(src);
  async function op(name, input) {
    const res = await window.YJ.call(name,input);
    if (res?.cancelled) return res;
    if (res?.ok !== true) throw Object.assign(Error(res?.message || '本地素材操作失败，请重试。'),{code:res?.code});
    return res;
  }
  function el(tag,text,attrs={}) {
    const node = document.createElement(tag);
    if (text) node.textContent = text;
    for (const [key,value] of Object.entries(attrs)) node.setAttribute(key,value);
    return node;
  }
  function button(text,handler) {
    const node = el('button',text,{type:'button',class:'small'});
    node.onclick = handler;
    return node;
  }
  function select(label,options,value,handler) {
    const node = el('select','',{'aria-label':label});
    for (const [key,text] of Object.entries(options)) node.append(el('option',text,{value:key}));
    node.value = value;
    node.onchange = () => handler(node.value);
    return node;
  }
  let active;
  function open({kind='all',consume,applyReady=true,blockReason,onClose,replaceSticker=false}={}) {
    if (active?.open) return;
    const dlg = active = el('dialog','',{id:'materialsDlg','aria-labelledby':'materialTitle',class:'materials-dlg'});
    const caption = el('h2','本地素材中心',{id:'materialTitle'});
    const titleRow = el('header','',{class:'materials-bar'});
    const controls = el('div','',{class:'materials-bar'});
    const rootsHost = el('div','',{class:'materials-bar'});
    const status = el('p','',{role:'status',class:'materials-status'});
    const grid = el('div','',{class:'materials-list'});
    const detail = el('section','',{class:'materials-detail','aria-label':'素材详情'});
    const content = el('div','',{class:'materials-content'});
    content.append(grid,detail);
    let selectedId = null, selectedRow = null;
    const trigger = document.activeElement;
    const footer = el('footer','',{class:'materials-bar'});
    const tabs = el('div','',{class:'materials-bar',role:'tablist','aria-label':'素材分类'});
    const live = () => dlg.open && active === dlg;
    const state = {kind,rootId:'all',query:'',filter:'all',offset:0,limit:48};
    let roots = [], revision = 0, timer, busy = false, scanId, observer, finished = false, closeNotified = false;
    let thumbnailQueue = Promise.resolve(), afterClose;
    const lockable = [];
    const managed = node => { lockable.push(node);return node; };
    const dismiss = button('关闭',() => dlg.close());
    const stop = button('取消扫描',async () => {
      if (!scanId) return;
      stop.disabled = true;
      try { await op('materialCancel',{scanId}); } catch (error) { status.textContent = error.message; }
    });
    stop.hidden = true;
    titleRow.append(caption,dismiss);
    const search = el('input','',{type:'search',maxlength:80,placeholder:'搜索本地素材','aria-label':'搜索本地素材'});
    search.oninput = () => {
      state.query = [...search.value].slice(0,80).join('');
      ++revision;
      observer?.disconnect();
      grid.replaceChildren();
      detail.replaceChildren();
      footer.replaceChildren();
      status.textContent = '正在搜索…';
      clearTimeout(timer);
      timer = setTimeout(reset,150);
    };
    const categoryNote=el('p','',{class:'materials-info'});
    const explainCategory = () => {
      categoryNote.textContent = category.value==='auto'?'自动分类会把 PNG 归入「背景」。要作为贴纸，请选「贴纸」。':
        category.value==='sticker'?'贴纸目录仅索引本机单帧透明 PNG。':'';
      categoryNote.hidden = !categoryNote.textContent;
    };
    const category = select('新目录素材类型',{auto:'自动分类',...kinds},kind === 'all' ? 'auto' : kind,explainCategory);
    explainCategory();
    const filter = select('筛选素材',filterNames,'all',value => {state.filter=value;reset();});
    const root = select('素材目录',{all:'所有目录'},'all',value => {state.rootId=value;reset();});
    const changeScan = (name, params) => async () => {
      scanId = crypto.randomUUID();
      stop.disabled = false;
      stop.hidden = false;
      try { return await op(name,{...params,scanId}); }
      finally { scanId = null;stop.hidden = true; }
    };
    function lock(value) {
      busy = value;
      for (const node of lockable) node.disabled = value;
      for (const node of dlg.querySelectorAll('.materials-content button,.materials-content select,footer button,.materials-scope button,.materials-tabs button')) {
        if (value) {
          node.dataset.wasDisabled = String(node.disabled);
          node.disabled = true;
        } else if (Object.hasOwn(node.dataset,'wasDisabled')) {
          node.disabled = node.dataset.wasDisabled === 'true';
          delete node.dataset.wasDisabled;
        }
      }
      dismiss.disabled = value;
    }
    const mutate = (label,work) => async () => {
      if (!live() || busy) return;
      ++revision;observer?.disconnect();clearTimeout(timer);lock(true);status.textContent = label;
      let message = '';
      try {
        const res = await work();
        if (res?.cancelled) message = '已取消。';
        else if (res && Number.isInteger(res.added)) message = `更新 ${res.added} 项 · 跳过 ${res.skipped} 项 · 无效 ${res.invalid} 项。`;
      } catch (error) { message = error.message || '操作失败，请重试。'; }
      finally {
        lock(false);
        if (live()) void load(message);
      }
    };
    const add = button('添加目录…',() => mutate('正在读取本地目录…',changeScan('materialAdd',{category:category.value}))());
    const refresh = button('刷新目录',() => mutate('正在刷新本地索引…',async () => {
      const targets = roots.filter(item => state.rootId === 'all' || state.rootId === item.rootId);
      for (const item of targets) {
        const res = await changeScan('materialRefresh',{rootId:item.rootId})();
        if (res?.cancelled) return res;
      }
    })());
    [search,filter,root,category,add,refresh].forEach(managed);
    controls.append(search,filter,category,add,refresh,stop);
    rootsHost.classList.add('materials-scope');
    tabs.classList.add('materials-tabs');
    const remove = (title,input) => {
      const dialog = el('dialog','',{class:'materials-confirm','aria-label':'移除索引'});
      const cancel = button('返回',()=>dialog.close());
      const confirm = button('仅移除索引',() => {
        dialog.close();
        if (Object.hasOwn(input,'rootId') && state.rootId === input.rootId) state.rootId = 'all';
        void mutate('正在移除索引…',()=>op('materialRemove',input))();
      });
      dialog.append(el('p',`从索引移除「${title}」？源文件和已应用到工程的内容会保留。`),cancel,confirm);
      dialog.onclose = () => dialog.remove();
      dlg.append(dialog);
      dialog.showModal();
      cancel.focus();
    };
    function rootControls() {
      root.replaceChildren(el('option','所有目录',{value:'all'}));
      for (const item of roots) root.append(el('option',item.label,{value:item.rootId}));
      if (!roots.some(item => item.rootId === state.rootId)) state.rootId = 'all';
      root.value = state.rootId;
      rootsHost.replaceChildren(root);
      const item = roots.find(row => row.rootId === state.rootId);
      if (!item) return;
      rootsHost.append(el('span',statuses[item.status] || item.status),
        button('重选目录…',mutate('正在重新定位目录…',changeScan('materialRelocateRoot',{rootId:item.rootId}))),
        button('移除目录索引…',() => remove(item.label,{rootId:item.rootId})));
    }
    function row(item,rev) {
      const card = el('article','',{class:'materials-card'});
      const slot = el('div','',{class:'materials-thumb','aria-hidden':'true'});
      slot.textContent = kinds[item.kind];
      const pick = button('',()=>chooseDetail(item,card,slot));
      pick.className = 'materials-pick';
      pick.setAttribute('aria-pressed','false');
      pick.dataset.kind = item.kind;
      pick.append(slot,el('strong',item.label),
        el('span',[item.favorite ? '★' : '',statuses[item.status],item.duplicates > 1 ? `重复 ${item.duplicates}` : ''].filter(Boolean).join(' · '),{class:'materials-info'}));
      card.append(pick);
      card.dataset.id = item.id;
      card.classList.toggle('unavailable',item.status !== 'ready');
      card.select = () => chooseDetail(item,card,slot);
      pick.onkeydown = event => {
        if (event.key === 'Enter') {
          const primary = detail.querySelector('[data-primary]');
          if (selectedId === item.id && primary && !primary.disabled) { event.preventDefault();primary.click(); }
          return;
        }
        const buttons = [...grid.querySelectorAll('.materials-pick')];
        const columns = getComputedStyle(grid).gridTemplateColumns.split(' ').length;
        const offset = {ArrowLeft:-1,ArrowRight:1,ArrowUp:-columns,ArrowDown:columns}[event.key];
        if (!offset) return;
        event.preventDefault();
        const next = buttons[Math.max(0,Math.min(buttons.length-1,buttons.indexOf(pick)+offset))];
        next.focus();next.closest('article').select();
      };
      if (item.status === 'ready') {
        slot.loadThumbnail = () => {
          thumbnailQueue = thumbnailQueue.then(async () => {
            if (!live() || revision !== rev || !slot.isConnected) return;
            try {
              const result = await op('materialThumbnail',sel(item));
              if (live() && revision === rev && slot.isConnected && png(result.thumb)) {
                const img = el('img','',{alt:'',src:result.thumb});
                slot.replaceChildren(img);
                if (selectedRow === card) detail.querySelector('.materials-detail-image')?.replaceChildren(img.cloneNode());
              }
            } catch {}
          });
        };
        if (observer) observer.observe(slot); else slot.loadThumbnail();
      }
      return card;
    }
    function chooseDetail(item,card,slot) {
      if (busy) return;
      selectedId = item.id;
      selectedRow?.querySelector('.materials-pick')?.setAttribute('aria-pressed','false');
      selectedRow = card;
      card.querySelector('.materials-pick').setAttribute('aria-pressed','true');
      const preview = el('div','',{class:'materials-detail-image','data-kind':item.kind});
      if (slot.firstElementChild) preview.append(slot.firstElementChild.cloneNode());
      else preview.textContent = kinds[item.kind];
      const source = roots.find(root => root.rootId === item.rootId);
      const facts = [kinds[item.kind],statuses[item.status],item.width ? `${item.width} × ${item.height}` : '',`${item.size} 字节`].filter(Boolean);
      if (item.kind==='sticker' && item.status==='ready') facts.push('含透明');
      if (source) facts.push(source.label);
      detail.replaceChildren(el('h3',item.label),preview,el('p',facts.join(' · '),{class:'materials-info'}));
      const actions = el('div','',{class:'materials-bar materials-detail-actions'});
      const update = (favorite,license) => mutate('正在更新索引…',()=>op('materialUpdate',{...sel(item),favorite,license}))();
      const favorite = button(item.favorite ? '已收藏' : '收藏',() => update(!item.favorite,item.license));
      favorite.setAttribute('aria-pressed',String(!!item.favorite));
      actions.append(favorite,select('许可备注',licenses,item.license,value => update(item.favorite,value)));
      if (item.status !== 'ready') actions.append(button('重新定位…',mutate('正在重新定位素材…',()=>op('materialRelocate',sel(item)))));
      actions.append(button('移除索引…',() => remove(item.label,sel(item))));
      const choose = (label,intent) => {
        const node = button(label,mutate(item.kind==='sticker'?'正在清理并添加贴纸…':'正在核对素材…',async () => {
          const outcome = await consume?.(sel(item),intent);
          if (outcome === false) return;
          if (typeof outcome === 'function') {
            afterClose = outcome;
            dlg.close();
            return;
          }
          if (intent !== 'import' && live()) { finished = true;dlg.close(); }
          else if (live()) status.textContent = '已导入我的配方。';
        }));
        node.disabled = !consume || (intent !== 'import' && (!applyReady || !!blockReason?.(item.kind)));
        if (intent === 'apply') node.dataset.primary = '';
        actions.append(node);
      };
      if (item.status === 'ready') {
        choose({recipe:'预览配方',cube:'预览色表',background:'用作换底背景',reference:'用作换装参考',sticker:replaceSticker?'替换为这张':'添加到照片'}[item.kind],'apply');
        if (item.kind === 'recipe') choose('导入我的配方','import');
      }
      detail.append(actions);
      const unavailable = blockReason?.(item.kind);
      if (unavailable) detail.append(el('p',unavailable,{class:'materials-info'}));
      const note = {background:'换底会保存去除元数据的背景副本，源文件保留。',
        reference:'参考只用于本次生成，不写入工程。生成发送前仍需逐次确认。',
        sticker:item.status==='ready'?'添加时会把去除元数据的副本存进工程，源文件不会被改动。':
          '已添加到照片的贴纸不受影响，工程里保存的是清理后的副本。'}[item.kind];
      if (note) detail.append(el('p',note,{class:'materials-info'}));
      if (item.license === 'unknown' || item.license === 'noncommercial')
        detail.append(el('p','用于商业作品前，请确认素材来源和授权。',{class:'materials-info'}));
    }
    function reset() {
      state.offset = 0;
      void load();
    }
    async function load(message='') {
      if (!live() || busy) return;
      observer?.disconnect();
      if (typeof IntersectionObserver === 'function') {
        observer = new IntersectionObserver(entries => {
          for (const entry of entries) if (entry.isIntersecting) {
            observer.unobserve(entry.target);
            entry.target.loadThumbnail();
          }
        },{root:grid});
      }
      const rev = ++revision;
      grid.replaceChildren();
      detail.replaceChildren();
      footer.replaceChildren();
      status.textContent = '正在读取本地索引…';
      try {
        const result = await op('materialList',{...state});
        if (!live() || revision !== rev) return;
        if (state.offset > 0 && state.offset >= result.total) { reset();return; }
        roots = result.roots;
        rootControls();
        tabs.replaceChildren(...Object.entries({...(!kind || kind === 'all' ? {all:'全部'} : {}),...(replaceSticker ? {sticker:kinds.sticker} : kinds)}).map(([id,text]) => {
          const n = result.counts[id];
          const b = button(Number.isInteger(n) ? `${text} ${n}` : text,() => {state.kind=id;reset();});
          b.classList.toggle('on',state.kind === id);
          b.setAttribute('role','tab');
          b.setAttribute('aria-selected',String(state.kind === id));
          b.onkeydown = event => {
            if (!['ArrowLeft','ArrowRight'].includes(event.key)) return;
            event.preventDefault();
            const choices = [...tabs.children];
            const next = choices[(choices.indexOf(b)+choices.length+(event.key === 'ArrowRight' ? 1 : -1))%choices.length];
            next.click();
          };
          return b;
        }));
        if (result.items.length) {
          const cards = result.items.map(item => row(item,rev));
          grid.append(...cards);
          (cards.find(card => card.dataset.id === selectedId) || cards[0]).select();
        } else {
          const empty=state.kind==='sticker'?
            (roots.some(root=>root.category==='sticker')?'没有符合条件的透明 PNG。可在「失效」筛选查看不可用条目。':
              '还没有可用贴纸。请选择「贴纸」并添加存放透明 PNG 的本机文件夹。'):
            (roots.length?'没有符合条件的素材。':'尚未添加目录。请选择要建立索引的本地目录。');
          grid.append(el('p',empty));
        }
        const previous = button('上一页',() => {state.offset -= state.limit;void load();});
        const next = button('下一页',() => {state.offset += state.limit;void load();});
        previous.disabled = state.offset <= 0;
        next.disabled = state.offset + state.limit >= result.total;
        if (result.total) footer.append(previous,el('span',`第 ${1+state.offset/state.limit} / ${Math.ceil(result.total/state.limit)} 页 · ${result.total} 项`),next);
        status.textContent = message || (applyReady ? '' : '先打开一张可编辑照片，才能使用素材。');
      } catch (error) {
        if (!live() || revision !== rev) return;
        status.textContent = error.message;
        grid.append(button('重新读取',()=>load()));
      }
    }
    dlg.append(titleRow,el('p','目录只读，收藏和许可备注仅保存在本机索引。',{class:'materials-info'}),
      tabs,controls,categoryNote,rootsHost,status,content,footer);
    dlg.onkeydown = event => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'f') {
        event.preventDefault();search.focus();
      }
    };
    dlg.oncancel = event => { if (busy) event.preventDefault(); };
    dlg.onclose = () => {
      ++revision;clearTimeout(timer);observer?.disconnect();
      if (active === dlg) active = null;
      dlg.remove();
      if (trigger?.isConnected) trigger.focus();
      if (!closeNotified) { closeNotified = true;onClose?.(finished); }
      afterClose?.();
    };
    document.body.append(dlg);
    dlg.showModal();
    search.focus();
    void load();
  }
  window.MaterialsUI = Object.freeze({open,op,png});
})();
