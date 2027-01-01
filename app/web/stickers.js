/* 影简 · 本地透明贴纸图层与画布交互。 */
(() => {
  'use strict';

  const MAX=32;
  const uuid='[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
  const assetID=new RegExp('^st-'+uuid+'$');
  const receiptID=new RegExp('^'+uuid+'$','i');
  const list=pro=>Array.isArray(pro?.stickers) ? pro.stickers : [];
  function withList(pro,items) {
    const next={...pro};
    if (items.length) next.stickers=items;
    else delete next.stickers;
    return next;
  }
  function asset(value) {
    const {id,name,sha256,width,height,thumb}=value||{};
    if (!assetID.test(id)||name!=='素材贴纸.png'||!/^[0-9a-f]{64}$/.test(sha256)||
        ![width,height].every(n=>Number.isInteger(n)&&n>=1&&n<=8192)||width*height>16000000||
        !window.MaterialsUI.png(thumb)||thumb.length>22+4*Math.ceil(256*1024/3)) return null;
    return {id,sha256,width,height,thumb};
  }
  function newItem(value,items) {
    const names=new Set(items.map(item=>item.name));
    let n=1;
    while (names.has('贴纸 '+n)) n++;
    const {id:assetId,sha256,width,height}=value;
    return {id:'stk-'+crypto.randomUUID(),assetId,sha256,name:'贴纸 '+n,width,height,
      x:.5,y:.5,scale:.25,rotation:0,opacity:100,visible:true};
  }

  const clamp=(n,min,max)=>Math.min(max,Math.max(min,n));
  const round=(n,scale=1000)=>Math.round(n*scale)/scale;
  const percent=n=>Math.round(n*1000)/10;
  const normAngle=n=>n>=-180&&n<=180?n:((n+180)%360+360)%360-180;
  const nameValid=name=>name!=='.'&&name!=='..'&&name.length>0&&[...name].length<=64&&
    new TextEncoder().encode(name).length<=256&&!/[\\/:\p{Cc}\p{Cf}\p{Cs}]/u.test(name);
  const label={move:'移动贴纸',scale:'缩放贴纸',rotate:'旋转贴纸'};
  const motionKeys={ArrowLeft:'move',ArrowRight:'move',ArrowUp:'move',ArrowDown:'move',
    '+':'scale','=':'scale','-':'scale','[':'rotate',']':'rotate'};

  function geometry(w,h,item) {
    const unit=item.scale*Math.min(w,h)/Math.max(item.width,item.height);
    return {x:w*item.x,y:h*item.y,w:item.width*unit,h:item.height*unit,angle:item.rotation*Math.PI/180};
  }
  const rectKeys=['left','top','width','height'];
  const sameBox=(a,b)=>rectKeys.every(k=>Math.abs(a[k]-b[k])<.01);
  function localPoint(g,x,y) {
    return [Math.cos(g.angle)*(x-g.x)+Math.sin(g.angle)*(y-g.y),
      -Math.sin(g.angle)*(x-g.x)+Math.cos(g.angle)*(y-g.y)];
  }

  function create(ctx) {
    const {el,btn,group,note}=window.PortraitUI.tools;
    const root=el('div','s3-sticker-overlay');
    const underlay=el('img','s3-sticker-underlay');
    underlay.alt='';underlay.hidden=true;underlay.draggable=false;
    const focus=el('div','s3-sticker-hit');
    focus.tabIndex=0;
    focus.setAttribute('role','group');
    focus.setAttribute('aria-label','贴纸画布。方向键移动所选贴纸，Tab 切换贴纸，Esc 取消选择');
    const box=el('div','s3-sticker-box');
    const proxy=el('img','s3-sticker-proxy');proxy.alt='';proxy.draggable=false;proxy.hidden=true;
    const badge=el('span','s3-sticker-tag');
    const handles=['nw','ne','sw','se','rotate'].map(part=>{
      const node=el('span','s3-sticker-handle s3-sticker-'+part);
      node.dataset.stickerHandle=part==='rotate'?'rotate':'scale';
      node.setAttribute('aria-hidden','true');
      return node;
    });
    box.append(proxy,badge,...handles);
    const guides=['x','y'].map(axis=>el('span','s3-sticker-guide s3-sticker-guide-'+axis));
    const readout=el('span','s3-sticker-readout');
    readout.hidden=true;readout.setAttribute('aria-hidden','true');
    focus.append(...guides,box,readout);root.append(underlay,focus);root.hidden=true;
    ctx.photoEl.append(root);

    const items=list(ctx.pro);
    const images=new Map();
    let panel,viewNote,gesture,keyEdit,keyTimer,closed=false,announced=0;
    const chosen=()=>items.find(item=>item.id===ctx.selection.id);
    const thumb=item=>ctx.assets.get(item.assetId)?.thumb;
    const shown=()=>!!panel?.isConnected&&ctx.canShow();
    const ready=()=>shown()&&ctx.frameReady();
    const editBlock=()=>ctx.block(false);
    const display=()=>ctx.after.getBoundingClientRect();
    const position=(node,left,top)=>{node.style.left=left+'px';node.style.top=top+'px';};
    const statement=item=>`X ${percent(item.x)}% · Y ${percent(item.y)}% · 缩放 ${percent(item.scale)}% · 旋转 ${round(item.rotation,10)}°`;

    function draw() {
      const canShow=shown();
      root.hidden=!canShow;
      if (viewNote) viewNote.hidden=canShow;
      if (!canShow) return;
      const bounds=display(), moving=gesture;
      const item=moving?.draft||keyEdit?.draft||chosen();
      box.hidden=!item||(!ready()&&!!thumb(item));
      if (box.hidden||!bounds.width||!bounds.height) return;
      const photo=ctx.photoEl.getBoundingClientRect();
      const g=geometry(bounds.width,bounds.height,item);
      const left=bounds.left-photo.left,top=bounds.top-photo.top;
      position(box,left+g.x,top+g.y);
      box.style.width=g.w+'px';box.style.height=g.h+'px';
      box.style.transform=`translate(-50%, -50%) rotate(${item.rotation}deg)`;
      const source=thumb(item);
      const passive=!item.visible||!source||!!editBlock();
      box.classList.toggle('passive',passive);
      box.classList.toggle('compact',Math.min(g.w,g.h)<28);
      box.classList.toggle('rotate-below',g.y-Math.cos(g.angle)*(g.h/2+20)<-6);
      badge.textContent=!source?'文件不可用':!item.visible?'已隐藏':'';
      badge.hidden=!badge.textContent;
      for (const handle of handles) handle.hidden=passive||!ready();
      proxy.hidden=!moving?.underlay||!source||!item.visible;
      if (!proxy.hidden) {
        if (proxy.getAttribute('src')!==source) proxy.src=source;
        proxy.style.opacity=String(item.opacity/100);
      }
      guides[0].hidden=!moving?.snapX;
      guides[1].hidden=!moving?.snapY;
      readout.hidden=!moving?.moved;
      if (moving?.moved) {
        readout.textContent=moving.type==='move'?`X ${percent(item.x)}% · Y ${percent(item.y)}%`:
          moving.type==='scale'?`缩放 ${percent(item.scale)}%`:`旋转 ${round(item.rotation,10)}°`;
        position(readout,clamp(moving.lastX-bounds.left+12,0,Math.max(0,bounds.width-128)),
          clamp(moving.lastY-bounds.top+14,0,Math.max(0,bounds.height-25)));
      }
    }
    function select(id,restoreFocus=false) {
      ctx.selection.id=id;
      if (panel?.isConnected) render(panel);
      if (restoreFocus) (panel.querySelector('[data-f="sticker-name-'+id+'"]')||
        panel.querySelector('[data-f="sticker-add"]'))?.focus({preventScroll:true});
      draw();
    }
    function commit(items,label,focusKey) {
      if (closed || editBlock()) return false;
      return ctx.commit(label,withList(ctx.pro,items),focusKey);
    }
    const change=(item,patch,description,key)=>commit(items.map(row=>row.id===item.id?{...row,...patch}:row),description,key);
    function remove(item) {
      const at=items.indexOf(item);
      const next=items.filter(row=>row!==item);
      if (ctx.selection.id===item.id) ctx.selection.id=(next[at]||next[at-1])?.id??null;
      commit(next,'删除贴纸',ctx.selection.id?'sticker-name-'+ctx.selection.id:'sticker-add');
    }
    function order(item,delta) {
      const next=items.slice(),at=next.indexOf(item),to=at+delta;
      if (to<0||to>=next.length) return;
      [next[at],next[to]]=[next[to],next[at]];
      commit(next,delta>0?'上移贴纸':'下移贴纸');
    }

    function field(host,item,key,title,{min,max,step=1,factor=1,initial,history}) {
      const row=el('label','s3-sticker-field',title);
      const input=el('input');
      const id='sticker-field-'+key,value=round(item[key]*factor,1000);
      input.type='number';input.min=min;input.max=max;input.step=step;input.value=value;
      input.dataset.f=id;input.setAttribute('aria-label',title);input.disabled=!!ctx.block(false,false);
      const save=()=>{
        const n=input.valueAsNumber;
        if (!Number.isFinite(n)||n<min||n>max||(key==='opacity'&&!Number.isInteger(n))) {
          input.value=value;ctx.toast(`请输入 ${min} 至 ${max} 之间的${key==='opacity'?'整数':'数值'}。`);return;
        }
        if (n!==value) change(item,{[key]:n/factor},history,id);
      };
      input.onchange=save;
      input.onkeydown=e=>{
        if (e.key==='Enter') { e.preventDefault();save(); }
        if (e.key==='Escape') { e.stopPropagation();input.value=value; }
      };
      row.append(input);
      if (initial!==undefined) {
        const slider=el('input');
        slider.type='range';slider.min=min;slider.max=max;slider.step=step;slider.value=value;
        slider.disabled=input.disabled;slider.dataset.f=id+'-range';slider.setAttribute('aria-label',title+'滑杆');
        slider.oninput=()=>{input.value=slider.value;};
        slider.onchange=()=>{if (slider.valueAsNumber!==value) change(item,{[key]:slider.valueAsNumber/factor},history,slider.dataset.f);};
        row.append(slider);
        const reset=btn(id+'-reset','↺',()=>change(item,{[key]:initial},history),undefined,input.disabled||item[key]===initial);
        reset.setAttribute('aria-label','重置'+title);row.append(reset);
      }
      host.append(row);
    }
    function render(host) {
      panel=host;
      const general=ctx.block(false,false),blocked=ctx.block(true,false), top=group();
      top.classList.add('s3-sticker-top');
      top.append(el('strong','',`贴纸 ${items.length}/${MAX}`),
        btn('sticker-add',items.length?'添加贴纸…':'从素材中心添加贴纸…',()=>ctx.open(),undefined,!!blocked));
      host.replaceChildren(top);
      if (blocked) host.append(note(blocked,true));
      if (ctx.precision) host.append(note(`高精度照片：${ctx.precision}合成，画布显示的是预览。`));
      viewNote=note('切回「修后」可在画布上调整贴纸，右侧仍可修改数值。');
      viewNote.hidden=ctx.canShow();host.append(viewNote);
      if (!items.length) host.append(note('还没有贴纸。从本机文件夹选一张透明 PNG，即可在画面上调整。'));
      const rows=el('div','s3-sticker-list');
      for (const item of items.slice().reverse()) {
        const line=el('div','s3-sticker-row');
        const toggle=btn('sticker-toggle-'+item.id,item.visible?'◉':'○',
          ()=>change(item,{visible:!item.visible},item.visible?'隐藏贴纸':'显示贴纸'),item.visible,!!general);
        toggle.setAttribute('aria-label',(item.visible?'隐藏 ':'显示 ')+item.name);
        const icon=el('span','s3-sticker-thumb');icon.setAttribute('aria-hidden','true');
        const src=thumb(item);
        if (src) {const img=el('img');img.alt='';img.src=src;icon.append(img);}
        const pick=btn('sticker-name-'+item.id,item.name+(!src?' · 文件不可用':item.visible?'':' · 已隐藏'),
          ()=>select(item.id,true),item.id===ctx.selection.id);
        pick.title=item.name;
        pick.classList.add('s3-sticker-name');
        line.append(toggle,icon,pick);rows.append(line);
      }
      host.append(rows);
      const item=chosen();
      if (item) {
        const props=el('div','s3-sticker-props');
        const title=el('label','s3-sticker-field','名称');
        const name=el('input');
        name.type='text';name.value=item.name;name.dataset.f='sticker-rename';name.disabled=!!general;
        name.setAttribute('aria-label','贴纸名称');
        const rename=()=>{
          const value=name.value.trim();
          if (!nameValid(value)) {
            name.value=item.name;ctx.toast('名称需为 1 至 64 个字符，不能含路径符号、控制字符或格式字符。');return;
          }
          if (value!==item.name) change(item,{name:value},'重命名贴纸',name.dataset.f);
        };
        name.onchange=rename;
        name.onkeydown=e=>{
          if (e.key==='Enter') {e.preventDefault();rename();}
          if (e.key==='Escape') {e.stopPropagation();name.value=item.name;}
        };
        title.append(name);props.append(title);
        field(props,item,'x','位置 X (%)',{min:-50,max:150,step:.1,factor:100,history:label.move});
        field(props,item,'y','位置 Y (%)',{min:-50,max:150,step:.1,factor:100,history:label.move});
        field(props,item,'scale','缩放 (%)',{min:2,max:200,step:.1,factor:100,initial:.25,history:label.scale});
        field(props,item,'rotation','旋转 (°)',{min:-180,max:180,step:.1,initial:0,history:label.rotate});
        field(props,item,'opacity','不透明度 (%)',{min:0,max:100,initial:100,history:'调整贴纸不透明度'});
        if (item.opacity===0) props.append(note('当前完全透明，仍会保留为 PSD 图层。'));
        const actions=group(),at=items.indexOf(item);
        actions.append(btn('sticker-up','上移',()=>order(item,1),undefined,!!general||at===items.length-1),
          btn('sticker-down','下移',()=>order(item,-1),undefined,!!general||at===0),
          btn('sticker-center','居中',()=>change(item,{x:.5,y:.5},'居中贴纸'),undefined,!!general),
          btn('sticker-delete','删除',()=>remove(item),undefined,!!general));
        if (!thumb(item)) {
          props.append(note('工程贴纸副本不可用。可重新选择透明 PNG 或删除该图层。',true));
          actions.append(btn('sticker-replace','重新选择贴纸…',()=>ctx.open(item.id),undefined,!!general));
        }
        props.append(actions);host.append(props);
      }
      if (items.length) host.append(note('贴纸位于照片和局部调整之上、水印之下，不会同步到其他照片。'));
    }

    function pixels(src) {
      if (!images.has(src)) {
        const sample={};images.set(src,sample);
        const img=new Image();img.src=src;
        img.decode().then(()=>{
          if (closed) return;
          const w=img.naturalWidth,h=img.naturalHeight, canvas=document.createElement('canvas');
          canvas.width=w;canvas.height=h;
          const g=canvas.getContext('2d');
          g.drawImage(img,0,0);
          sample.data=g.getImageData(0,0,w,h).data;sample.w=w;sample.h=h;
        }).catch(()=>{});
      }
      return images.get(src);
    }
    function hit(bounds,x,y) {
      for (const item of items.slice().reverse()) {
        if (!item.visible||item.opacity===0) continue;
        const g=geometry(bounds.width,bounds.height,item),[u,v]=localPoint(g,x,y);
        const a=u/g.w+.5,b=v/g.h+.5;
        if (!(a>=0&&a<1&&b>=0&&b<1)) continue;
        const src=thumb(item);
        if (!src) return item;
        const p=pixels(src);
        if (p.data?.[(Math.floor(b*p.h)*p.w+Math.floor(a*p.w))*4+3]>25) return item;
      }
      return null;
    }
    function update(g,e) {
      const item=g.start,bounds=g.bounds;
      g.lastX=e.clientX;g.lastY=e.clientY;
      let dx=e.clientX-g.x,dy=e.clientY-g.y;
      if (!g.moved&&Math.hypot(dx,dy)<2) return;
      if (!g.moved) {g.moved=true;void renderUnderlay(g);}
      const next={...item};
      if (g.type==='move') {
        if (e.shiftKey) {
          if (Math.abs(dx)>=Math.abs(dy)) dy=0;else dx=0;
        }
        g.snapX=!e.metaKey&&Math.abs((item.x-.5)*bounds.width+dx)<=6;
        g.snapY=!e.metaKey&&Math.abs((item.y-.5)*bounds.height+dy)<=6;
        next.x=g.snapX ? .5 : round(clamp(item.x+dx/bounds.width,-.5,1.5),1000000);
        next.y=g.snapY ? .5 : round(clamp(item.y+dy/bounds.height,-.5,1.5),1000000);
      } else {
        const x=e.clientX-g.cx,y=e.clientY-g.cy;
        if (g.type==='scale') next.scale=round(clamp(item.scale*Math.hypot(x,y)/g.distance,.02,2),1000000);
        else {
          let rotation=normAngle(item.rotation+(Math.atan2(y,x)-g.angle)*180/Math.PI);
          const snap=Math.round(rotation/(e.shiftKey?15:90))*(e.shiftKey?15:90);
          if (e.shiftKey||(!e.metaKey&&Math.abs(snap-rotation)<=3)) rotation=snap;
          next.rotation=round(rotation,10);
        }
      }
      g.draft=next;draw();
    }
    async function renderUnderlay(g) {
      try {
        const src=await ctx.previewWithout(g.start.id,()=>gesture===g&&ready());
        if (gesture!==g||!ready()) return;
        underlay.src=src;await underlay.decode();
        if (gesture!==g||!ready()) return;
        g.underlay=true;underlay.hidden=false;draw();
      } catch { /* The original native frame remains available until pointerup. */ }
    }
    function finish(keep,e,notice=false) {
      const g=gesture;
      if (!g) return;
      if (keep&&ready()&&sameBox(g.bounds,display())) update(g,e);
      else keep=false;
      gesture=null;
      if (focus.hasPointerCapture(g.id)) focus.releasePointerCapture(g.id);
      underlay.hidden=true;underlay.removeAttribute('src');
      if (keep&&g.draft) change(g.start,g.draft,label[g.type]);
      else if (notice&&g.moved) ctx.toast('拖动已中断，贴纸回到原位。');
      draw();
    }
    focus.onpointerdown=e=>{
      if (gesture||e.button!==0||!ready()||editBlock()) return;
      finishKeys(true);
      if (closed) return;
      const bounds=display(),type=e.target.dataset.stickerHandle||'move';
      const prior=chosen();
      const item=e.target.dataset.stickerHandle?prior:hit(bounds,e.clientX-bounds.left,e.clientY-bounds.top);
      if (item?.id!==prior?.id) select(item?.id??null);
      focus.focus({preventScroll:true});
      if (!item||!thumb(item)||!item.visible) return;
      const cx=bounds.left+item.x*bounds.width,cy=bounds.top+item.y*bounds.height;
      const x=e.clientX,y=e.clientY;
      gesture={id:e.pointerId,type,bounds,start:item,x,y,cx,cy,angle:Math.atan2(y-cy,x-cx),
        distance:Math.max(1,Math.hypot(x-cx,y-cy))};
      e.preventDefault();
      try {focus.setPointerCapture(e.pointerId);} catch {}
    };
    focus.onpointermove=e=>{
      if (gesture?.id!==e.pointerId) return;
      if (!ready()||!sameBox(gesture.bounds,display())) {finish(false,null,true);return;}
      update(gesture,e);
    };
    focus.onpointerup=e=>{if (gesture?.id===e.pointerId) finish(true,e);};
    focus.onpointercancel=focus.onlostpointercapture=e=>{if (gesture?.id===e.pointerId) finish(false,null,true);};

    function finishKeys(save,restoreFocus=true) {
      clearTimeout(keyTimer);
      const work=keyEdit;keyEdit=null;
      if (save&&work) change(work.start,work.draft,label[work.type],restoreFocus?'sticker-canvas':undefined);
      draw();
    }
    function keyboard(e) {
      if (!shown()||document.querySelector('dialog[open]')) return;
      const mod=e.metaKey||e.ctrlKey;
      if (gesture&&mod&&['z','y'].includes(e.key.toLowerCase())) {
        e.preventDefault();e.stopImmediatePropagation();return;
      }
      if (e.key==='Escape'&&gesture) {
        e.preventDefault();e.stopImmediatePropagation();finish(false);return;
      }
      if (e.target!==focus) return;
      const item=chosen(),type=motionKeys[e.key];
      if (mod) {
        if (keyEdit&&['z','y'].includes(e.key.toLowerCase())) finishKeys(false);
        return;
      }
      if (e.key==='Escape') {
        e.preventDefault();e.stopImmediatePropagation();
        if (keyEdit) finishKeys(false);else select(null);
      } else if (e.key==='Tab'&&item) {
        const visible=items.filter(row=>row.visible).reverse(),next=visible[visible.indexOf(item)+(e.shiftKey?-1:1)];
        if (!next) return;
        e.preventDefault();e.stopImmediatePropagation();
        ctx.selection.id=next.id;
        finishKeys(true);if (!closed) select(next.id);
      } else if (item&&!editBlock()&&(type||['Delete','Backspace'].includes(e.key))) {
        e.preventDefault();e.stopImmediatePropagation();
        if (!type) {finishKeys(false);remove(item);return;}
        if (!item.visible||!thumb(item)||gesture) return;
        if (keyEdit&&keyEdit.type!==type) finishKeys(true);
        if (closed) {
          ctx.repeatKey({key:e.key,shiftKey:e.shiftKey});return;
        }
        const d={...(keyEdit?.draft||item)},k=e.key;
        if (type==='move') {
          const field=k==='ArrowLeft'||k==='ArrowRight'?'x':'y';
          d[field]=round(clamp(d[field]+(['ArrowLeft','ArrowUp'].includes(k)?-1:1)*(e.shiftKey ? .01 : .001),-.5,1.5),1000000);
        } else if (type==='scale') d.scale=round(clamp(d.scale+(k==='-'?-1:1)*(e.shiftKey ? .1 : .01),.02,2),1000000);
        else d.rotation=round(normAngle(d.rotation+(k==='['?-1:1)*(e.shiftKey?15:1)),10);
        keyEdit={type,start:item,draft:d};
        if (!announced||performance.now()-announced>=500) {ctx.toast(item.name+' · '+statement(d));announced=performance.now();}
        clearTimeout(keyTimer);keyTimer=setTimeout(()=>finishKeys(true),1000);
        draw();
      }
    }
    focus.onblur=()=>{finish(false,null,true);finishKeys(!document.querySelector('dialog[open]'),false);};
    focus.dataset.f='sticker-canvas';
    const blur=()=>{finish(false,null,true);finishKeys(false);};
    function sync() {
      if (!shown()) {finish(false);finishKeys(false);}
      else if (gesture&&(!ready()||!sameBox(gesture.bounds,display()))) finish(false,null,true);
      draw();
    }
    window.addEventListener('blur',blur);
    document.addEventListener('keydown',keyboard,true);
    const resize=new ResizeObserver(sync);resize.observe(ctx.after);
    const frame=new MutationObserver(sync);
    frame.observe(ctx.after,{attributes:true,attributeFilter:['data-id','width','height']});
    frame.observe(ctx.after.parentElement,{attributes:true,attributeFilter:['style','class']});
    for (const item of items) {const src=thumb(item);if (src) pixels(src);}
    return {
      render,sync,
      destroy(){
        closed=true;panel=null;
        finish(false);finishKeys(false);
        resize.disconnect();frame.disconnect();root.remove();
        window.removeEventListener('blur',blur);document.removeEventListener('keydown',keyboard,true);
      },
    };
  }
  window.StickersUI=Object.freeze({MAX,list,withList,asset,receiptID,newItem,create});
})();
