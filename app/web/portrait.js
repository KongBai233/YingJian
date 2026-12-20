/* 影简 0.3.0 · 人像、保护、液化与局部消除。照片读写与历史由工作台负责。 */
(() => {
  'use strict';
  const GREEN = '#65efa9', BLUE = '#75baff', RED = '#ff677e', GOLD = '#ffcc86', VIOLET = '#ccafff';
  const POINT_LIMIT = 64, PROTECT_LIMIT = 64, LIQUIFY_LIMIT = 128, TARGET_LIMIT = 32;
  const MIN_FACE = .6;
  const MANUAL_ID = /^m[1-9]\d*$/;
  const FACE_ID = /^(0[1-9]|1[0-6])$/;
  const IMAGE = /^data:image\/(?:png|jpeg);base64,[A-Za-z0-9+/=]+$/;
  const clamp = (n,min,max) => Math.min(max,Math.max(min,n));
  const bound = (n,min,max,otherwise=0) => typeof n === 'number' && Number.isFinite(n) ? clamp(n,min,max) : otherwise;
  const list = value => Array.isArray(value) ? value : [];
  const inside = pt => Array.isArray(pt) && pt.length === 2 && pt.every(n => typeof n === 'number' && n >= -1e-7 && n <= 1+1e-7);
  const validBox = box => Array.isArray(box) && box.length === 4 && inside(box.slice(0,2))
    && box[2] > 0 && box[3] > 0 && inside([box[0]+box[2],box[1]+box[3]]);
  const clone = value => JSON.parse(JSON.stringify(value));
  const analysisCache = new WeakMap();

  function el(tag,cls,text) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text !== undefined) node.textContent = text;
    return node;
  }
  function btn(key, text, action, pressed, disabled) {
    const button = el('button', 'small', text);
    button.type = 'button';
    button.dataset.f = key;
    button.addEventListener('click', action);
    if (pressed !== undefined && pressed !== null) button.setAttribute('aria-pressed', String(pressed));
    if (disabled) button.disabled = true;
    return button;
  }
  function note(text,status) {
    const p = el('p','s3-note',text);
    if (status) p.setAttribute('role','status');
    return p;
  }
  function group() { return el('div','s3-actions'); }
  function titleAt(root,text) { root.append(el('h2','',text)); }
  function field(at,label,control) {
    const wrap = el('label','s3-field');
    wrap.append(el('span','',label),control);
    at.append(wrap);
    return control;
  }
  function toggle(at,key,label,value,onChange) {
    const input = el('input');
    input.type = 'checkbox';
    input.checked = value;
    input.dataset.f = key;
    input.addEventListener('change',() => onChange(input.checked));
    return field(at,label,input);
  }
  function select(at,key,label,value,options,onChange) {
    const input = el('select');
    input.dataset.f = key;
    for (const [id,text] of options) {
      const option = el('option','',text);
      option.value = id;
      input.append(option);
    }
    input.value = value;
    input.addEventListener('change',() => onChange(input.value));
    return field(at,label,input);
  }
  function detail(at,s,key,label,initial=false) {
    const d = el('details','s3-section');
    d.open = s.local.expanded[key] ?? initial;
    d.addEventListener('toggle',() => { s.local.expanded[key] = d.open; });
    d.append(el('summary','',label));
    at.append(d);
    return d;
  }
  function section(a) { const d = el('div','s3-section s3-card'); a.append(d); return d; }
  function restoreFocus(panel,key,scroll) {
    panel.scrollTop = scroll;
    if (key) panel.querySelector('[data-f="' + CSS.escape(key) + '"]')?.focus({preventScroll:true});
  }
  function focusKey(panel) {
    return panel.contains(document.activeElement) ? document.activeElement.dataset.f : null;
  }
  function submit(s,label,pro) {
    const {panel} = s.ctx;
    const key = focusKey(panel), scroll = panel.scrollTop;
    s.liveCancel = null;
    s.pro = s.base = pro;
    s.ctx.commit(label,pro);
    if (s.alive) s.render();
    restoreFocus(panel,key,scroll);
  }
  function slider(at,s,o) {
    const wrap = el('div','s3-slider'), row = group();
    const label = el('label','',o.label), range = el('input'), numeric = el('input','num');
    const reset = btn(o.key+'-reset','↺',() => finish(o.neutral));
    const scale = o.scale || 1;
    const neutral = o.neutral ?? 0;
    // A null value means the selected targets have different values.
    label.htmlFor = range.id = o.key;
    range.dataset.f = o.key;
    numeric.dataset.f = o.key+'-num';
    numeric.setAttribute('aria-label',o.label+'数值');
    reset.setAttribute('aria-label',o.label+'复位');
    range.type = 'range';
    numeric.type = 'number';
    for (const [input,factor] of [[range,1],[numeric,scale]]) {
      input.min = o.min*factor; input.max = o.max*factor;
      input.step = factor;
      input.disabled = !!o.disabled;
    }
    let start = null, localStart;
    function mirror(n) {
      range.value = n ?? neutral;
      numeric.value = n == null ? '' : String(Number((n*scale).toFixed(3)));
      numeric.placeholder = n == null ? '不同' : '';
      range.setAttribute('aria-valuetext',n == null ? '数值不同' : numeric.value + (o.unit || ''));
      reset.disabled = !!o.disabled || n === neutral;
      const zero = 100*(neutral-o.min)/(o.max-o.min);
      const pos = 100*((n ?? neutral)-o.min)/(o.max-o.min);
      range.style.setProperty('--lo',Math.min(zero,pos)+'%');
      range.style.setProperty('--hi',Math.max(zero,pos)+'%');
    }
    function from(n) { return clamp(Math.round(n),o.min,o.max); }
    function adjust(n) {
      if (o.disabled) return;
      if (!start) { start = s.base; localStart = o.get(s.pro); }
      const value = from(n);
      mirror(value);
      if (o.local) o.set(value);
      else {
        s.pro = o.set(start,value);
        s.ctx.live(s.pro);
        s.draw();
      }
      s.liveCancel = () => {
        s.liveCancel = null;
        const previous = start; start = null;
        if (o.local) { o.set(localStart);mirror(localStart);return; }
        s.pro = previous;
        s.ctx.live(previous);
        mirror(o.get(previous));
        s.draw();
      };
    }
    function finish(n = neutral) {
      if (o.disabled || !Number.isFinite(n)) { mirror(o.get(s.pro)); return; }
      const base = start || s.base, value = from(n);
      start = null; s.liveCancel = null;
      if (o.local) { o.set(value); mirror(value); return; }
      if (o.get(base) !== value) submit(s,o.label,o.set(base,value));
      else if (s.pro !== base) { s.pro = base; s.ctx.live(base); mirror(value); s.draw(); }
      else mirror(value);
    }
    const initial = o.get(s.pro);
    mirror(initial);
    range.addEventListener('input',() => adjust(range.valueAsNumber));
    range.addEventListener('change',() => finish(range.valueAsNumber));
    range.addEventListener('pointercancel',() => { if (start) s.liveCancel?.(); });
    numeric.addEventListener('change',() => finish(numeric.valueAsNumber/scale));
    numeric.addEventListener('keydown',e => { if (e.key === 'Enter') numeric.blur(); });
    row.append(label,numeric);
    if (o.unit) row.append(el('span','s3-unit',o.unit));
    row.append(reset);
    wrap.append(row,range);
    at.append(wrap);
  }
  function localSlider(at,s,key,label,min,max,neutral) {
    slider(at,s,{key,label,min,max,neutral,local:true,get:() => s.local[key],
      set:value => { s.local[key] = value; }});
  }
  function cleanPoint(value) {
    const pt = Array.isArray(value) ? value.slice(0,2) : [value?.x,value?.y];
    if (!inside(pt)) return null;
    return {x:clamp(pt[0],0,1), y:clamp(pt[1],0,1), r:bound(Array.isArray(value) ? value[2] : value?.r,.004,.15,.018)};
  }
  function crop(s) { return s.ctx.geometry.cropOf(s.pro); }
  function original(s,display) {
    const [x,y,w,h] = crop(s);
    const value = s.ctx.geometry.inverse(x+display[0]*w,y+display[1]*h,s.ctx.p,s.pro);
    return inside(value) ? value.map(n => clamp(n,0,1)) : null;
  }
  function project(s,point) {
    const value = s.ctx.geometry.forward(point,s.ctx.p,s.pro);
    if (!value || !value.every(Number.isFinite)) return null;
    const [x,y,w,h] = crop(s);
    return [(value[0]-x)/w,(value[1]-y)/h];
  }
  function localPoint(s,event) {
    const r = s.overlay.hit.getBoundingClientRect();
    if (!(r.width && r.height)) return null;
    return [clamp((event.clientX-r.left)/r.width,0,1),clamp((event.clientY-r.top)/r.height,0,1)];
  }
  function photoSize(s) {
    const w = s.ctx.p.px?.width || s.ctx.p.width || 1, h = s.ctx.p.px?.height || s.ctx.p.height || 1;
    const short = Math.min(w,h);
    return [short/w,short/h];
  }
  function metric(s,a,b) {
    const [w,h] = photoSize(s);
    return Math.hypot((a[0]-b[0])/w,(a[1]-b[1])/h);
  }
  function stroke(s,g,brush,color,alpha=.6) {
    const pts = list(brush.pts).filter(inside).map(pt => project(s,pt)).filter(Boolean);
    if (!pts.length) return;
    const [sx,sy] = photoSize(s);
    const center = brush.pts[Math.floor(brush.pts.length/2)];
    const p0 = project(s,center), px = project(s,[center[0]+brush.r*sx,center[1]]);
    const py = project(s,[center[0],center[1]+brush.r*sy]);
    const {width:w,height:h}=g.canvas;
    const distance = q => q&&p0 ? Math.hypot((q[0]-p0[0])*w,(q[1]-p0[1])*h) : 0;
    const radius = Math.max(1,(distance(px)+distance(py))/2);
    g.save();
    g.globalAlpha = alpha; g.strokeStyle = g.fillStyle = color;
    g.lineWidth = 2*radius; g.lineCap = g.lineJoin = 'round';
    g.beginPath();
    if (pts.length===1) { g.arc(pts[0][0]*w,pts[0][1]*h,radius,0,2*Math.PI); g.fill(); }
    else { pts.forEach(([x,y],i) => i ? g.lineTo(x*w,y*h) : g.moveTo(x*w,y*h)); g.stroke(); }
    g.restore();
  }
  function vertices(g,points) {
    g.beginPath();
    points.forEach(([x,y],i) => i ? g.lineTo(x*g.canvas.width,y*g.canvas.height) : g.moveTo(x*g.canvas.width,y*g.canvas.height));
    g.closePath();
  }
  function boxAt(s,g,box,color,label) {
    if (!validBox(box)) return;
    const [x,y,w,h]=box;
    const pts=[[x,y],[x+w,y],[x+w,y+h],[x,y+h]].map(pt => project(s,pt));
    if (pts.some(pt => !pt)) return;
    g.strokeStyle=color; g.lineWidth=1.75;
    vertices(g,pts); g.stroke();
    if (!label) return;
    const a=pts[0];
    const ox=clamp(a[0]*g.canvas.width+3,0,g.canvas.width-28);
    const oy=clamp(a[1]*g.canvas.height+3,0,g.canvas.height-18);
    g.fillStyle='#121220e8'; g.fillRect(ox,oy,26,17);
    g.fillStyle=color; g.font='bold 11px system-ui'; g.fillText(label,ox+4,oy+12);
  }
  function disc(s,g,point) {
    const at = project(s,[point.x,point.y]);
    if (!at) return;
    const [rx,ry]=photoSize(s).map(n => n*point.r);
    const polygon=Array.from({length:24},(_,i) => {
      const a=i*Math.PI/12;
      return project(s,[point.x+rx*Math.cos(a),point.y+ry*Math.sin(a)]);
    }).filter(Boolean);
    if (polygon.length<3) return;
    vertices(g,polygon);
    g.fillStyle='#65efa954'; g.strokeStyle=GREEN; g.lineWidth=1.5;
    g.fill();g.stroke();
    g.beginPath();g.arc(at[0]*g.canvas.width,at[1]*g.canvas.height,2,0,2*Math.PI);
    g.fillStyle=GREEN;g.fill();
  }
  function makeOverlay(s) {
    const at = s.ctx.photoEl;
    if (!at) return null;
    const root=el('div','s3-overlay'), canvas=el('canvas'), hit=el('div','s3-hit');
    canvas.setAttribute('aria-hidden','true');
    hit.setAttribute('role','group');
    hit.setAttribute('aria-label','画布标注工具，按 Escape 退出');
    hit.tabIndex=0; hit.hidden=true;
    root.append(canvas,hit); at.append(root);
    return {root,canvas,hit};
  }
  function fitOverlay(s) {
    const o=s.overlay;
    if (!o) return null;
    const r=o.root.getBoundingClientRect();
    if (!(r.width && r.height)) return null;
    const k=Math.min(1,1100/Math.max(r.width,r.height));
    const w=Math.max(1,Math.round(r.width*k)),h=Math.max(1,Math.round(r.height*k));
    if (o.canvas.width!==w || o.canvas.height!==h) { o.canvas.width=w;o.canvas.height=h; }
    const g=o.canvas.getContext('2d');
    g.clearRect(0,0,w,h);
    return g;
  }
  function toolActive(s,active) {
    if (!s.overlay) return;
    s.overlay.hit.hidden=!active;
  }
  function pointer(s,handlers) {
    const target=s.overlay?.hit;
    if (!target) return;
    let gesture=null;
    function end(save,event) {
      const previous=gesture;
      if (!previous) return;
      gesture=null; s.gestureCancel=null;
      if (target.hasPointerCapture(previous.id)) target.releasePointerCapture(previous.id);
      if (save) handlers.finish(previous,event);
      else handlers.cancel();
    }
    target.addEventListener('pointerdown',e => {
      if (e.button !== 0 || gesture) return;
      const position=localPoint(s,e);
      if (!position) return;
      const g=handlers.start(position,original(s,position));
      if (!g) return;
      e.preventDefault();e.stopPropagation();
      gesture={...g,id:e.pointerId};
      try { target.setPointerCapture(e.pointerId); } catch { /* A detached surface cannot capture. */ }
      target.focus({preventScroll:true});
      s.gestureCancel=() => end(false);
    });
    target.addEventListener('pointermove',e => {
      if (gesture?.id!==e.pointerId) return;
      const position=localPoint(s,e);
      if (position) handlers.move(gesture,position,original(s,position));
    });
    target.addEventListener('pointerup',e => {
      if (gesture?.id!==e.pointerId) return;
      e.stopPropagation();
      end(true,e);
    });
    target.addEventListener('pointercancel',e => { if (gesture?.id===e.pointerId) end(false); });
    target.addEventListener('lostpointercapture',e => { if (gesture?.id===e.pointerId) end(false); });
    target.addEventListener('keydown',e => {
      if (e.key!=='Enter' && e.key!==' ') return;
      e.preventDefault();e.stopPropagation();
      const position=[.5,.5], pt=original(s,position);
      const g=handlers.start(position,pt);
      if (g) handlers.finish(g,e);
    });
  }
  function bindKeys(s,disableTool) {
    s.key=e => {
      if (e.key!=='Escape' || (!s.liveCancel && !s.gestureCancel && !s.local.tool)) return;
      e.preventDefault();e.stopPropagation();
      if (s.gestureCancel) s.gestureCancel();
      else if (s.liveCancel) s.liveCancel();
      else disableTool();
    };
    document.addEventListener('keydown',s.key,true);
  }
  function stop(s) {
    if (!s) return;
    s.alive=false;
    s.gestureCancel?.();
    s.overlay?.root.remove();
    document.removeEventListener('keydown',s.key,true);
  }
  function pushPoint(s,pts,point,radius) {
    if (!point || pts.length>=512) return;
    const previous=pts.at(-1);
    if (!previous || metric(s,previous,point)>Math.max(.0004,radius*.12)) pts.push(point);
  }
  function newLayerID(layers) {
    const used=new Set(layers.map(l => l.id));
    let next=1;
    while (used.has('l-'+next)) next++;
    return 'l-'+next;
  }
  function faces(data) {
    return list(data?.faces).filter(face => face && FACE_ID.test(face.label) && validBox(face.box));
  }
  function analysisOf(s) {
    const value = s.ctx.p?.analysis || s.ctx.analysis;
    return value && !value._compact ? value : null;
  }
  function analyze(s,notify) {
    const p=s.ctx.p;
    if (!p || !s.ctx.analyze) return;
    let cache=analysisCache.get(p);
    if (!cache) { cache={};analysisCache.set(p,cache); }
    const existing=analysisOf(s);
    if (existing && (!existing.id || existing.id===p.id)) { notify(existing);return; }
    if (cache.error) { notify(null,cache.error);return; }
    if (!cache.pending) {
      cache.pending=Promise.resolve().then(() => s.ctx.analyze()).then(result => {
        const value=result || p.analysis;
        if (!value || (value.id && value.id!==p.id)) throw new Error('没有收到当前照片的识别结果');
        if (p && (!p.analysis || p.analysis._compact)) p.analysis=value;
        return value;
      }).catch(error => { cache.error=error;throw error; }).finally(() => { cache.pending=null; });
    }
    cache.pending.then(result => { if (s.alive) notify(result); },
      error => { if (s.alive) notify(null,error); });
  }
  function retry(s,notify) { analysisCache.delete(s.ctx.p);analyze(s,notify); }

  const locals = new WeakMap();
  let active = null;
  function localFor(p) {
    if (!locals.has(p)) locals.set(p,{
      tab:'people',tool:'',expanded:{},selection:null,pointSize:18,protectSize:32,
      liquidSize:48,strength:45,inpaintSize:28,protectVisible:true,freezeVisible:true,
      liquidMode:'push',target:[],green:[],
    });
    return locals.get(p);
  }
  function editable(s) {
    const found=faces(s.analysis).filter(f=>typeof f.confidence==='number' && Number.isFinite(f.confidence) && f.confidence>=MIN_FACE);
    const manual=Object.entries(s.pro.portrait?.people || {}).filter(([id,v]) => MANUAL_ID.test(id) && v.manual && validBox(v.box))
      .map(([id,v])=>({label:id,box:v.box,manual:true}));
    return [...found,...manual].slice(0,TARGET_LIMIT);
  }
  function ensureSelection(s) {
    const items=editable(s), L=s.local;
    const saved=s.pro.portrait?.selected;
    if (L.selection===null) {
      const prior=items.find(item => item.label===saved);
      L.selection=prior ? [prior.label] : items.length===1 ? [items[0].label] : [];
      if (!s.analysis && !items.length) L.selection=null;
    } else L.selection=L.selection.filter(id=>items.some(item=>item.label===id));
  }
  function protection(pro,p) {
    return {points:list(pro.protect?.points ?? p.points).map(cleanPoint).filter(Boolean).slice(0,POINT_LIMIT),
      strokes:list(pro.protect?.strokes).slice(0,PROTECT_LIMIT)};
  }
  function liquidity(pro) {
    return {freeze:list(pro.liquify?.freeze),strokes:list(pro.liquify?.strokes)};
  }
  function selected(s) {
    return editable(s).filter(item => list(s.local.selection).includes(item.label));
  }
  function updatePeople(s,pro,update) {
    const targets=selected(s), info={...pro.portrait}, people={...info.people};
    for (const face of targets) {
      const previous=people[face.label] || {};
      people[face.label]=update({box:face.box.slice(),manual:!!face.manual,enabled:true,...previous});
    }
    if (targets.length===1) info.selected=targets[0].label;
    else delete info.selected;
    return {...pro,portrait:{...info,people}};
  }
  function currentValue(s,pro,read) {
    const values=selected(s).map(f => read(pro.portrait?.people?.[f.label]));
    return values.every(n => n===values[0]) ? (values[0] ?? 0) : null;
  }
  function personSlider(at,s,part,key,label,min=0,max=100) {
    slider(at,s,{key:'por-'+key,label,min,max,disabled:!selected(s).length,
      get:pro => currentValue(s,pro,person=>bound(person?.[part]?.[key],min,max)),
      set:(pro,n) => updatePeople(s,pro,person=>({...person,[part]:{...person[part],[key]:n}})),
    });
  }
  function tabs(at,s) {
    const row=group();row.classList.add('s3-tabs');
    const keys=[['people','人物'],['protect','保护'],['liquify','液化'],['inpaint','消除']];
    for (const [id,label] of keys) row.append(btn('por-tab-'+id,label,() => {
      if (s.local.tab===id) return;
      abandon(s);
      s.local.tab=id;s.local.tool='';s.render();
    },s.local.tab===id));
    at.append(row);
  }
  function setTool(s,key) {
    abandon(s);
    s.local.tool=s.local.tool===key?'':key;
    s.render();
  }
  function toolButton(at,s,key,label) {
    at.append(btn('por-tool-'+key,label,()=>setTool(s,key),s.local.tool===key));
  }
  function analysisStatus(at,s) {
    if (s.analysis) return;
    if (!s.analysisError) { at.append(note('正在本机识别人物…',true));return; }
    const row=group();
    row.append(note('识别失败，可手动框选。',true),
      btn('por-retry','重试识别',()=>{
        s.analysisError=null;s.render();retry(s,(data,error)=>onAnalysis(s,data,error));
      }));
    at.append(row);
  }
  function peoplePanel(at,s) {
    const pick=section(at);
    pick.append(el('h3','','选定人物'));
    analysisStatus(pick,s);
    const items=editable(s);
    if (s.analysis && !items.length) pick.append(note('未找到可靠人脸。遮挡或侧脸可以手动框选。'));
    if (items.length>1 && !selected(s).length) pick.append(note('先选一位人物再调整，也可以明确全选。',true));
    if (selected(s).length>1) pick.append(note('当前调整将同时应用到所选人物。'));
    if (items.length) {
      const portraits=el('div','s3-people');
      items.forEach((f,i)=>{
        const id=f.label;
        const b=btn('por-person-'+id,f.manual?'手动 '+id.slice(1):id,()=>{
          s.local.selection=[id];s.local.tool='';s.render();
        },list(s.local.selection).includes(id));
        b.setAttribute('aria-label',f.manual?'选择手动人物 '+id.slice(1):'选择人物 '+id);
        if (typeof f.thumb==='string' && IMAGE.test(f.thumb)) {
          const image=el('img');image.alt='';image.src=f.thumb;b.prepend(image);
        } else {
          const icon=el('span','s3-avatar',String(i+1).padStart(2,'0'));icon.setAttribute('aria-hidden','true');b.prepend(icon);
        }
        portraits.append(b);
      });
      pick.append(portraits);
    }
    const actions=group();
    if (items.length>1) actions.append(btn('por-all','全选',()=>{
      s.local.selection=items.map(f=>f.label);s.local.tool='';s.render();
    },selected(s).length===items.length));
    toolButton(actions,s,'manual','手动框选人物');
    const manual=selected(s).filter(f=>f.manual);
    if (manual.length===1 && selected(s).length===1) actions.append(btn('por-remove-manual','移除框选',()=>{
      const portrait={...s.base.portrait,people:{...s.base.portrait.people}};
      delete portrait.people[manual[0].label];
      if (portrait.selected===manual[0].label) delete portrait.selected;
      s.local.selection=[];
      submit(s,'移除手动人物',{...s.base,portrait});
    }));
    pick.append(actions);
    if (s.local.tool==='manual') pick.append(note('在画布拖框覆盖人物头部。',true));
    if (!selected(s).length) return;
    const enabled=toggle(pick,'por-enabled','启用所选人物',currentValue(s,s.pro,p=>p?.enabled===false?0:1)===1,
      value => submit(s,value?'启用人物':'停用人物',updatePeople(s,s.base,p=>({...p,enabled:value}))));
    enabled.indeterminate=currentValue(s,s.pro,p=>p?.enabled===false?0:1)===null;

    const skin=detail(at,s,'skin','皮肤与眼牙',true);
    for (const [key,label] of [['smooth','自然磨皮'],['blemish','祛痘淡斑'],['darkCircle','淡黑眼圈'],
      ['teeth','牙齿提亮'],['eyeBright','眼周提亮'],['skinTone','肤色均匀']]) personSlider(skin,s,'skin',key,label);
    const reshape=detail(at,s,'reshape','五官与肩颈');
    personSlider(reshape,s,'reshape','faceSlim','瘦脸',-100);
    personSlider(reshape,s,'reshape','jaw','下颌',-100);
    const linked=currentValue(s,s.pro,p=>p?.reshape?.linkLR===false?0:1);
    const link=toggle(reshape,'por-link','左右眼联动',linked===1,
      value=>submit(s,value?'联动左右眼':'独立调整左右眼',updatePeople(s,s.base,p=>({...p,reshape:{...p.reshape,linkLR:value}}))));
    link.indeterminate=linked===null;
    if (linked===null) reshape.append(note('所选人物的联动设置不同，请先统一再调整眼部。'));
    if (linked===1) personSlider(reshape,s,'reshape','eyeSize','双眼大小',-100);
    if (linked===0) {
      personSlider(reshape,s,'reshape','eyeLeft','左眼大小',-100);
      personSlider(reshape,s,'reshape','eyeRight','右眼大小',-100);
    }
    for (const [key,label] of [['noseSlim','窄鼻'],['lipFull','丰唇'],['neckShoulder','肩颈修饰']]) personSlider(reshape,s,'reshape',key,label,-100);
    const makeup=detail(at,s,'makeup','发丝、轻妆与衣物');
    for (const [key,label] of [['hairTidy','发丝整理'],['lipColor','唇色'],['lipHue','唇色色相'],
      ['blush','腮红'],['clothSmooth','衣物去皱']]) personSlider(makeup,s,'makeup',key,label,key==='lipHue'?-100:0);
    makeup.append(note('本地轻量修饰适合小幅调整。遮挡、散乱发丝和复杂褶皱可能需要手工修补。'));
  }
  function protectPanel(at,s) {
    const card=section(at), values=protection(s.pro,s.ctx.p);
    card.append(el('h3','','特征保护'));
    const row=group();
    toolButton(row,s,'point','保护点');
    toolButton(row,s,'protect','保护笔刷');
    card.append(row);
    toggle(card,'por-show-protect','显示绿色保护区',s.local.protectVisible,value=>{s.local.protectVisible=value;s.draw();});
    localSlider(card,s,'pointSize','保护点半径',4,150,18);
    localSlider(card,s,'protectSize','保护笔刷半径',4,150,32);
    const actions=group();
    const undo=btn('por-undo-protect','撤销最后一笔',()=>submit(s,'撤销保护笔划',{...s.base,
      protect:{...values,strokes:values.strokes.slice(0,-1)}}));
    undo.disabled=!values.strokes.length;
    const clear=btn('por-clear-protect','清空保护区',()=>submit(s,'清空特征保护',{...s.base,protect:{points:[],strokes:[]}}));
    clear.disabled=!(values.points.length || values.strokes.length);
    actions.append(undo,clear);card.append(actions);
    card.append(note(values.points.length+' 个保护点 · '+values.strokes.length+' 笔'));
    card.append(note('点击已有保护点可移除。保护区优先于磨皮、祛痘和局部消除。全图曝光和裁剪仍作用于整图。'));
  }
  function liquifyPanel(at,s) {
    const card=section(at), values=liquidity(s.pro), row=group();
    card.append(el('h3','','液化与冻结'));
    const modes=[['push','推移'],['pinch','收缩'],['bloat','膨胀'],['restore','恢复']];
    for (const [id,label] of modes) row.append(btn('por-liquid-'+id,label,()=>{
      s.local.tool=s.local.tool==='liquify' && s.local.liquidMode===id?'':'liquify';
      s.local.liquidMode=id;s.render();
    },s.local.tool==='liquify' && s.local.liquidMode===id));
    toolButton(row,s,'freeze','冻结画笔');
    card.append(row);
    localSlider(card,s,'liquidSize','笔刷半径',8,250,48);
    localSlider(card,s,'strength','力度',1,100,45);
    toggle(card,'por-show-freeze','显示蓝色冻结区',s.local.freezeVisible,value=>{s.local.freezeVisible=value;s.draw();});
    const actions=group();
    const a=btn('por-clear-liquid','清空液化',()=>submit(s,'清空液化',{...s.base,liquify:{...values,strokes:[]}}));
    const b=btn('por-clear-freeze','清空冻结',()=>submit(s,'清空冻结',{...s.base,liquify:{...values,freeze:[]}}));
    a.disabled=!values.strokes.length;b.disabled=!values.freeze.length;
    actions.append(a,b);card.append(actions,note('蓝色区域不参与液化。清空笔划会保留其他调整。'));
  }

  function abandon(s) {
    s.request++;
    s.busy=false;
    s.candidate=null;
    s.candidateImage?.remove();
    s.candidateImage=null;
  }
  async function preview(s) {
    if (s.busy || !s.local.target.length) return;
    abandon(s);
    s.busy=true;
    s.local.tool='';
    s.message='正在计算局部修补…';
    const token=s.request;
    const data={
      id:s.ctx.p.id,v:s.ctx.state.v,pro:s.base,target:clone(s.local.target),
      protect:clone(s.local.green),protectPoints:protection(s.base,s.ctx.p).points,
    };
    s.render();
    const present=()=>s.alive && token===s.request;
    try {
      const result=await window.YJ.call('previewInpaint',data);
      if (!present()) return;
      if (result.blocked) {
        s.message=typeof result.reason==='string' ? result.reason : '红色目标完全落在保护区内，已阻止修补。';
        s.ctx.toast(s.message);
        return;
      }
      if (typeof result.src!=='string' || !IMAGE.test(result.src)) throw new Error('修补候选没有可显示的预览');
      const image=el('img','s3-candidate');
      image.alt='未保留的修补候选';
      image.src=result.src;
      await image.decode();
      if (!present()) return;
      if (!s.overlay) throw new Error('画布当前不可用');
      s.overlay.root.insertBefore(image,s.overlay.canvas);
      s.candidateImage=image;
      s.candidate={target:data.target,protect:data.protect,protectPoints:data.protectPoints};
      const hints=[];
      if (result.partialOverlap) {
        const ratio=bound(result.effectiveRatio,0,1,-1);
        hints.push(ratio>=0?'扣除保护区后，约修补红笔目标的 '+Math.round(ratio*100)+'%。':'只修补未受保护的目标区域。');
      }
      if (result.hitsPerson) hints.push('修补范围触及人物，请查看候选后再决定。');
      s.message=hints.join(' ') || '候选已显示，保留后才加入历史。';
    } catch (error) {
      if (present()) s.message='无法预览修补。'+String(error?.message || error);
    } finally {
      if (present()) { s.busy=false;s.render(); }
    }
  }
  function inpaintPanel(at,s) {
    const card=section(at), L=s.local, row=group();
    card.append(el('h3','','局部消除与修补'));
    card.append(note('用红笔圈涂目标，绿笔保留需要保护的细节。复杂纹理可分小块处理。'));
    toolButton(row,s,'target','红笔 · 目标');
    toolButton(row,s,'green','绿笔 · 保护');
    card.append(row);
    localSlider(card,s,'inpaintSize','笔刷半径',4,150,28);
    const actions=group();
    if (s.candidate) {
      const keep=btn('por-keep','保留为局部层',()=>{
        const layers=list(s.base.retouchLayers);
        if (layers.length>=32) { s.ctx.toast('已达到 32 层上限，请先移除不用的图层');return; }
        const id=newLayerID(layers), number=id.slice(2);
        const inpaint=s.candidate;
        abandon(s);L.target=[];L.green=[];L.tool='';
        submit(s,'保留局部消除',{...s.base,retouchLayers:[...layers,{
          id,name:'局部消除 '+number,kind:'inpaint',visible:true,opacity:100,blend:'normal',inpaint,
        }]});
      });
      keep.classList.add('main');
      actions.append(keep,btn('por-drop','放弃候选',()=>{
        abandon(s);s.message='已放弃候选，历史没有改变。';s.render();
      }));
    } else {
      const begin=btn('por-preview',s.busy?'正在计算…':'预览候选',()=>preview(s));
      begin.classList.add('main');
      begin.disabled=s.busy || !L.target.length;
      const clear=btn('por-clear-inpaint','清空红绿草稿',()=>{
        abandon(s);L.target=[];L.green=[];L.tool='';s.message='';s.render();
      });
      clear.disabled=!L.target.length&&!L.green.length;
      actions.append(begin,clear);
    }
    card.append(actions);
    if (s.message) card.append(note(s.message,true));
  }

  function draftBox(s,a,b) {
    if (!a || !b) return null;
    const loX=Math.min(a[0],b[0]), hiX=Math.max(a[0],b[0]);
    const loY=Math.min(a[1],b[1]), hiY=Math.max(a[1],b[1]);
    const vertices=[[loX,loY],[hiX,loY],[hiX,hiY],[loX,hiY]].map(pos=>original(s,pos));
    if (vertices.some(pt=>!pt)) return null;
    const x=Math.min(...vertices.map(pt=>pt[0])), y=Math.min(...vertices.map(pt=>pt[1]));
    const w=Math.max(...vertices.map(pt=>pt[0]))-x, h=Math.max(...vertices.map(pt=>pt[1]))-y;
    return w>=.015 && h>=.015 ? [x,y,w,h] : null;
  }
  function addManual(s,a,b) {
    const box=draftBox(s,a,b);
    if (!box) { s.ctx.toast('请在原图内拖出一个可用的人物框');return; }
    const portrait={...s.base.portrait,people:{...s.base.portrait?.people}};
    if (Object.keys(portrait.people).length>=TARGET_LIMIT || editable(s).length>=TARGET_LIMIT) {
      s.ctx.toast('已达到人物选区数量上限');return;
    }
    let idx=1;
    while (portrait.people['m'+idx]) idx++;
    const id='m'+idx;
    portrait.selected=id;
    portrait.people[id]={box,manual:true,enabled:true};
    s.local.selection=[id];s.local.tool='';
    submit(s,'手动框选人物',{...s.base,portrait});
  }
  function addProtectionPoint(s,pt) {
    const values=protection(s.base,s.ctx.p);
    const found=values.points.findIndex(p=>metric(s,[p.x,p.y],pt)<=p.r);
    if (found>=0) {
      const points=values.points.filter((_,i)=>i!==found);
      submit(s,'移除保护点',{...s.base,protect:{...values,points}});
      return;
    }
    if (values.points.length>=POINT_LIMIT) { s.ctx.toast('已达到 64 个保护点上限');return; }
    const point={x:pt[0],y:pt[1],r:s.local.pointSize/1000};
    submit(s,'添加保护点',{...s.base,protect:{...values,points:[...values.points,point]}});
  }
  function finishPaint(s,g) {
    const brush={r:g.r,pts:g.pts};
    const L=s.local;
    if (g.tool==='protect') {
      const p=protection(s.base,s.ctx.p);
      if (p.strokes.length>=PROTECT_LIMIT) { s.ctx.toast('保护涂绘已达到 64 笔上限');return; }
      submit(s,'绘制保护区',{...s.base,protect:{...p,strokes:[...p.strokes,brush]}});
    } else if (g.tool==='liquify' || g.tool==='freeze') {
      const data=liquidity(s.base), key=g.tool==='freeze'?'freeze':'strokes';
      if (data[key].length>=LIQUIFY_LIMIT) { s.ctx.toast('此类笔划已达到 128 笔上限');return; }
      if (key==='strokes' && g.mode==='push' && g.pts.length<2) return;
      if (key==='strokes') { brush.mode=g.mode;brush.strength=g.strength; }
      submit(s,key==='freeze'?'冻结区域':'液化笔划',{...s.base,liquify:{...data,[key]:[...data[key],brush]}});
    } else {
      const key=g.tool==='target'?'target':'green';
      if (L[key].length>=PROTECT_LIMIT) { s.ctx.toast('此类草稿已达到 64 笔上限');return; }
      L[key]=[...L[key],brush];s.message='';s.render();
    }
  }
  function portraitPointer(s) {
    pointer(s,{
      start:(display,pt)=>{
        const {tool}=s.local;
        if (!tool || !pt || s.busy || s.candidate) return null;
        const sizes={protect:s.local.protectSize,liquify:s.local.liquidSize,freeze:s.local.liquidSize,
          target:s.local.inpaintSize,green:s.local.inpaintSize};
        const g={tool,begin:display,end:display,pts:[pt],r:(sizes[tool]||18)/1000,
          strength:s.local.strength,mode:s.local.liquidMode};
        s.draft=g;s.draw();
        return g;
      },
      move:(g,display,pt)=>{
        g.end=display;
        if (g.tool!=='manual' && g.tool!=='point') pushPoint(s,g.pts,pt,g.r);
        s.draft=g;s.draw();
      },
      finish:(g,event)=>{
        s.draft=null;
        if (g.tool==='manual') addManual(s,g.begin,g.end);
        else if (g.tool==='point') addProtectionPoint(s,g.pts[0]);
        else {
          if (event.type==='pointerup') {
            const pos=localPoint(s,event);
            if (pos) pushPoint(s,g.pts,original(s,pos),g.r);
          }
          finishPaint(s,g);
        }
        if (s.alive) s.draw();
      },
      cancel:()=>{s.draft=null;s.draw();},
    });
  }
  function draw(s) {
    const g=fitOverlay(s);
    if (!g) return;
    const {tab,tool}=s.local;
    if (s.candidate) {
      toolActive(s,false);
      return;
    }
    if (tab==='people') {
      const chosen=list(s.local.selection);
      for (const f of editable(s)) boxAt(s,g,f.box,chosen.includes(f.label)?GREEN:VIOLET,f.label);
    }
    if ((tab==='protect' || tab==='inpaint' || tab==='liquify') && s.local.protectVisible) {
      const p=protection(s.pro,s.ctx.p);
      p.strokes.forEach(b=>stroke(s,g,b,GREEN,.4));
      p.points.forEach(pt=>disc(s,g,pt));
    }
    if (tab==='liquify' && s.local.freezeVisible) liquidity(s.pro).freeze.forEach(b=>stroke(s,g,b,BLUE,.45));
    if (tab==='inpaint') {
      s.local.target.forEach(b=>stroke(s,g,b,RED,.63));
      s.local.green.forEach(b=>stroke(s,g,b,GREEN,.52));
    }
    if (s.draft) {
      const d=s.draft;
      if (d.tool==='manual') {
        const r=draftBox(s,d.begin,d.end);
        if (r) boxAt(s,g,r,GREEN);
      } else if (d.tool!=='point') {
        const color=d.tool==='freeze'?BLUE:d.tool==='target'?RED:d.tool==='liquify'?GOLD:GREEN;
        stroke(s,g,d,color,.75);
      }
    }
    toolActive(s,!!tool && !s.busy);
  }
  function render(s) {
    const {panel}=s.ctx, key=focusKey(panel), top=panel.scrollTop;
    const root=el('div','s3-panel');
    titleAt(root,'人像精修');
    panel.replaceChildren(root);
    if (!s.ctx.p || s.ctx.p.missing || s.ctx.p.pending) {
      root.append(note('照片预览可用后即可调整。'));
      return;
    }
    ensureSelection(s);
    tabs(root,s);
    const drawTab={people:peoplePanel,protect:protectPanel,liquify:liquifyPanel,inpaint:inpaintPanel};
    drawTab[s.local.tab](root,s);
    restoreFocus(panel,key,top);
    s.draw();
  }
  function onAnalysis(s,data,error) {
    if (!s.alive || (data?.id && data.id!==s.ctx.p.id)) return;
    s.analysis=data;s.analysisError=error;
    s.render();
  }
  function exit(s,clear) {
    if (!s) return;
    abandon(s);stop(s);
    if (clear && s.local) {
      s.local.tool='';s.local.target=[];s.local.green=[];
    }
  }
  function mount(ctx) {
    const previous=active;
    const same=previous?.ctx.p===ctx.p;
    // Keep strokes during redraw of one photo, but discard candidates and outstanding requests.
    exit(previous,!same);
    const p=ctx.p;
    const s=active={ctx,alive:true,request:0,base:ctx.state?.pro||{},message:'',
      local:p?localFor(p):null};
    s.pro=s.base;
    s.render=()=>render(s);s.draw=()=>draw(s);
    if (p && !p.missing && !p.pending) {
      const data=analysisOf(s);
      if (data && (!data.id || data.id===p.id)) s.analysis=data;
      s.overlay=makeOverlay(s);
      portraitPointer(s);
      bindKeys(s,()=>{
        s.local.tool='';s.render();
      });
    }
    s.render();
    if (s.overlay && !s.analysis) analyze(s,(data,error)=>onAnalysis(s,data,error));
  }
  function leave() {
    exit(active,true);
    active=null;
  }
  function painted() { active?.draw(); }

  // The two modules share the same brush geometry and interaction primitives.
  const tools=Object.freeze({el,btn,note,group,titleAt,field,toggle,select,detail,section,focusKey,
    restoreFocus,slider,localSlider,submit,list,bound,inside,toolActive,makeOverlay,pointer,bindKeys,
    stop,fitOverlay,stroke,pushPoint,newLayerID,localPoint,original,analysisOf,analyze,retry,faces});
  window.PortraitUI=Object.freeze({mount,painted,leave,tools});
})();
