/* 工程水印参数表单。预览和成片由原生绘制。 */
'use strict';
(() => {
  const fonts = ['Helvetica', 'Helvetica-Bold', 'Times-Roman', 'Courier'];
  const positions = Object.entries({tl:'左上',tc:'上中',tr:'右上',ml:'左中',mc:'居中',mr:'右中',bl:'左下',bc:'下中',br:'右下',custom:'自定义'});
  function mount(ctx) {
    const {panel, html, setHTML, saved, change, importImage, missing, broken} = ctx;
    const defaults = {opacity:60,position:'br',margin:.03,rotation:0,tile:false};
    const variants = {
      text:{text:'',font:'Helvetica',size:.05,color:'#FFFFFF'},
      image:{scale:.2},
    };
    let kind = saved?.kind || '';
    const draft = {...defaults,...saved};
    if (kind) Object.assign(variants[kind], Object.fromEntries(
      [...Object.keys(variants[kind]),'assetId','sha256','name'].filter(k => k in draft).map(k => [k,draft[k]])));
    let acquiring = false;

    const text = (key,label,value,type='text') => html`<label class="wm-field"><span>${label}</span><input data-wm="${key}" type="${type}" value="${value}"></label>`;
    const select = (key,label,value,options) => html`<label class="wm-field"><span>${label}</span><select data-wm="${key}">${options.map(([id,name]) =>
      html`<option value="${id}" ${value===id?'selected':''}>${name}</option>`)}</select></label>`;
    const number = (key,label,value,min,max,step) => html`<label class="wm-field"><span>${label}</span><input data-wm="${key}" type="number" value="${value}" min="${min}" max="${max}" step="${step}" required></label>`;

    function render() {
      const t=variants.text, im=variants.image;
      const absent = im.assetId && missing(im.assetId);
      setHTML(panel,html`<h2>导出水印</h2><p class="tiny">用于本工程的新导出任务，画面由原生更新。</p>
        <fieldset class="wm-fields" ${broken?'disabled':''}>
          ${select('kind','水印类型',kind,[['','关闭'],['text','文字水印'],['image','图片水印']])}
          ${kind==='text'?html`${text('text','水印文字',t.text)}${select('font','字体',t.font,fonts.map(f=>[f,f]))}
            ${number('size','字号占短边的比例',t.size,.01,.5,.01)}${text('color','颜色',t.color,'color')}`:''}
          ${kind==='image'?html`<p class="tiny">${im.name || '选择本地 PNG 或 JPEG。'}</p>
            ${absent?html`<p class="notice warn">水印原件缺失，请重新定位。</p>`:''}
            <div class="row"><button type="button" data-wm-pick>选择水印图片…</button>
              ${im.assetId?html`<button type="button" data-wm-pick="relink">重新定位…</button>`:''}</div>
            ${number('scale','水印宽度比例',im.scale,.01,1,.01)}`:''}
          ${kind?html`${number('opacity','透明度 (%)',draft.opacity,0,100,1)}
            ${select('position','位置',draft.position,positions)}
            ${draft.position==='custom'?html`${number('x','中心 X',draft.x??.5,0,1,.01)}${number('y','中心 Y',draft.y??.5,0,1,.01)}`:''}
            ${number('margin','边距占短边的比例',draft.margin,0,.4,.01)}
            ${number('rotation','顺时针旋转 (°)',draft.rotation,-180,180,1)}
            <label><input type="checkbox" data-wm="tile" ${draft.tile?'checked':''}> 平铺</label>`:''}
          <p data-wm-note class="tiny" role="status"></p>
        </fieldset>`);
      panel.querySelectorAll('[data-wm]').forEach(input=>{
        input.addEventListener(input.tagName==='SELECT'?'change':'input',()=>{
          const key = input.dataset.wm;
          if(key==='kind') { kind=input.value;render();publish();panel.querySelector('[data-wm="kind"]').focus();return; }
          const target = Object.hasOwn(variants[kind],key)?variants[kind]:draft;
          target[key]=input.type==='checkbox'?input.checked:input.type==='number'?input.valueAsNumber:input.value;
          if(key==='position') { render();panel.querySelector('[data-wm="position"]').focus(); }
          publish();
        });
      });
      panel.querySelectorAll('[data-wm-pick]').forEach(button=>button.onclick=async()=>{
        if(acquiring)return;
        acquiring=true;
        try {
          const ref=button.dataset.wmPick==='relink'?{id:im.assetId,sha256:im.sha256}:null;
          const asset=await importImage(ref);
          if(!asset||!button.isConnected)return;
          Object.assign(im,{assetId:asset.id,sha256:asset.sha256,name:asset.name});
          render();publish();
        } catch(e) { if(button.isConnected)panel.querySelector('[data-wm-note]').textContent=e.message; }
        finally { acquiring=false; }
      });
    }
    function publish() {
      if(!kind) { change(null,'');return; }
      const invalid = Array.from(panel.querySelectorAll('input[type="number"]')).find(el=>!el.validity.valid);
      const t = variants.text.text;
      const privateText=/^(?:[\/\\]|~\/|file:|data:|blob:|[a-z]:[\/\\])|:\/\/|[\s"'=:：‘’“”[（(「【](?:file:|(?:[a-z]:|~)?[\/\\]+)[^\s\/\\]/i.test(t.trim());
      const error = invalid ? '请将数值调到允许的范围。'
        : kind==='text' && (!t.trim() || Array.from(t).length>128 || /[\p{Cc}\p{Zl}\p{Zp}]/u.test(t)) ? '请输入 1–128 个字的单行水印文字。'
        : kind==='text' && privateText ? '工程水印文字不能包含本机路径或链接。'
        : kind==='image' && !variants.image.assetId ? '请先选择水印图片。' : '';
      panel.querySelector('[data-wm-note]').textContent=error;
      const {opacity,position,margin,rotation,tile} = draft;
      const placement = position==='custom'?{x:draft.x??.5,y:draft.y??.5}:{};
      change(error?null:{kind,...variants[kind],opacity,position,margin,rotation,tile,...placement},error);
    }
    render();
  }
  window.WatermarkUI=Object.freeze({mount});
})();
