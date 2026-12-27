/* 影简 0.5.0 · 照片来源与导出格式的纯逻辑（无界面、无文件读写、无联网）。
 * 把原生返回的 format / bitDepth / colorSpace / decode 整理成可显示的口径，
 * 并给出导出时的位深降低、色域收窄、RAW 预览等必须告知用户的提示。
 * 字段名对应 Wren 的统一契约；原生缺字段时一律按“未知”处理，绝不猜成更好的结果。 */
'use strict';
(() => {
  const CTRL = /[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]/g;
  const clean = (s, max = 160) => String(s ?? '').replace(CTRL, '').replace(/\s+/g, ' ').trim().slice(0, max);

  const FORMAT_ALIAS = {
    jpeg: 'jpeg', jpg: 'jpeg', png: 'png', heic: 'heic', heif: 'heic', hif: 'heic',
    tiff: 'tiff', tif: 'tiff', raw: 'raw', psd: 'psd',
    dng: 'raw', cr2: 'raw', cr3: 'raw', nef: 'raw', arw: 'raw', raf: 'raw', orf: 'raw', rw2: 'raw', pef: 'raw', srw: 'raw',
  };
  const FORMAT_LABEL = { jpeg: 'JPEG', png: 'PNG', heic: 'HEIC', tiff: 'TIFF', raw: 'RAW', psd: 'PSD' };

  const SPACES = [
    { key: 'srgb', label: 'sRGB', rank: 1, test: /^s?rgb|iec61966/i },
    { key: 'displayP3', label: 'Display P3', rank: 2, test: /p3/i },
    { key: 'adobeRGB', label: 'Adobe RGB', rank: 2, test: /adobe/i },
    { key: 'rec2020', label: 'Rec.2020', rank: 3, test: /2020|2100/i },
    { key: 'prophoto', label: 'ProPhoto RGB', rank: 3, test: /prophoto|romm/i },
    { key: 'gray', label: '灰度', rank: 1, test: /gray|grey|灰/i },
  ];
  const spaceOf = name => SPACES.find(s => s.test.test(String(name || ''))) || null;

  const DECODE_ALIAS = {
    'raw-decoded': 'decoded', decoded: 'decoded', native: 'native', 'native-decode': 'native',
    'raw-embedded-preview': 'preview', 'embedded-preview': 'preview', preview: 'preview', 'preview-only': 'preview',
    unsupported: 'unsupported', failed: 'failed',
  };

  /* 解码状态：native=普通格式由系统解码；decoded=RAW 真解码；preview=只取了内嵌预览；
     unknown=原生没说，一律按预览处理。 */
  function decodeOf(raw, format) {
    const d = raw && typeof raw === 'object' ? raw : { kind: raw };
    let kind = DECODE_ALIAS[String(d.kind || '').toLowerCase()] || '';
    if (format === 'raw') {
      if (kind === 'native') kind = '';
      if (!kind) kind = 'unknown';
    } else if (!kind || kind === 'preview') kind = 'native';
    return { kind, note: clean(d.note || d.message, 200) };
  }

  /* 把原生返回的一张照片整理成 meta；缺字段不报错，也不编造。 */
  function meta(ph) {
    const o = ph || {};
    const name = clean(o.name, 200);
    const ext = (/\.([a-z0-9]+)$/i.exec(name) || [])[1] || '';
    const declared = FORMAT_ALIAS[String(o.format ?? o.sourceFormat ?? '').toLowerCase()] || '';
    const format = declared || FORMAT_ALIAS[ext.toLowerCase()] || '';
    const depth = Number(o.bitDepth ?? o.sourceBitDepth);
    const bitDepth = Number.isInteger(depth) && depth >= 1 && depth <= 32 ? depth : null;
    const cs = o.colorSpace && typeof o.colorSpace === 'object' ? o.colorSpace : { name: o.colorSpace };
    const csName = clean(cs.name ?? cs.label, 80);
    const known = spaceOf(csName);
    const hasICC = cs.hasICC === true || cs.hasIcc === true;
    const space = {
      name: csName,
      label: known ? known.label : (csName || ''),
      key: known ? known.key : '',
      rank: known ? known.rank : 0,
      hasICC,
      assumed: cs.assumed === true || (!csName && !hasICC),
    };
    const decode = decodeOf(o.decode, format);
    return {
      format, formatLabel: FORMAT_LABEL[format] || '', declared: !!declared,
      bitDepth, highPrecision: o.highPrecision === true, legacyWide: o.legacyWide === true || o.precision === 'legacyWide', space, decode, size: o.width && o.height ? `${o.width} × ${o.height}` : '',
      inferred: !declared && !!format,
    };
  }

  const spaceText = m => {
    if (!m) return '';
    const s = m.space;
    if (s.assumed || !s.label) return '未标注（按 sRGB 解读）';
    return s.label + (s.hasICC ? '' : '（无 ICC 描述文件）');
  };
  const depthText = m => (m && m.bitDepth ? `${m.bitDepth} 位` : '位深未提供');

  const DECODE_TEXT = {
    native: '由系统直接解码',
    decoded: 'RAW 已由原生全尺寸显影（输出 16 位，不代表传感器位数）',
    preview: '原生未确认 RAW 已解码，不可作为成片',
    unknown: 'RAW 解码状态未知，已禁止导出',
  };
  const isRawPreview = m => !!m && m.format === 'raw' && m.decode.kind !== 'decoded';

  /* 状态条与胶片角标用的短文案。warn 表示用户容易误会的情形。 */
  function chip(m) {
    if (!m || !m.format || !m.declared) return { text: '', level: '' };
    const parts = [m.formatLabel];
    if (m.format === 'raw') parts.push(m.decode.kind === 'decoded' ? '已显影' : '未解码');
    parts.push(m.bitDepth ? m.bitDepth + ' 位' : '位深未知');
    parts.push(m.space.assumed || !m.space.label ? '色彩未标注' : m.space.label);
    const warn = isRawPreview(m) || (m.bitDepth && m.bitDepth > 8);
    return { text: parts.join(' · '), level: isRawPreview(m) ? 'warn' : (warn ? 'note' : '') };
  }
  const tag = m => {
    if (!m || !m.format || !m.declared) return '';
    if (m.format === 'jpeg' || m.format === 'png') return m.bitDepth && m.bitDepth > 8 ? m.formatLabel + ' ' + m.bitDepth : '';
    if (m.format === 'raw') return m.decode.kind === 'decoded' ? 'RAW' : 'RAW未解码';
    return m.formatLabel + (m.bitDepth && m.bitDepth > 8 ? ' ' + m.bitDepth : '');
  };

  /* 详情行：给“照片来源信息”对话框。 */
  function rows(m) {
    if (!m || !m.format) return [['来源格式', '原生未提供（旧版导入）'], ['位深', '位深未提供'], ['色彩空间', '未标注（按 sRGB 解读）']];
    const r = [
      ['来源格式', m.formatLabel + (m.inferred ? '（按扩展名推断，原生未确认）' : '')],
      ['源位深', depthText(m)],
      ['色彩空间', spaceText(m)],
    ];
    r.push(['解码方式', DECODE_TEXT[m.decode.kind] + (m.decode.note ? '。' + m.decode.note : '')]);
    r.push(['高精度链路', m.highPrecision ? '是（HEIC、TIFF、RAW 走高精度编辑与导出）' : '否（沿用常规 8 位流程）']);
    return r;
  }
  function limits(m) {
    const out = [];
    if (isRawPreview(m)) out.push({ level: 'warn', text: '原生没有确认这张 RAW 已经解码，请不要把当前画面当作 RAW 成片；建议重新导入，或换一张照片。' });
    if (m && m.highPrecision) out.push({ level: 'note', text: '界面里的画面是 8 位 sRGB 代理预览，用来判断效果；调整后的画面由原生按高精度链路重新生成，成片也由原生导出。' });
    else if (m && m.bitDepth && m.bitDepth > 8) out.push({ level: 'note', text: `原片为 ${m.bitDepth} 位。编辑预览是 8 位显示副本，仅供判断效果；JPEG 和 PNG 副本仅输出 8 位，PSD 同为 8 位。` });
    if (m && m.highPrecision) out.push({ level: 'note', text: '高精度照片目前只支持基础调整（快修、调色、滤镜、风格）。专业、人像、图层、扩图、AI 指令暂不可用，需要这些功能请改用 JPEG 或 PNG 版本。' });
    if (m && m.space.key && m.space.key !== 'srgb' && m.space.key !== 'gray') out.push({ level: 'note', text: `原片是宽色域（${m.space.label}）。导出到 sRGB 时，超出范围的颜色会被压缩。` });
    if (m && (m.space.assumed || (m.format && !m.space.label))) out.push({ level: 'note', text: '原片没有标明色彩空间，影简按 sRGB 解读；若原片本不是 sRGB，颜色会有偏差。' });
    return out;
  }

  /* ---------- 导出 ---------- */
  const KINDS = [
    { key: 'jpeg', label: 'JPEG', depth: 8, ext: 'jpg' },
    { key: 'png', label: 'PNG', depth: 8, ext: 'png' },
    { key: 'tiff16', label: 'TIFF 16 位', depth: 16, ext: 'tiff' },
    { key: 'psd', label: 'PSD', depth: 8, ext: 'psd' },
  ];
  const kindOf = k => KINDS.find(x => x.key === k) || KINDS[0];
  const ICC_TARGETS = [
    { key: 'srgb', label: 'sRGB', hint: '通用，网页和多数屏幕首选' },
    { key: 'displayP3', label: 'Display P3', hint: '苹果设备等宽色域屏幕' },
    { key: 'adobeRGB', label: 'Adobe RGB', hint: '印刷与专业流程' },
  ];
  const targetSpace = key => (SPACES.find(s => s.key === key) || SPACES[0]);

  const needs8BitConfirmation = (m, kind) => kindOf(kind).depth === 8 && !!(m?.highPrecision || m?.bitDepth > 8);

  /* 导出前按照片来源说明输出位深和色彩空间。 */
  function exportPlan(items, kind, icc) {
    const k = kindOf(kind), target = ICC_TARGETS.find(t => t.key === icc) || ICC_TARGETS[0];
    const down = [], up = [], rawPreview = [], narrow = [], untagged = [];
    for (const it of items) {
      const m = it.meta, name = clean(it.name, 60) || '未命名';
      if (needs8BitConfirmation(m, k.key)) down.push({ name, from: m.bitDepth });
      if (!m || !m.declared) continue; // 没有明确格式时，不按扩展名推断色彩或解码状态。
      if (isRawPreview(m)) rawPreview.push(name);
      if (k.depth === 16 && m.bitDepth === 8 && m.format !== 'raw') up.push(name);
      if (m.space.assumed || !m.space.label) untagged.push(name);
      const to = targetSpace(target.key);
      if (m.space.rank && (m.space.rank > to.rank || (m.space.rank === 2 && to.rank === 2 && m.space.key !== to.key))) {
        narrow.push({ name, from: m.space.label, to: to.label });
      }
    }
    const list = a => { const n = a.map(x => x.name || x); return n.slice(0, 3).join('、') + (n.length > 3 ? ` 等 ${n.length} 张` : ''); };
    const notes = [];
    if (rawPreview.length) notes.push({ level: 'warn', id: 'raw', text: `${list(rawPreview)} 是 RAW，但原生没有确认已解码。请先不要导出，重新导入后再试。` });
    if (down.length) notes.push({ level: 'warn', id: 'down', text: `${list(down)} 需要确认 8 位输出。导出 ${k.label} 只有 8 位，位深高于 8 位的原片会减少色阶层次，目标色彩空间为 ${target.label}。需要 16 位输出可改选 TIFF 16 位。` });
    if (up.length) notes.push({ level: 'info', text: `${list(up)} 原片只有 8 位。导出 16 位文件不会增加细节，只是文件更大、后续调整更稳。` });
    if (narrow.length) notes.push({ level: 'info', text: `${list(narrow)} 的色域比目标 ${narrow[0].to} 宽，超出范围的颜色会被压缩，饱和度可能略降。` });
    if (untagged.length) notes.push({ level: 'info', text: `${list(untagged)} 没有标明色彩空间，按 sRGB 解读${target.key === 'srgb' ? '' : '后再转换到 ' + target.label}。` });
    return { kind: k, icc: target, notes, needAck8: down.length > 0, blockRaw: rawPreview.length > 0, down, up, rawPreview, narrow, hasHP: items.some(i => i.meta && i.meta.highPrecision) };
  }

  function localExportIssue(kind, icc) {
    if (kind==='psd') return '含本地处理结果，暂不支持 PSD。请选 PNG 或 JPEG。';
    if (kind==='tiff16') return '本地处理结果为 8 位，暂不提供 TIFF 16 位。请选 PNG 或 JPEG。';
    if (!['png','jpeg'].includes(kind) || (icc && icc!=='srgb')) return '含本地处理结果时，仅支持 sRGB PNG 或 JPEG。';
    return '';
  }

  function psdNeedsFlatten(photo, step) {
    if (photo.meta?.format !== 'psd') return false;
    const {v,pro={}}=step;
    const numeric=['whites','blacks','vibrance','texture','clarity','sharpen','lumaNoise','chromaNoise','dehaze',
      'grain','vignette','turn','angle','tiltX','tiltY'];
    const adjusted=group=>Object.values(group||{}).some(x=>typeof x==='number'&&x!==0);
    const shapeAdjusted=({linkLR=true,eyeSize,eyeLeft,eyeRight,...rest}={})=>
      adjusted(rest) || !!(linkLR ? eyeSize : (eyeLeft || eyeRight));
    return v.some(Boolean) || numeric.some(key=>!!pro[key]) || !!(pro.flipX || pro.flipY || pro.lut)
      || (pro.crop && String(pro.crop)!=='0,0,1,1')
      || pro.curves?.some(row=>String(row)!=='0,64,128,192,255')
      || pro.hsl?.some(row=>row.some(Boolean))
      || pro.retouchLayers?.some(layer=>layer.visible!==false && layer.opacity!==0 &&
        (layer.kind==='inpaint'||(layer.blend||'normal')!=='normal'||Object.values(layer.adjust||{}).some(x=>Array.isArray(x)?x.some(Boolean):!!x)))
      || ['cutout','expand','outfit'].some(key=>pro[key]?.enabled)
      || !!pro.liquify?.strokes?.length
      || Object.values(pro.portrait?.people||{}).some(person=>person.enabled!==false &&
        (adjusted(person.skin)||adjusted(person.makeup)||shapeAdjusted(person.reshape)));
  }

  const bytes=text=>new TextEncoder().encode(text).length;
  function naming(prefix,suffix,start,digits) {
    prefix=prefix.normalize('NFC');suffix=suffix.normalize('NFC');
    if([prefix,suffix].some(s=>s==='.' || s.includes('..') || /[\\/:\p{Cc}\p{Cf}]/u.test(s) || bytes(s)>48)
        || prefix.startsWith('.')) {
      throw Error('文件前后缀各限 48 字节，不可含路径分隔符、冒号、控制符、单独的点或连续两点；前缀不能以点开头。');
    }
    if(start!=='' && (!/^\d+$/.test(start)||Number(start)>999999999)) throw Error('起始序号须为 0–999999999 的整数。');
    if(start!=='' && (!/^\d+$/.test(digits)||Number(digits)<1||Number(digits)>9)) throw Error('序号位数须为 1–9 的整数。');
    if(!prefix&&!suffix&&start==='')return null;
    return {prefix,suffix,...(start!==''?{start:Number(start),digits:Number(digits)}:{})};
  }

  function exportExample(name,format,rule) {
    let stem=String(name||'').normalize('NFC').replace(/(.+)\.[^.]+$/u,'$1');
    if(!stem || stem.startsWith('.'))stem='照片'+stem;
    const {prefix='',suffix=rule?'':'_edit',start,digits=3}=rule||{};
    const sequence=start==null?'':'_'+String(start).padStart(digits,'0');
    const limit=220-bytes(prefix+suffix+sequence), graphemes=Array.from(stem);
    while(bytes(graphemes.join(''))>limit)graphemes.pop();
    return prefix+(graphemes.join('')||'照片')+suffix+sequence+'.'+kindOf(format).ext;
  }

  function outputFields({naming,watermark,flattenPSD}) {
    return {...(naming?{naming}:{}),...(watermark?{watermark}:{}),...(flattenPSD===true?{flattenPSD:true}:{})};
  }

  /* 原生错误：字符串或 {code,message,name}，一律整理成一句中文。 */
  const CODE_TEXT = {
    'unsupported-format': '不支持这种文件格式',
    'unsupported-raw': '这台相机的 RAW 暂不支持',
    'raw-decode-failed': 'RAW 解码失败',
    'corrupt-file': '文件已损坏或不完整',
    'heic-decode-failed': 'HEIC 无法解码',
    'tiff-unsupported': '这种 TIFF 暂不支持（如压缩方式或位深不被支持）',
    'icc-invalid': '嵌入的色彩描述文件无法识别',
    'confirm-required': '需要先确认降低位深才能导出',
    'export-unsupported': '当前原生版本还不能导出这种格式',
  };
  function errorText(e) {
    if (e == null) return '';
    if (typeof e === 'string') return clean(e, 240);
    if (e instanceof Error) return clean(e.message, 240);
    if (typeof e === 'object') {
      const name = clean(e.name || e.file, 80), msg = clean(e.message, 200), code = String(e.code || '');
      const body = msg || CODE_TEXT[code] || clean(code, 60) || '未知原因';
      return name ? `「${name}」${body}` : body;
    }
    return clean(e, 240);
  }

  window.YJFormats = {
    meta, chip, tag, rows, limits, isRawPreview, spaceText, depthText,
    KINDS, ICC_TARGETS, kindOf, exportPlan, needs8BitConfirmation, errorText, DECODE_TEXT, psdNeedsFlatten, localExportIssue, naming, exportExample, outputFields,
    importHint: '支持 JPEG、PNG、HEIC、单页 RGB TIFF（含 16 位）、RAW 和 8 位 RGB PSD',
  };
})();
