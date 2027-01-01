/* 影简 · 局部调整图层、蒙版、人像抠图与本地换景。 */
(() => {
  'use strict';
  const BLEND=[['normal','正常'],['multiply','正片叠底'],['screen','滤色'],['softLight','柔光'],['overlay','叠加']];
  const COLORS=[['#ffffff','白色'],['#4386bd','证件蓝'],['#bb384a','证件红'],['#202124','深灰'],['#ebebe8','浅灰']];
  const BACKDROPS=[['checker','透明棋盘格'],['black','黑底检查'],['white','白底检查']];
  const FIT=[['cover','铺满 · 居中裁切'],['contain','完整 · 留边'],['stretch','拉伸至画布']];
  const LIGHT={enabled:true,auto:true,strength:65,brightness:0,temperature:0,skinProtect:70,edgeBlend:40,shadow:0};
  const ADJUST=[
    ['9','曝光',-100,.02,'EV'],['0','亮度',-100],['5','对比度',-100],
    ['2','饱和度',-100],['1','色温',-100],['whites','白场',-100],
    ['blacks','黑场',-100],['vibrance','自然饱和度',-100],
    ['clarity','清晰度',-100],['clothSmooth','衣物去皱',0],
  ];
  const HEX=/^#[0-9a-f]{6}$/i;
  const CONTROL=/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]/g;
  const MAX_LAYERS=32, MAX_STROKES=64;
  const GREEN='#65efa9', RED='#ff677e';
  let active=null;
  const locals=new WeakMap();
  const U=()=>window.PortraitUI.tools;

  function remember(p) {
    if (!locals.has(p)) locals.set(p,{tab:'layers',expanded:{},id:null,tool:'',brush:40,
      showStrokes:true,backdrop:'checker',edge:28,showEdge:true,sticker:{id:null}});
    return locals.get(p);
  }
  const list = input => Array.isArray(input) ? input : [];
  const layers = pro => list(pro.retouchLayers);
  const mask = item => ({source:'brush',invert:false,feather:0,add:[],sub:[],...item?.mask});
  const cutout = pro => ({enabled:false,feather:4,expand:0,add:[],sub:[],bgMode:'transparent',bgColor:'#ffffff',...pro.cutout});
  const current = (s,pro=s.pro) => layers(pro).find(item => item.id===s.local.id);
  const colorOf = shade => typeof shade==='string' && HEX.test(shade) ? shade.toLowerCase() : '#ffffff';

  function replaceLayer(s,pro,change) {
    return {...pro,retouchLayers:layers(pro).map(item => item.id===s.local.id ? change(item) : item)};
  }
  function editLayer(s,label,change) {
    U().submit(s,label,replaceLayer(s,s.base,change));
  }
  function editMask(s,label,change) {
    editLayer(s,label,item=>({...item,mask:change(mask(item))}));
  }
  function editCutout(s,label,change) {
    U().submit(s,label,{...s.base,cutout:change(cutout(s.base))});
  }

  function setBackdrop(s) {
    const desired=s.local?.tab==='cutout' && cutout(s.pro).enabled ? s.local.backdrop : 'none';
    if (desired===s.backdropApplied) return;
    s.backdropApplied=desired;
    s.ctx.setBackdrop?.(desired);
  }
  function switchTab(s,id) {
    if (s.local.tab===id) return;
    s.stickers?.destroy();s.stickers=null;
    s.local.sticker.id=null;
    s.local.tab=id;s.local.tool='';s.render();
  }
  function toggleTool(s,id) {
    s.local.tool=s.local.tool===id?'':id;s.render();
  }
  function move(s,id,delta) {
    const arr=layers(s.base).slice(), from=arr.findIndex(item=>item.id===id), to=from+delta;
    if (from<0 || to<0 || to>=arr.length) return;
    [arr[from],arr[to]]=[arr[to],arr[from]];
    U().submit(s,delta>0?'上移图层':'下移图层',{...s.base,retouchLayers:arr});
  }
  function remove(s,id) {
    const all=layers(s.base), index=all.findIndex(item=>item.id===id);
    if (index<0) return;
    const next=all.filter(item=>item.id!==id);
    if (s.local.id===id) {
      s.local.id=next[Math.min(index,next.length-1)]?.id ?? null;
      s.local.tool='';
    }
    U().submit(s,'删除局部图层',{...s.base,retouchLayers:next});
  }
  function add(s) {
    const all=layers(s.base);
    if (all.length>=MAX_LAYERS) return;
    const id=U().newLayerID(all);
    const adjust={v:Array(10).fill(0),whites:0,blacks:0,vibrance:0,clarity:0,clothSmooth:0};
    const item={id,name:'局部调整 '+id.slice(2),kind:'adjust',visible:true,opacity:100,blend:'normal',mask:mask(null),adjust};
    s.local.id=id;s.local.tool='';
    U().submit(s,'新建局部调整层',{...s.base,retouchLayers:[...all,item]});
  }
  function layerList(at,s) {
    const {el,section,btn,group,note}=U(), box=section(at);
    const all=layers(s.pro), addButton=btn('layer-new','新建调整层',()=>add(s));
    addButton.disabled=all.length>=MAX_LAYERS;
    const heading=group();heading.classList.add('s3-layer-head');
    heading.append(el('h3','','局部图层'),addButton);box.append(heading);
    if (!all.length) { box.append(note('添加调整层后，用蒙版限制调整范围。'));return; }
    const stack=el('ul','s3-layer-stack');
    all.slice().reverse().forEach(item=>{
      const li=el('li','s3-layer-row');
      const selected=item.id===s.local.id, visible=item.visible!==false;
      const name=btn('layer-select-'+item.id,item.name||'未命名图层',()=>{
        s.local.id=item.id;s.local.tool='';s.render();
      },selected);
      name.classList.add('s3-layer-name');
      name.title=item.name||'未命名图层';
      if (!visible) name.classList.add('s3-dim');
      const vis=btn('layer-visible-'+item.id,visible?'◉':'○',()=>{
        const all=layers(s.base).map(q=>q.id===item.id?{...q,visible:!visible}:q);
        U().submit(s,visible?'隐藏局部图层':'显示局部图层',{...s.base,retouchLayers:all});
      },visible);
      vis.setAttribute('aria-label',(visible?'隐藏':'显示')+' '+(item.name||'局部图层'));
      li.append(vis,name);
      stack.append(li);
    });
    box.append(stack);
  }
  function general(at,s,item) {
    const {btn,group,field,el,select,slider,note}=U();
    const actions=group();
    const all=layers(s.pro), index=all.indexOf(item);
    const up=btn('layer-up','上移',()=>move(s,item.id,1)), down=btn('layer-down','下移',()=>move(s,item.id,-1));
    up.disabled=index===all.length-1;down.disabled=index===0;
    actions.append(up,down,btn('layer-remove','删除',()=>remove(s,item.id)));
    const name=el('input');
    name.type='text';name.maxLength=48;name.value=item.name||'';name.dataset.f='layer-name';
    name.addEventListener('change',()=>{
      const value=name.value.replace(CONTROL,'').trim().slice(0,48);
      if (!value) { name.value=item.name;return; }
      if (value!==item.name) editLayer(s,'重命名局部图层',q=>({...q,name:value}));
    });
    name.addEventListener('keydown',e=>{if(e.key==='Enter') name.blur();});
    field(at,'名称',name);
    at.append(actions);
    select(at,'layer-blend','混合模式',item.blend,BLEND,
      value=>editLayer(s,'更改混合模式',q=>({...q,blend:value})));
    slider(at,s,{key:'layer-opacity',label:'不透明度',min:0,max:100,neutral:100,unit:'%',
      get:pro=>U().bound(current(s,pro)?.opacity,0,100,100),
      set:(pro,value)=>replaceLayer(s,pro,q=>({...q,opacity:value})),
    });
    if (item.kind==='inpaint') at.append(note('此层保留已经确认的红笔目标和保护范围。'));
  }
  function maskPanel(at,s,item) {
    const {group,slider,select,toggle,btn,note,localSlider,faces,bound}=U(), m=mask(item);
    const choices=[['brush','画笔'],['person','人物选区'],['background','背景选区']];
    for (const face of faces(s.analysis)) choices.push(['face:'+face.label,'人脸 '+face.label]);
    if (!choices.some(([id])=>id===m.source) && /^face:\d\d$/.test(m.source)) {
      choices.push([m.source,'人脸 '+m.source.slice(5)+'（当前不可用）']);
    }
    select(at,'layer-mask-source','来源',m.source,choices,value=>{
      if (value!==m.source) editMask(s,'切换蒙版来源',previous=>({...previous,source:value}));
    });
    if (!s.analysis && !s.analysisError) at.append(note('正在识别可用人物选区…',true));
    if (s.analysisError) {
      at.append(note('人物识别失败，可继续使用画笔。'),
        btn('layer-mask-retry','重试识别',()=>requestAnalysis(s,true)));
    } else if (m.source==='person' || m.source==='background') {
      if (s.analysis && !s.analysis.hasPersonMask) at.append(note('当前没有可用的人物蒙版，可改用画笔或补选。'));
    } else if (m.source==='brush' && !m.add.length) at.append(note('先在画布加选区域，局部调整才会生效。'));
    toggle(at,'layer-invert','反转蒙版',!!m.invert,value=>editMask(s,'反转局部蒙版',m=>({...m,invert:value})));
    slider(at,s,{key:'layer-feather',label:'羽化',min:0,max:100,
      get:pro=>bound(mask(current(s,pro)).feather,0,100),
      set:(pro,value)=>replaceLayer(s,pro,item=>({...item,mask:{...mask(item),feather:value}})),
    });
    const row=group();
    row.append(btn('layer-add-mask','加选',()=>toggleTool(s,'mask-add'),s.local.tool==='mask-add'),
      btn('layer-sub-mask','减选',()=>toggleTool(s,'mask-sub'),s.local.tool==='mask-sub'));
    at.append(row);
    localSlider(at,s,'brush','画笔半径',4,250,40);
    toggle(at,'layer-show-mask','显示补画笔迹',s.local.showStrokes,value=>{s.local.showStrokes=value;s.draw();});
  }
  function valueFor(item,key,min) {
    const a=item?.adjust;
    return U().bound(/^\d$/.test(key)?a?.v?.[Number(key)]:a?.[key],min,100);
  }
  function adjustPanel(at,s) {
    const {slider}=U();
    for (const [key,label,min,scale,unit] of ADJUST) slider(at,s,{key:'layer-adj-'+key,label,min,max:100,scale,unit,
      get:pro=>valueFor(current(s,pro),key,min),
      set:(pro,value)=>replaceLayer(s,pro,item=>{
        const adjust={...item.adjust};
        if (/^\d$/.test(key)) {
          adjust.v=Array.from({length:10},(_,i)=>i===Number(key)?value:(adjust.v?.[i]??0));
        } else adjust[key]=value;
        return {...item,adjust};
      }),
    });
  }
  function psdSource(at,s) {
    const source=s.ctx.p.psdLayers;
    if (!source?.length) return;
    const {el,note,titleAt,btn}=U();
    const meta=new Map(source.map(layer=>[layer.id,layer]));
    const all=(s.pro.psdLayers||source).map(({id,visible,opacity})=>({id,visible,opacity}));
    const section=el('section','psd-source'),list=el('ol');
    titleAt(section,'PSD 源层');
    section.append(note('从上到下显示。透明度使用 0–255 的整数，左侧数值为原件偏移。'),list);
    const commit=(label,change)=>{
      if(s.ctx.broken?.())return;
      const next=all.map(layer=>({...layer}));
      change(next);
      s.ctx.commit(label,{...s.pro,psdLayers:next});
    };
    all.slice().reverse().forEach((item,offset)=>{
      const layer=meta.get(item.id);
      if(!layer)return;
      const i=all.length-1-offset;
      const row=el('li');
      row.dataset.psdId=item.id;
      const blend=BLEND.find(([key])=>key===layer.blend)?.[1]||layer.blend;
      row.append(el('strong','',layer.name),el('p','tiny',`偏移 (${layer.x}, ${layer.y}) · ${blend}`));
      const visibility=el('input');visibility.type='checkbox';visibility.checked=item.visible;
      visibility.setAttribute('aria-label',`显示 ${layer.name}`);
      visibility.dataset.f=`psd-visible-${item.id}`;
      visibility.onchange=()=>commit('PSD 源层显隐',next=>{next[i].visible=visibility.checked;});
      const opacity=el('input');opacity.type='number';opacity.min='0';opacity.max='255';opacity.step='1';
      opacity.required=true;opacity.value=String(item.opacity);opacity.dataset.f=`psd-opacity-${item.id}`;
      opacity.setAttribute('aria-label',`${layer.name} 不透明度`);
      const error=el('span','tiny');error.role='status';
      opacity.onchange=()=>{
        if(!opacity.validity.valid || !Number.isInteger(opacity.valueAsNumber)) {
          error.textContent='请输入 0–255 的整数。';opacity.value=String(item.opacity);return;
        }
        commit('PSD 源层不透明度',next=>{next[i].opacity=opacity.valueAsNumber;});
      };
      const move=delta=>commit('重排 PSD 源层',next=>{[next[i],next[i+delta]]=[next[i+delta],next[i]];});
      const controls=el('div','row');
      controls.append(visibility,opacity,btn(`psd-up-${item.id}`,'上移',()=>move(1),null,i===all.length-1),
        btn(`psd-down-${item.id}`,'下移',()=>move(-1),null,i===0));
      row.append(controls,error);list.append(row);
    });
    at.append(section);
  }

  function showLayers(at,s) {
    const {detail}=U();
    layerList(at,s);
    const item=current(s);
    if (!item) return;
    general(detail(at,s,'general','图层设置',true),s,item);
    if (item.kind==='adjust') {
      maskPanel(detail(at,s,'mask','蒙版',true),s,item);
      adjustPanel(detail(at,s,'adjust','局部调整'),s);
    }
  }

  function colorInput(at,s,model) {
    const {el,btn,group,field}=U();
    const controls=group();controls.classList.add('s3-swatches');
    const input=el('input'), hex=el('input');
    input.type='color';input.value=colorOf(model.bgColor);input.dataset.f='cut-color';
    hex.type='text';hex.maxLength=7;hex.value=input.value;hex.dataset.f='cut-color-hex';
    hex.spellcheck=false;hex.setAttribute('aria-label','底色十六进制');
    let start=null;
    const update=(color)=>{input.value=hex.value=color;};
    const finish=value=>{
      if (!HEX.test(value)) {
        s.ctx.toast('请输入形如 #FFFFFF 的六位底色。');
        update(colorOf(model.bgColor));return;
      }
      const base=start || s.base, next=colorOf(value);
      start=null;s.liveCancel=null;
      if (next!==colorOf(cutout(base).bgColor)) {
        U().submit(s,'更换抠图底色',{...base,cutout:{...cutout(base),bgColor:next}});
      } else if (s.pro!==base) { s.pro=base;s.ctx.live(base);update(next); }
    };
    input.addEventListener('input',()=>{
      start ||= s.base;
      s.pro={...start,cutout:{...cutout(start),bgColor:input.value}};
      hex.value=input.value;s.ctx.live(s.pro);
      s.liveCancel=()=>{
        const value=start;start=null;s.liveCancel=null;
        s.pro=value;s.ctx.live(value);update(colorOf(cutout(value).bgColor));
      };
    });
    input.addEventListener('change',()=>finish(input.value));
    hex.addEventListener('change',()=>finish(hex.value.trim()));
    hex.addEventListener('keydown',event=>{if(event.key==='Enter') hex.blur();});
    for (const [color,label] of COLORS) {
      const option=btn('cut-swatch-'+color.slice(1),label,()=>finish(color),colorOf(model.bgColor)===color);
      option.style.setProperty('--swatch',color);
      controls.append(option);
    }
    const row=group();row.classList.add('s3-color-fields');row.append(input,hex);
    field(at,'自定义底色',row);
    at.append(controls);
  }
  function switchBackground(s,mode) {
    if (s.ctx.broken?.() || s.backgroundBusy) return;
    if (mode==='image' && !cutout(s.base).bgAsset) {
      chooseBackground(s,false);
      return;
    }
    s.backgroundError='';
    editCutout(s,'切换换底模式',m=>({...m,bgMode:mode}));
  }

  async function chooseBackground(s,relink) {
    if (s.backgroundBusy || s.ctx.broken?.() || !s.alive) return;
    const previous=cutout(s.base).bgAsset;
    s.backgroundBusy=true;
    s.backgroundError='';
    s.render();
    try {
      const asset=relink ? await s.ctx.relinkBackground(previous) : await s.ctx.importBackground();
      if (!s.alive || !asset || s.ctx.broken?.()) return;
      const {id,name,sha256,width,height}=asset;
      if (typeof id!=='string' || !id.trim() || new TextEncoder().encode(id).length>128 ||
          typeof name!=='string' || !name.trim() || new TextEncoder().encode(name).length>256 ||
          /[\/\\\x00-\x1f\x7f-\x9f]/.test(name) || !/^[a-f0-9]{64}$/.test(sha256)) throw Error('背景图信息不完整，请重新选择。');
      if (relink) {
        if (id!==previous.id || sha256!==previous.sha256) throw Error('所选图片与原背景不一致。');
        // The host verifies and registers the same asset. No edit record is needed.
        return;
      }
      const bgAsset={id,name,sha256};
      if (Number.isInteger(width) && width>0) bgAsset.width=width;
      if (Number.isInteger(height) && height>0) bgAsset.height=height;
      editCutout(s,previous?'替换背景图片':'导入背景图片',m=>({
        ...m,enabled:true,bgMode:'image',bgAsset,bgFit:m.bgFit||'cover',bgBlur:m.bgBlur??0,
        matchLight:{...LIGHT,...m.matchLight},
      }));
    } catch (error) {
      if (s.alive) s.backgroundError=error?.message || '无法读取背景图片，请重试。';
    } finally {
      s.backgroundBusy=false;
      if (s.alive) s.render();
    }
  }

  function backgroundChanged() {
    const s=active;
    if (!s?.alive || !s.backgroundInfo) return;
    const {btn,group,el,note}=U();
    const c=cutout(s.pro), asset=c.bgAsset;
    const missing=asset && s.ctx.missingBackgrounds?.get(asset.id);
    const host=s.backgroundInfo;
    host.replaceChildren();
    if (s.backgroundBusy) host.append(note('正在读取本地背景图片…',true));
    if (s.backgroundError) host.append(note(s.backgroundError,true));
    if (!c.enabled || c.bgMode!=='image' || !asset) return;
    if (missing) {
      const alert=el('div','s3-bg-alert');
      alert.setAttribute('role','alert');
      alert.append(el('strong','','背景图片不可用 · '+asset.name),
        note(missing.reason || '文件已移动、缺失或内容发生变化。'),
        note('暂时显示透明底。请重新定位或换底后再导出。'));
      const fixes=group();
      fixes.append(btn('cut-bg-relink','重新定位背景图…',()=>chooseBackground(s,true)),
        btn('cut-bg-replace','替换为新背景图…',()=>chooseBackground(s,false)),
        btn('cut-bg-solid','改用纯色',()=>switchBackground(s,'solid')),
        btn('cut-bg-transparent','改用透明底',()=>switchBackground(s,'transparent')));
      alert.append(fixes);
      host.append(alert);
    } else if (s.local.tab==='cutout') {
      const thumb=s.ctx.backgrounds?.get(asset.id)?.thumb;
      const info=el('div','s3-bg-info');
      if (typeof thumb==='string' && /^data:image\/(?:png|jpeg);base64,/i.test(thumb)) {
        const img=el('img');
        img.alt='';img.src=thumb;
        info.append(img);
      }
      const caption=el('div');
      caption.append(el('strong','',asset.name));
      if (asset.width && asset.height) caption.append(note(asset.width+' × '+asset.height));
      info.append(caption);
      host.append(info,btn('cut-bg-replace','替换背景图…',()=>chooseBackground(s,false)));
    }
    for (const b of host.querySelectorAll('button')) b.disabled=s.backgroundBusy || !!s.ctx.broken?.();
  }

  function imagePanel(at,s,model) {
    const {select,note,slider,toggle,detail}=U();
    select(at,'cut-bg-fit','适配方式',model.bgFit||'cover',FIT,
      value=>editCutout(s,'背景适配',m=>({...m,bgFit:value})));
    if (model.bgFit==='contain') {
      at.append(note('完整显示背景，空余区域使用下方底色。'));
      colorInput(at,s,model);
    }
    slider(at,s,{key:'cut-bg-blur',label:'背景柔化',min:0,max:100,
      get:pro=>cutout(pro).bgBlur??0,
      set:(pro,value)=>({...pro,cutout:{...cutout(pro),bgBlur:value}})});
    const light=detail(at,s,'light','人物与背景光色',true);
    const match={...LIGHT,...model.matchLight};
    function updated(m,key,value) {
      return {...m,matchLight:{...LIGHT,...m.matchLight,[key]:value}};
    }
    toggle(light,'cut-light-enabled','启用光色匹配',match.enabled,
      value=>editCutout(s,'切换光色匹配',m=>updated(m,'enabled',value)));
    if (!match.enabled) return;
    toggle(light,'cut-light-auto','自动匹配亮度和色温',match.auto,
      value=>editCutout(s,'切换自动匹配',m=>updated(m,'auto',value)));
    for (const [key,label,min] of [
      ['strength','自动匹配强度',0],['brightness','人物亮度',-100],['temperature','人物色温',-100],
      ['skinProtect','肤色保护',0],['edgeBlend','发丝融边',0],['shadow','接触阴影',0],
    ]) {
      if (key==='strength' && !match.auto) continue;
      slider(light,s,{key:'cut-light-'+key,label,min,max:100,neutral:LIGHT[key],
        get:pro=>cutout(pro).matchLight?.[key]??LIGHT[key],
        set:(pro,value)=>({...pro,cutout:updated(cutout(pro),key,value)})});
    }
  }

  function cutoutPanel(at,s) {
    const {section,detail,toggle,group,btn,el,note,select,slider,localSlider,bound}=U();
    const model=cutout(s.pro), main=section(at);
    main.append(el('h3','','智能抠图'));
    toggle(main,'cut-enabled','抠出人物主体',!!model.enabled,value=>{
      s.local.tool='';
      editCutout(s,value?'启用人像抠图':'关闭人像抠图',m=>({...m,enabled:value}));
    });
    if (!model.enabled) {
      main.append(note('本机识别人物主体，启用后可补选和修边。'));
      return;
    }
    if (!s.analysis && !s.analysisError) main.append(note('正在本机查找人物主体…',true));
    if (s.analysisError || s.analysis && !s.analysis.hasPersonMask) {
      main.append(note('没有可用的主体蒙版，可尝试用画笔补选。',true));
      if (s.analysisError) main.append(btn('cut-retry','重试识别',()=>requestAnalysis(s,true)));
    }
    const checks=group();
    for (const [id,label] of BACKDROPS) {
      checks.append(btn('cut-check-'+id,label,()=>{
        s.local.backdrop=id;s.render();
      },s.local.backdrop===id));
    }
    main.append(checks);
    const bg=detail(at,s,'background','换底',true);
    if (s.ctx.openMaterials) bg.append(btn('cut-bg-material','从素材中心选…',s.ctx.openMaterials));
    select(bg,'cut-background','背景',model.bgMode,[['transparent','透明背景'],['solid','纯色换底'],['image','本地图片换景']],
      value=>switchBackground(s,value));
    if (model.bgMode==='image') imagePanel(bg,s,model);
    else {
      if (model.bgMode==='solid') colorInput(bg,s,model);
      else bg.append(note('导出 PNG 保留透明，导出 JPEG 需确认填充色。'));
      bg.append(btn('cut-bg-import','导入背景图…',()=>chooseBackground(s,false)));
    }
    const edge=detail(at,s,'edge','修边',true), row=group();
    row.append(btn('cut-add','补选',()=>toggleTool(s,'cut-add'),s.local.tool==='cut-add'),
      btn('cut-sub','擦除',()=>toggleTool(s,'cut-sub'),s.local.tool==='cut-sub'));
    edge.append(row);
    localSlider(edge,s,'edge','修边画笔半径',4,250,28);
    slider(edge,s,{key:'cut-expand',label:'边缘收放',min:-50,max:50,get:pro=>bound(cutout(pro).expand,-50,50),
      set:(pro,value)=>({...pro,cutout:{...cutout(pro),expand:value}})});
    slider(edge,s,{key:'cut-feather',label:'羽化',min:0,max:100,neutral:4,get:pro=>bound(cutout(pro).feather,0,100,4),
      set:(pro,value)=>({...pro,cutout:{...cutout(pro),feather:value}})});
    toggle(edge,'cut-show-strokes','显示修边笔迹',s.local.showEdge,value=>{s.local.showEdge=value;s.draw();});
  }

  function paint(s) {
    const {fitOverlay,stroke,toolActive}=U(), g=fitOverlay(s);
    if (!g) return;
    const L=s.local;
    if (L.tab==='stickers') {
      toolActive(s,false);
      s.stickers?.sync();
      return;
    }
    const model=L.tab==='cutout'?cutout(s.pro):mask(current(s));
    const allowed=L.tab==='cutout'?model.enabled:current(s)?.kind==='adjust';
    const show=L.tab==='cutout'?L.showEdge:L.showStrokes;
    if (allowed && show) {
      list(model.add).forEach(brush=>stroke(s,g,brush,GREEN,.42));
      list(model.sub).forEach(brush=>stroke(s,g,brush,RED,.52));
    }
    if (s.draft) stroke(s,g,s.draft,s.draft.tool.endsWith('-add')?GREEN:RED,.75);
    toolActive(s,!!allowed&&!!L.tool);
  }
  function brush(s) {
    const {pointer,list,pushPoint,localPoint,original}=U();
    pointer(s,{
      start:(_display,pt)=>{
        const tool=s.local.tool;
        if (s.local.tab==='stickers'||!tool || !pt || s.backgroundBusy || s.ctx.broken?.()) return null;
        const cutting=tool.startsWith('cut-');
        if (cutting && !cutout(s.pro).enabled || !cutting && current(s)?.kind!=='adjust') return null;
        const g={tool,r:(cutting?s.local.edge:s.local.brush)/1000,pts:[pt]};
        s.draft=g;s.draw();
        return g;
      },
      move:(g,_display,pt)=>{
        pushPoint(s,g.pts,pt,g.r);s.draft=g;s.draw();
      },
      finish:(g,e)=>{
        s.draft=null;
        if(e.type==='pointerup') {
          const pos=localPoint(s,e);
          if(pos) pushPoint(s,g.pts,original(s,pos),g.r);
        }
        const cut=g.tool.startsWith('cut-'), key=g.tool.endsWith('-add')?'add':'sub';
        const m=cut?cutout(s.base):mask(current(s,s.base));
        if (list(m[key]).length>=MAX_STROKES) {
          s.ctx.toast('此类画笔已达到 64 笔上限。');s.draw();return;
        }
        const updated={...m,[key]:[...list(m[key]),{r:g.r,pts:g.pts}]};
        if (cut) editCutout(s,'修整抠图边缘',()=>updated);
        else editMask(s,key==='add'?'蒙版加选':'蒙版减选',()=>updated);
      },
      cancel:()=>{s.draft=null;s.draw();},
    });
  }
  function render(s) {
    const {el,note,titleAt,btn,group,restoreFocus,focusKey}=U();
    const panel=s.ctx.panel, top=panel.scrollTop, key=focusKey(panel), root=el('div','s3-panel s3-layers');
    panel.replaceChildren(root);
    titleAt(root,'局部图层与抠图');
    const p=s.ctx.p;
    if (!p || p.pending || p.missing) {
      root.append(note('照片预览可用后即可建立蒙版或抠图。'));return;
    }
    if (!current(s)) {
      s.local.id=layers(s.pro).at(-1)?.id ?? null;
      if (s.local.tool.startsWith('mask-')) s.local.tool='';
    }
    const tabs=group();tabs.classList.add('s3-tabs');
    tabs.append(btn('layer-tab-stack','局部图层',()=>switchTab(s,'layers'),s.local.tab==='layers',!!s.ctx.restricted),
      btn('layer-tab-cutout','抠图换底',()=>switchTab(s,'cutout'),s.local.tab==='cutout',!!s.ctx.restricted),
      btn('layer-tab-stickers','贴纸',()=>switchTab(s,'stickers'),s.local.tab==='stickers'));
    root.append(tabs);
    if (s.ctx.restricted) root.append(note(s.ctx.restricted,true));
    if (s.local.tab==='stickers') {
      const host=el('section','s3-sticker-panel');
      host.setAttribute('aria-label','贴纸图层');
      root.append(host);
      s.stickers ||= window.StickersUI.create({...s.ctx.stickers,photoEl:s.ctx.photoEl,
        pro:s.base,selection:s.local.sticker,toast:s.ctx.toast});
      s.stickers.render(host);
    } else {
      s.backgroundInfo=el('div','s3-bg-host');
      root.append(s.backgroundInfo);
      backgroundChanged();
      if (s.local.tab==='cutout') cutoutPanel(root,s);else { psdSource(root,s);showLayers(root,s); }
    }
    const local=s.pro.localResult, localLabel=window.LocalTools?.labelFor(local);
    if (localLabel) {
      const result=el('details','yj-local-result-row');
      const label=window.LocalTools.taskLabel(window.LocalTools.resultTask(local),local.scale);
      result.append(el('summary','','本地结果 · '+[label,localLabel].filter(Boolean).join(' · ')),
        note('这是已固化的本地处理结果。要修改，请撤销到这一步之前。'));
      if (local.lockAsset) result.append(note('已保留此结果的持久保护区。'));
      root.append(result);
    }
    if (s.backgroundBusy || s.ctx.broken?.()) {
      for (const control of root.querySelectorAll('input,button,select')) {
        if (!control.closest('.s3-tabs')) control.disabled=true;
      }
      if (s.ctx.broken?.()) root.insertBefore(note('当前工程只读，无法修改图层或背景。',true),tabs);
    }
    restoreFocus(panel,key,top);
    setBackdrop(s);
    s.draw();s.stickers?.sync();
  }
  function requestAnalysis(s,retry=false) {
    if (retry) { s.analysisError=null;s.render(); }
    const done=(value,error)=>{if(s.alive){s.analysis=value;s.analysisError=error;s.render();}};
    if (retry) U().retry(s,done); else U().analyze(s,done);
  }
  function mount(ctx) {
    const previous=active, same=!!previous && previous.ctx.p===ctx.p;
    if (previous) {
      previous.stickers?.destroy();
      U().stop(previous);
      if (!same && previous.local) {
        previous.local.tool='';previous.local.sticker.id=null;previous.ctx.setBackdrop?.('none');
      }
    }
    const p=ctx.p;
    const s=active={ctx,alive:true,base:ctx.state?.pro||{},local:p?remember(p):null,
      backdropApplied:same?previous.backdropApplied:'none'};
    if (ctx.initialCutout && s.local) s.local.tab='cutout';
    if (ctx.restricted || ctx.initialSticker) s.local.tab='stickers';
    if (ctx.initialSticker) s.local.sticker.id=ctx.initialSticker;
    if (!window.StickersUI.list(s.base).some(item=>item.id===s.local.sticker.id)) s.local.sticker.id=null;
    s.pro=s.base;s.render=()=>render(s);s.draw=()=>paint(s);
    if (p && !p.missing && !p.pending && !ctx.restricted) {
      const observed=U().analysisOf(s);
      if (observed && (!observed.id || observed.id===p.id)) s.analysis=observed;
      s.overlay=U().makeOverlay(s);
      brush(s);
      U().bindKeys(s,()=>{s.local.tool='';s.render();});
    }
    s.render();
    if (s.overlay && !s.analysis && s.local.tab!=='stickers') requestAnalysis(s);
  }
  function leave() {
    if (!active) return;
    if (active.local) {active.local.tool='';active.local.sticker.id=null;}
    active.stickers?.destroy();
    active.ctx.setBackdrop?.('none');
    U().stop(active);
    active=null;
  }
  function painted() {
    active?.draw();
    active?.stickers?.sync();
  }

  window.LayersUI=Object.freeze({mount,painted,leave,backgroundChanged});
})();
