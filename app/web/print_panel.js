/* 印刷预览只显示本机服务返回的整页代理。 */
'use strict';
window.PrintUI = ({call, html, setHTML, clone, clean, listErrors, modal, busy, stage, image, hint, get, save}) => {
  const papers = {
    a3:['A3',297,420], a4:['A4',210,297], a5:['A5',148,210],
    '4x6':['4 × 6 英寸',101.6,152.4], '5x7':['5 × 7 英寸',127,177.8],
    '8x10':['8 × 10 英寸',203.2,254], letter:['Letter',215.9,279.4], custom:['自定义'],
  };
  const profiles = {srgb:'sRGB',displayP3:'Display P3',adobeRGB:'Adobe RGB',genericCMYK:'通用 CMYK（系统 ICC）'};
  const sides = {top:'上',right:'右',bottom:'下',left:'左'};
  const defaults = {paper:'a4',orientation:'portrait',dpi:300,margins:{top:10,right:10,bottom:10,left:10},scale:'fit',bleed:0,cropMarks:false,icc:'srgb'};
  let panel, form, lastKey, timer, running = false, queued, version = 0, exporting = false;
  let exportInfo = '';
  const high = p => !!(p.meta?.highPrecision || p.meta?.bitDepth > 8);
  const option = (key, label) => html`<option value="${key}">${label}</option>`;
  const num = (name, label, min, max, step='any') => html`<label>${label}<input name="${name}" type="number" min="${min}" max="${max}" step="${step}" required></label>`;
  const select = (name, label, options) => html`<label>${label}<select name="${name}">${Object.entries(options).map(([k,v]) => option(k,v))}</select></label>`;
  const clearImage = () => { image.hidden = true; image.removeAttribute('src'); };
  const setPreview = (message, warn=false) => { hint.textContent=message; hint.classList.toggle('warn',warn); };

  function geometry(formData) {
    const f = formData.elements;
    const n = k => f[k].valueAsNumber;
    const within = (x,a,b) => Number.isFinite(x) && x >= a && x <= b;
    const paper = f.paper.value, custom = paper === 'custom', unit = f.unit.value;
    let [,w,h] = papers[paper];
    if (custom) {
      const factor = unit === 'inch' ? 25.4 : 1;
      w = n('width') * factor; h = n('height') * factor;
      if (!within(w,10,1000) || !within(h,10,1000)) throw Error('自定义纸张每边须为 10 至 1000 毫米（或等值英寸）。');
    }
    const orientation = f.orientation.value, tall = orientation === 'portrait';
    const [pw,ph] = tall ? [Math.min(w,h),Math.max(w,h)] : [Math.max(w,h),Math.min(w,h)];
    const margins = Object.fromEntries(Object.keys(sides).map(k => [k,n(f.uniform.checked ? 'margin' : k)]));
    if (Object.values(margins).some(x => !within(x,0,500)) || pw - margins.left - margins.right < 1 || ph - margins.top - margins.bottom < 1)
      throw Error('边距须为 0 至 500 毫米，且版面宽、高各至少留 1 毫米。');
    const dpi = n('dpi'), bleed = n('bleed');
    if (!Number.isInteger(dpi) || !within(dpi,72,600)) throw Error('目标 DPI 须为 72 至 600 的整数。');
    if (!within(bleed,0,20)) throw Error('出血须为 0 至 20 毫米。');
    return {paper,...(custom?{unit,width:n('width'),height:n('height')}:{}),orientation,dpi,margins,
      scale:f.scale.value,bleed,cropMarks:f.cropMarks.checked,icc:f.icc.value};
  }

  function pageNotices(p, settings, page, needs8BitConfirmation) {
    const notes = listErrors(page?.warnings);
    if (page?.lowDPI && Number.isFinite(page.effectiveDPI))
      notes.unshift(`有效分辨率 ${Math.round(page.effectiveDPI)} DPI，低于目标 ${settings.dpi} DPI。`);
    const unfilled = Object.keys(sides).filter(k => settings.scale === 'fit' || settings.margins[k] > 0);
    if (settings.bleed && unfilled.length) notes.push(`出血未铺满：${unfilled.map(k => sides[k]).join('、')}边留白。`);
    if (p.meta?.format === 'psd') notes.push('只输出可见图层的合成画面，PSD 原图层不写入 PDF。');
    if (high(p) || needs8BitConfirmation === true) notes.push('此原片导出 PDF 时会降为 8 位，须当次确认。');
    return [...new Set(notes)];
  }

  function runPreview() {
    if (!queued || running) return;
    const job = queued;
    queued = null;
    running = true;
    const current = () => panel && version === job.version;
    Promise.resolve().then(() => call('printPreview', job.data)).then(async res => {
      if (!current()) return;
      if (typeof res?.src !== 'string' || !res.src.startsWith('data:image/png;base64,')
        || res.src.length > 23_000_000 || !Number.isInteger(res.width) || !Number.isInteger(res.height) || Math.min(res.width,res.height) < 1
        || Math.max(res.width,res.height) > 1600) throw Error('未收到有效的整页预览。');
      const decoded = new Image();
      decoded.src = res.src;
      await decoded.decode();
      if (!current()) return;
      image.src = res.src;
      image.hidden = false;
      const notes = pageNotices(job.photo,job.data.printSettings,res.page,res.needs8BitConfirmation);
      setPreview(notes.length ? notes.join(' ') : '印刷预览 · sRGB 显示代理', !!notes.length);
    }).catch(e => {
      if (!current()) return;
      clearImage();
      setPreview('印刷预览失败：'+clean(e?.message || e,300),true);
    }).finally(() => {
      running = false;
      runPreview();
    });
  }

  function update(force=false) {
    if (!form) return;
    const {photo, rows, watermark, gen, blocked, item} = get();
    const f = form.elements;
    form.querySelector('[data-custom-size]').hidden = f.paper.value !== 'custom';
    form.querySelector('[data-margin-single]').hidden = !f.uniform.checked;
    form.querySelector('[data-margin-sides]').hidden = f.uniform.checked;
    let settings, error = '';
    try { settings = geometry(form); } catch (e) { error = e.message; }
    form.querySelector('[data-layout-error]').textContent = error;
    const pages = form.querySelector('[data-page-list]');
    const names = rows.map(r=>r.photo.name);
    const labelKey = JSON.stringify(names);
    if (pages.dataset.names !== labelKey) {
      pages.dataset.names = labelKey;
      setHTML(pages,names.length ? names.map(name=>html`<li>${name}</li>`) : html`<li class="print-no-pages">在胶片条选择照片。</li>`);
    }
    const issue = blocked || (rows.length > 50 ? '每份 PDF 最多 50 页，请减少勾选。'
      : rows.find(r => r.issue)?.issue || '');
    form.querySelector('[data-print-issue]').textContent = issue;
    const scopeNotes = [
      rows.some(r=>r.photo.meta?.format==='psd') && 'PSD 原图层不会写入 PDF。',
      rows.some(r=>high(r.photo)) && '高位深原片将转为 8 位，保存前须确认。',
    ].filter(Boolean);
    form.querySelector('[data-print-scope]').textContent=scopeNotes.join(' ');
    form.querySelector('[data-print-export]').disabled = exporting || !!(error || issue) || !rows.length;
    form.querySelector('[data-print-retry]').disabled = !!(error || blocked) || !photo || photo.missing || photo.pending;
    form.querySelector('[data-print-result]').textContent = exportInfo;
    const data = settings && photo && !photo.missing && !photo.pending
      ? clone({item:item(photo),printSettings:settings,watermark}) : null;
    const key = JSON.stringify([gen,data,error,blocked,photo?.id,photo?.missing,photo?.pending]);
    if (!force && key === lastKey) return;
    lastKey = key;
    version++;
    clearTimeout(timer);
    queued = null;
    clearImage();
    if (error || blocked || !data) {
      setPreview(error || blocked || (photo?.missing ? '原件缺失，请重新定位后再预览。'
        : photo?.pending ? '正在载入原件…' : '选择一张照片预览印刷版面。'), !!(error || blocked || photo?.missing));
      return;
    }
    setPreview('印刷预览更新中…');
    const job = {photo, data, version};
    timer = setTimeout(() => { queued=job; runPreview(); },150);
  }

  function askExport() {
    if (exporting) return;
    const ctx = get();
    if (ctx.blocked || !ctx.rows.length || ctx.rows.length > 50 || ctx.rows.some(r => r.issue)) return;
    let settings;
    try { settings = geometry(form); } catch { return; }
    const {rows, item, watermark, gen} = ctx;
    const data = clone({items:rows.map(r => item(r.photo)),printSettings:settings,watermark});
    const affected = rows.flatMap((r,i) => high(r.photo) ? [`第 ${i+1} 页 · ${r.photo.name}`] : []);
    async function submit() {
      if (exporting || gen !== get().gen) return;
      exporting = true;
      exportInfo = '';
      update();
      try {
        const r = await busy('正在生成印刷 PDF…',() => call('exportPDF',data));
        const errors = listErrors(r?.errors);
        exportInfo = r?.cancelled ? '已取消 PDF 导出。' : errors.length ? errors.join('\n')
          : r?.files?.length === 1 && typeof r.files[0] === 'string' && r.files[0]
            ? `已保存 ${rows.length} 页 PDF\n${r.files[0]}` : 'PDF 导出失败：未收到保存路径。';
      } catch (e) { exportInfo='PDF 导出失败：'+clean(e?.message || e,300); }
      finally { exporting=false; update(); }
    }
    if (!affected.length) { void submit(); return; }
    modal({
      title:'确认本次 PDF 转为 8 位',
      body:html`<p>以下原片会转为 8 位。目标色彩空间为 ${profiles[settings.icc]}。</p><ul>${affected.map(s=>html`<li>${s}</li>`)}</ul>`,
      ok:'确认转为 8 位并导出', onOk:()=>() => { data.confirm8bit=true; return submit(); },
      onOpen:d=>{ d.querySelector('[data-close]')?.focus(); },
    });
  }

  return {
    mount(el, saved) {
      if (panel === el && form?.isConnected) { update(); return; }
      panel = el;
      const settings = {...defaults,...saved,margins:{...defaults.margins,...saved?.margins}};
      setHTML(el,html`<h2>印刷工作台</h2><p class="lead">预览当前照片。按下方页序保存单份 PDF。</p>
        <form class="print-form" novalidate>
          ${select('paper','纸型',Object.fromEntries(Object.entries(papers).map(([key,[label]])=>[key,label])))}
          <div class="work-grid" data-custom-size hidden>${select('unit','单位',{mm:'毫米',inch:'英寸'})}${num('width','宽',0,1000)}${num('height','高',0,1000)}</div>
          <div class="work-grid">${select('orientation','方向',{portrait:'纵向',landscape:'横向'})}${num('dpi','目标 DPI',72,600,1)}</div>
          <label class="work-check"><input type="checkbox" name="uniform">统一四边距</label>
          <div data-margin-single>${num('margin','边距（毫米）',0,500)}</div>
          <div class="work-grid" data-margin-sides hidden>${Object.entries(sides).map(([k,t])=>num(k,t+'边距（毫米）',0,500))}</div>
          <div class="work-grid">${select('scale','缩放',{fit:'完整显示',fill:'填满并裁切'})}${num('bleed','出血（毫米）',0,20)}</div>
          <label class="work-check"><input type="checkbox" name="cropMarks">裁切标记</label>
          ${select('icc','目标色彩空间',profiles)}
          <p class="work-warning" role="status" data-layout-error></p>
          <button type="button" class="small" data-print-retry>刷新印刷预览</button>
          <h3>PDF 页序</h3><ol class="print-pages" data-page-list></ol><p class="muted" data-print-scope></p><p class="work-warning" role="status" data-print-issue></p>
          <button type="button" class="main wide" data-print-export>保存 PDF…</button>
          <p class="print-result" role="status" data-print-result></p>
        </form>`);
      form = el.querySelector('form');
      const f = form.elements;
      for (const k of ['paper','orientation','dpi','scale','bleed','icc']) f[k].value=settings[k];
      f.unit.value=settings.unit || 'mm'; f.width.value=settings.width ?? 210; f.height.value=settings.height ?? 297;
      f.cropMarks.checked=settings.cropMarks;
      f.margin.value=settings.margins.top;
      f.uniform.checked=Object.values(settings.margins).every(x=>x===settings.margins.top);
      for (const k of Object.keys(sides)) f[k].value=settings.margins[k];
      form.addEventListener('submit',e=>e.preventDefault());
      form.addEventListener('input',e=>{
        if (e.target === f.uniform && !f.uniform.checked)
          for (const k of Object.keys(sides)) f[k].value=f.margin.value;
        if (f.uniform.checked && (e.target === f.uniform || e.target === f.margin))
          for (const k of Object.keys(sides)) f[k].value=f.margin.value;
        try { save(geometry(form)); } catch { /* 留下输入和校验提示，保留上次合法设置。 */ }
        update();
      });
      form.querySelector('[data-print-retry]').onclick=()=>update(true);
      form.querySelector('[data-print-export]').onclick=askExport;
      stage.hidden=false;
      update();
    },
    update,
    leave() {
      if (!panel) return;
      panel=null;form=null;lastKey=null;queued=null;version++;exportInfo='';
      clearTimeout(timer);clearImage();stage.hidden=true;setPreview('');
    },
  };
};
