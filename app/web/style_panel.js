/* 个人风格。工程只接收已确认的光色快照，样片草稿随当前工程留在内存。 */
(() => {
  'use strict';
  const U=()=>window.PortraitUI.tools;
  const E=()=>window.StyleEngine;
  const scenes={'indoor-warm':'室内暖光','cool-mixed':'冷光或混合光','bright-outdoor':'明亮户外',balanced:'均衡光线'};
  const scene=k=>scenes[k] || '其他光线';
  const projects=new WeakMap();
  let active=null;
  const valid=s=>s===active && s.ctx.isCurrent();
  const readonly=s=>!!s.ctx.broken();
  const selected=s=>s.profiles.find(p=>p.id===s.local.id);
  const choice=s=>s.choice ? s.profiles.find(p=>p.id===s.choice) : s.best?.profile;
  const key=()=> 'style-'+Date.now().toString(36)+'-'+crypto.getRandomValues(new Uint32Array(2)).join('-');
  function action(at,id,label,fn,disabled=false,primary=false) {
    const b=U().btn('style-'+id,label,fn);
    b.disabled=!!disabled;
    if (primary) b.classList.add('main');
    at.append(b);
    return b;
  }
  function say(s,message,error=false) {
    s.note=message;
    s.error=error;
    if (s.notice) {
      s.notice.textContent=message;
      s.notice.classList.toggle('sy-error',error);
    }
    if (error) s.ctx.toast(message);
  }
  function refreshBest(s) {
    if (!s.features) return;
    const r=E().recommend({profiles:s.profiles,targetFeatures:s.features,
      targetPhotoKey:s.features.signature,builtinLooks:s.ctx.builtinLooks});
    if (!r?.best) throw Error('暂时无法给出推荐，请重试。');
    s.best=r.best;
    s.candidates=r.candidates;
    if (!s.local.initialized) {
      s.local.id=r.best.profile?.id || s.profiles[0]?.id || '';
      s.local.initialized=true;
    }
  }
  async function analyze(s) {
    s.loading=true;
    s.loadError='';
    render(s);
    try {
      const data=await s.ctx.ensurePhotoData(s.ctx.p);
      if (!valid(s)) return;
      s.features=E().extractFeatures(data);
      refreshBest(s);
    } catch(e) {
      if (valid(s)) s.loadError=e.message || '读取照片失败。';
    } finally {
      if (valid(s)) {s.loading=false;render(s);}
    }
  }

  // 每个试用都从同一个已提交记录计算。仅当前强度对应的成功帧可以应用。
  function discard(s) {
    ++s.serial;
    clearTimeout(s.timer);
    if (s.trial) s.ctx.clearPreview();
    s.trial=false;
    s.frame=null;
  }
  function reject(s) {
    discard(s);
    say(s,'已恢复试用前的画面。');
    render(s);
    s.ctx.panel.querySelector('[data-f=style-preview]')?.focus({preventScroll:true});
  }
  function queue(s,delay=0) {
    if (!valid(s) || !s.best || s.busy) return;
    const id=++s.serial;
    clearTimeout(s.timer);
    s.frame=null;
    if (!s.trial) {s.trial=true;s.confirm=false;render(s);s.ctx.panel.querySelector('[data-f=style-reject]')?.focus({preventScroll:true});}
    s.apply.disabled=true;
    s.status.textContent='正在生成对比预览…';
    s.timer=setTimeout(async()=>{
      if (!valid(s) || s.serial!==id) return;
      try {
        const frame=E().applyPreview({profile:choice(s) || null,targetFeatures:s.features,
          baseState:s.ctx.state,strength:s.strength,builtinLooks:s.ctx.builtinLooks});
        await s.ctx.previewStyle(frame.v,frame.pro);
        if (!valid(s) || s.serial!==id) return;
        s.frame=frame;
        s.apply.disabled=readonly(s) || !s.strength;
        const status=s.strength===0?'强度为零，画面保持原样。':
          (frame.fallbackUsed?'使用内置预设。':frame.usedLut?'已使用个人色彩映射。':'已使用光色配方。');
        s.status.textContent=[status,'拖动画面分隔线对比，按 Esc 放弃。',...(frame.warnings||[])].join(' ');
      } catch(e) {
        if (!valid(s) || s.serial!==id) return;
        discard(s);
        say(s,e.message || '预览失败，请重试。',true);
        render(s);
      }
    },delay);
  }
  function apply(s) {
    if (!valid(s) || !s.frame || !s.strength || readonly(s)) return;
    const frame=s.frame;
    s.apply.disabled=true;
    s.frame=null;
    try {
      const name=frame.fallbackUsed ? '内置预设' : choice(s)?.name || s.best.name;
      if (!s.ctx.commit('应用风格 · '+name+' '+s.strength+'%',frame.pro,frame.v,frame.layer??null))
        throw Error('无法应用，请重新试用。');
      if (valid(s)) {discard(s);render(s);}
    } catch(e) {
      if (valid(s)) {discard(s);say(s,e.message,true);render(s);}
    }
  }
  function previewUI(root,s) {
    const {el,section,note,group,select}=U(), card=section(root);
    card.classList.add('sy-preview');
    if (s.loading) {card.append(note('正在分析这张照片的光线…',true));return;}
    if (s.loadError) {
      card.append(note(s.loadError,true));
      action(card,'retry','重试分析',()=>analyze(s),s.busy);
      return;
    }
    const profile=choice(s), fallback=!profile || !profile.model;
    const hit=s.choice?s.candidates.find(a=>a.profile?.id===s.choice)?.isTrainingSample:s.best.isTrainingSample;
    const tag=el('div','sy-head');
    tag.append(el('span','',s.choice?'手动选择':'智能推荐'),el('span','',scene(s.features.scene)));
    card.append(tag,el('strong','sy-name',profile?.name || s.best.name || '内置预设'));
    if (s.profiles.length) {
      const options=[['','智能推荐'],...s.profiles.map(p=>[p.id,p.name])];
      select(card,'style-choice','试用风格',s.choice,options,id=>{
        s.choice=id;
        const again=s.trial;
        render(s);
        if (again) queue(s);
      }).disabled=!!s.busy;
    }
    if (fallback) card.append(note('有效样片不足 '+E().MIN_SAMPLES+' 张，先试用内置预设。'));
    else card.append(note(profile.samples.length+' 张样片 · '+(profile.model.lut?'含 17³ 色彩映射':'光色配方')));
    if (hit) {
      const n=note('这张照片参与过学习，建议换一张未用过的照片验证。');
      n.classList.add('sy-warn');card.append(n);
    }
    const range=el('input'),label=el('label','sy-head','强度'),out=el('output');
    range.type='range';range.min=0;range.max=100;range.value=s.strength;
    range.id=range.dataset.f='style-strength';
    range.disabled=!!s.busy;
    label.htmlFor=range.id;label.append(out);
    function update() {
      s.strength=Number(range.value);
      out.textContent=s.strength+'%';
      range.setAttribute('aria-valuetext',out.textContent);
      range.style.setProperty('--hi',out.textContent);
    }
    update();
    range.oninput=()=>{update();if(s.trial) queue(s,95);};
    card.append(label,range);
    if (s.trial) {
      s.status=note('',true);
      const actions=group();
      action(actions,'reject','放弃预览',()=>reject(s));
      s.apply=action(actions,'apply','应用风格',()=>apply(s),true,true);
      card.append(s.status,actions);
    } else {
      action(card,'preview','对比预览',()=>{say(s,'');queue(s);},s.busy,true).classList.add('wide');
    }
  }

  async function work(s,message,task) {
    if (!valid(s) || s.busy || s.trial || readonly(s)) return;
    s.busy=true;
    say(s,message);
    render(s);
    try {await task();}
    catch(e) {
      if (valid(s)) {
        const msg=e.message || '操作失败，请重试。';
        if (/已被其他窗口|请刷新后重试/.test(msg)) s.conflict=true;
        say(s,msg,true);
      }
    }
    finally {if (valid(s)) {s.busy=false;render(s);}}
  }
  // 冲突刷新可从对比预览发起：先放弃预览帧，草稿样片和新档案名留在 s.local，刷新后回到学习区。
  function refresh(s) {
    if (!valid(s) || s.busy || readonly(s)) return;
    const wasTrial=s.trial;
    if (wasTrial) discard(s);
    return work(s,'正在刷新本机档案…',async()=>{
      await reloadProfiles(s);
      if (wasTrial && valid(s) && !s.conflict) say(s,s.note+' 已退出对比预览。');
    });
  }
  async function reloadProfiles(s) {
    if (typeof s.ctx.refreshProfiles!=='function') return;
    const latest=await s.ctx.refreshProfiles();
    if (!valid(s)) return;
    s.profiles=latest;
    s.conflict=false;
    s.confirm=false;
    s.version=0;
    s.choice='';
    let msg='已刷新本机风格档案。';
    if (s.local.id && !selected(s)) {
      s.local.id='';
      msg='所选档案已被其他窗口删除，已保留草稿样片。';
    } else if (s.local.samples.length) {
      msg='已刷新本机风格档案，已保留草稿样片，请重新保存。';
    }
    refreshBest(s);
    say(s,msg);
  }
  async function add(s,pair) {
    const l=s.local, existing=selected(s)?.samples || [];
    const label='样片 '+(existing.length+l.samples.length+1);
    let result;
    if (pair) {
      s.ctx.toast('第 1 张，请选择未调色的原片。');
      const before=await s.ctx.pickLocalImage();
      if (!valid(s)) return;
      if (!before) return say(s,'已取消，未加入样片。');
      say(s,'第 2 张，请选择构图一致的成片。');
      s.ctx.toast(s.note);
      const after=await s.ctx.pickLocalImage();
      if (!valid(s)) return;
      if (!after) return say(s,'已取消，未加入样片。');
      result=E().extractSampleFromPair({beforeData:before.imageData,afterData:after.imageData,
        label,photoKey:E().extractFeatures(before.imageData).signature});
    } else {
      const origData=await s.ctx.ensurePhotoData(s.ctx.p);
      if (!valid(s)) return;
      result=E().extractSampleFromEdited({origData,v:s.ctx.state.v,pro:s.ctx.state.pro,
        label,photoKey:E().extractFeatures(origData).signature});
    }
    if (!result.ok || !result.sample || result.aligned===false) throw Error(result.reason || '请换一组构图相同的样片。');
    if ([...existing,...l.samples].some(a=>a.signature===result.sample.signature))
      throw Error('这张原片已在样片中，请选另一张。');
    l.samples.push(result.sample);
    say(s,'已加入草稿。'+(result.reason || ''));
  }
  async function persist(s,list) {
    const clean=E().sanitizeProfiles(list);
    if (!Array.isArray(clean) || clean.length!==list.length) throw Error('档案校验未通过，未保存。');
    const saved=await s.ctx.saveProfiles(clean);
    if (!valid(s)) return false;
    s.profiles=saved;
    s.conflict=false;
    s.choice='';
    s.confirm=false;
    s.version=0;
    return true;
  }
  async function learn(s) {
    const prev=selected(s), l=s.local, name=prev?.name || l.name.trim();
    const normalized=name.normalize('NFKC');
    if (!name || /[\\/:<>\p{Cc}\p{Cf}]|www\.|^\.{1,2}$/iu.test(normalized))
      throw Error('请填写风格名称，不要使用路径、网址、尖括号或冒号。');
    if (!prev && s.profiles.length>=32) throw Error('已有 32 份档案，请先整理档案。');
    if (!prev && s.profiles.some(p=>p.name===name)) throw Error('已有同名档案，请换个名称或选择已有档案。');
    const result=E().trainProfile({id:prev?.id || key(),name,
      samples:[...(prev?.samples || []),...l.samples],prevProfile:prev});
    const p=result.profile;
    if (!result.ok || !p) throw Error(result.warnings?.join(' ') || '样片不可用，请更换样片。');
    if (prev && result.sampleCount<=prev.samples.length) throw Error('新样片与已有样片相似，未覆盖档案，请更换样片。');
    const next=prev?s.profiles.map(x=>x.id===prev.id?p:x):[...s.profiles,p];
    if (!await persist(s,next)) return;
    l.samples=[];l.name='';l.id=p.id;
    refreshBest(s);
    say(s,['已保存 '+result.sampleCount+' 张有效样片。',...(result.warnings || [])].join(' '));
  }
  async function manage(s,remove) {
    const p=selected(s);
    const next=remove?s.profiles.filter(a=>a.id!==p.id):
      s.profiles.map(a=>a.id===p.id?E().rollbackProfile(a,s.version):a);
    if (!await persist(s,next)) return;
    if (remove) s.local.id=s.profiles[0]?.id || '';
    refreshBest(s);
    say(s,remove?'档案已删除，已保存作品不受影响。':'已恢复所选版本。');
  }
  function learningUI(root,s) {
    const {el,section,group,note,select,field}=U();
    const l=s.local,p=selected(s),card=section(root),locked=s.busy || readonly(s);
    const count=p?.samples.length || 0, pending=l.samples.length;
    const title=el('div','sy-head');
    title.append(el('h3','','本机档案'),el('span','',s.profiles.length+' / 32'));
    card.append(title);
    function switchTo(id) {
      l.id=id;s.confirm=false;s.version=0;l.initialized=true;
      say(s,'');render(s);
      if (!id) s.ctx.panel.querySelector('[data-f=style-name]')?.focus();
    }
    if (s.profiles.length) {
      select(card,'style-profile','学习到',l.id,[['','新建档案'],...s.profiles.map(x=>[x.id,x.name])],switchTo)
        .disabled=!!(s.busy || pending);
    }
    if (!p) {
      const input=el('input');
      input.type='text';input.value=l.name;input.placeholder='例如，午后暖调';input.maxLength=32;
      input.dataset.f='style-name';input.disabled=locked;
      input.oninput=()=>{l.name=input.value;};
      field(card,'新档案名',input);
    } else {
      const ops=group();
      action(ops,'new','新建档案',()=>switchTo(''),locked || pending);
      action(ops,'try','试用此档案',()=>{s.choice=p.id;s.ctx.panel.scrollTop=0;queue(s);},s.busy || !s.best || s.loadError);
      card.append(ops);
    }
    const total=count+pending;
    const info=el('p','sy-count','已保存 '+count+' 张 · 草稿 '+pending+' 张');
    card.append(info,note(total<E().MIN_SAMPLES?'还需 '+(E().MIN_SAMPLES-total)+' 张不同原片才能学习个人风格。':
      '保存时合并样片。色彩覆盖充足时可生成 17³ 色彩映射。'));
    const collection=el('div','sy-collection');
    action(collection,'edited','从当前已修照片加入样片',()=>work(s,'提取当前光色…',()=>add(s,false)),locked);
    action(collection,'pair','导入本地原片+成片对…',()=>work(s,'请先选原片，再选同构图的成片。',()=>add(s,true)),locked);
    card.append(collection,note('只学习主动加入的光色。请先选原片，再选成片。草稿仅留在当前工程内存中。'));
    if (pending) {
      if (p?.model?.lut) {
        const warn=note('重新学习会重算色彩映射。请一次加入至少 4 对色域丰富的原片和成片，否则新版只保留光色配方。');
        warn.classList.add('sy-warn');card.append(warn);
      }
      const list=el('ol','sy-samples');
      l.samples.forEach((a,i)=>{
        const row=el('li','sy-head');
        row.append(el('span','',a.label+' · '+scene(a.scene)));
        action(row,'remove-'+i,'移除',()=>{l.samples.splice(i,1);say(s,'');render(s);},s.busy)
          .setAttribute('aria-label','移除第 '+(i+1)+' 张草稿样片');
        list.append(row);
      });
      card.append(list);
      action(card,'save','学习并保存档案',()=>work(s,'正在保存本机档案…',()=>learn(s)),locked,true).classList.add('wide');
      action(card,'stop','停止学习并清除草稿样片',()=>{
        l.samples=[];l.name='';say(s,'已清空草稿，已保存的档案不变。');render(s);
      },s.busy).classList.add('wide','ghost');
      card.append(note('保存或清空草稿后可以切换档案。'));
    }
    if (p && !pending) {
      const versions=p.versions || [];
      if (versions.length) {
        select(card,'style-version','历史版本',String(s.version),versions.map((v,i)=>
          [String(i),(i+1)+' · '+new Date(v.updatedAt).toLocaleDateString('zh-CN')+' · '+v.samples.length+' 张']),v=>s.version=Number(v)).disabled=locked;
        action(card,'rollback','回到旧版',()=>work(s,'恢复中…',()=>manage(s,false)),locked);
      }
      if (s.confirm) {
        const warn=el('p','sy-warn','确认删除「'+p.name+'」及其历史版本？不影响已保存作品。');
        warn.setAttribute('role','alert');
        const row=group();
        action(row,'cancel-delete','取消',()=>{s.confirm=false;render(s);});
        action(row,'confirm-delete','确认删除',()=>work(s,'删除中…',()=>manage(s,true)),locked);
        card.append(warn,row);
      } else action(card,'delete','删除档案',()=>{s.confirm=true;render(s);},locked).classList.add('sy-danger');
    }
  }
  function render(s) {
    const {el,note,titleAt,focusKey,restoreFocus}=U(),panel=s.ctx.panel;
    const top=panel.scrollTop,focus=focusKey(panel),root=el('div','s3-panel sy-panel');
    titleAt(root,'个人风格');
    if (readonly(s)) root.append(note('当前工程只读，可试用，不能应用或修改档案。'));
    previewUI(root,s);
    s.notice=note(s.note,true);
    if (s.error) s.notice.classList.add('sy-error');
    root.append(s.notice);
    if (s.conflict && typeof s.ctx.refreshProfiles==='function') {
      action(root,'refresh','刷新档案',()=>refresh(s),s.busy,true).classList.add('wide');
    }
    if (!s.trial && !s.loading) learningUI(root,s);
    panel.replaceChildren(root);
    restoreFocus(panel,focus,top);
  }
  function leave() {
    const s=active;
    if (!s) return;
    active=null;
    document.removeEventListener('keydown',s.escape,true);
    discard(s);
  }
  function mount(ctx) {
    leave();
    const group=ctx.photos || ctx.p;
    if (!projects.has(group)) projects.set(group,{id:'',samples:[],name:''});
    const local=projects.get(group);
    const s=active={ctx,local,profiles:ctx.profiles,choice:'',serial:0,strength:100,version:0,note:''};
    if (local.id && !selected(s)) {local.id='';local.samples=[];}
    s.escape=e=>{
      if (e.key==='Escape' && s.trial && valid(s)) {e.preventDefault();e.stopPropagation();reject(s);}
    };
    document.addEventListener('keydown',s.escape,true);
    analyze(s);
  }
  // 画布与分隔线由工作台绘制，本面板没有额外的画布叠层。
  function painted() {}
  window.StyleUI=Object.freeze({mount,leave,painted});
})();
