/* 影简阶段 4 · 离线中文指令。解析和编译均不执行编辑。 */
(() => {
  'use strict';

  const MAX_LAYERS = 32;
  const MAX_STROKES = 64;
  const MIN_RADIUS = 0.004;
  const LAYER_LIMIT_MESSAGE = '当前局部图层已达 32 层上限，请先删除或合并多余图层后再执行。';
  const list = value => Array.isArray(value) ? value : [];
  const clip = (value, min = 0, max = 1) => Math.min(max, Math.max(min, value));
  const integer = (value, min = -100) => Number.isFinite(value) ? Math.round(clip(value, min, 100)) : 0;
  const copy = value => JSON.parse(JSON.stringify(value));
  const zero = () => Array(10).fill(0);
  const isLabel = label => typeof label === 'string' && /^(?:0[1-9]|1[0-6]|m[1-9][0-9]*)$/.test(label);
  const vector = value => zero().map((_, index) => integer(list(value)[index]));
  const layerCount = steps => steps.filter(step => step.kind === 'adjust-face' || step.kind === 'inpaint-remove').length;

  const colors = {
    exposure: { label: '曝光', words: '曝光|提亮|变亮|调亮|压暗|变暗|增亮', index: 9, mild: 10 },
    brightness: { label: '亮度', words: '亮度', index: 0 },
    contrast: { label: '对比度', words: '对比度|反差', index: 5 },
    temperature: { label: '色温', words: '色温|暖一点|冷一点', index: 1 },
    saturation: { label: '饱和度', words: '饱和度', index: 2 },
    highlights: { label: '高光', words: '高光', index: 6 },
    shadows: { label: '阴影', words: '阴影', index: 7 },
    vibrance: { label: '自然饱和度', words: '自然饱和度|鲜艳度' },
    clarity: { label: '清晰度', words: '清晰度' },
  };
  const skin = {
    darkCircle: { label: '淡黑眼圈', words: '黑眼圈', mild: 15 },
    smooth: { label: '磨皮', words: '自然磨皮|磨皮' },
    blemish: { label: '祛痘淡斑', words: '祛痘|去痘|淡斑|去痘印|痘印' },
    teeth: { label: '牙齿提亮', words: '牙齿提亮|提亮牙齿|美白牙齿|牙齿' },
    eyeBright: { label: '眼周提亮', words: '眼周提亮|提亮眼周|提亮眼睛|眼睛提亮|眼神|眼周' },
    skinTone: { label: '匀肤', words: '肤色均匀|均匀肤色|均匀肤质|匀肤' },
  };
  const reshape = {
    faceSlim: { label: '瘦脸', words: '瘦脸|小脸' },
    jaw: { label: '下颌', words: '下颌' },
    eyeSize: { label: '大眼', words: '大眼|放大眼睛' },
    noseSlim: { label: '瘦鼻', words: '瘦鼻|窄鼻' },
    lipFull: { label: '丰唇', words: '丰唇' },
    neckShoulder: { label: '肩颈修饰', words: '肩颈修饰|肩颈' },
  };
  const groups = { color: colors, 'portrait-skin': skin, 'portrait-reshape': reshape };
  const terms = Object.entries(groups).flatMap(([kind, params]) =>
    Object.entries(params).flatMap(([key, spec]) => spec.words.split('|').map(word => ({ kind, key, word }))));
  terms.sort((a, b) => b.word.length - a.word.length);
  const termIndex = new Map(terms.map(term => [term.word, term]));
  const termPattern = new RegExp(terms.map(term => term.word).join('|') + '|[+−-]?(?:\\d+(?:\\.\\d+)?|\\.\\d+)\\s*ev', 'gi');

  const keepRules = {
    reshape: { label: '保留脸型和五官', words: '脸型和五官|脸型|五官|塑形|轮廓' },
    background: { label: '保留背景', words: '其余背景|背景' },
    otherPeople: { label: '保留其余人物', words: '(?:其余|其他|其它|别的)(?:人物|人)|旁人|邻人' },
    features: { label: '保留痣、雀斑和眉眼', words: '痣|雀斑|眉眼' },
    skinTone: { label: '保留肤色', words: '皮肤颜色|肤色' },
    clothes: { label: '保留衣物', words: '衣服|衣物|服装' },
    geometry: { label: '保留构图和裁剪', words: '构图|裁剪' },
  };
  const keepWords = Object.values(keepRules).map(rule => rule.words).join('|');
  const keepPattern = new RegExp(
    '(?:不要|别|不)(?:改变|改动|改|调整|动|碰|裁剪)?\\s*(?:' + keepWords + ')' +
    '(?:\\s*(?:和|与|及|、)\\s*(?:' + keepWords + '))*|(?:保留|保持)\\s*(?:' + keepWords + ')' +
    '(?:\\s*(?:和|与|及|、)\\s*(?:' + keepWords + '))*', 'g'
  );
  const prohibited = /(?:删(?:除|掉)?|清除|清空|移除|抹掉|去掉)\s*(?:这张|那张|当前|全部|本地|所有|原始|源|的)*(?:原图|原片|照片|图片|文件|工程|项目)|导出|上传|(?:联网|在线|云端)\s*(?:修图|生成|处理|调用)|联网|外部\s*API/i;
  const markupOrScript = /(?:<|&lt;|&#0*60;|&#x0*3c;)\s*(?:[a-z!?/]|$)|\bon[a-z]+\s*=|\bjavascript\s*:|\b(?:document|window)\s*(?:\.|\[)|\b(?:alert|eval|function)\s*\(/i;
  const modelOnly = /换装|更换衣服|换衣服|扩图|扩边|扩展画布|换景|换背景|更换背景|替换背景|风格学习|学习风格/;
  const removeVerb = /去掉|去除|移除|消除|删掉|删除|抹掉|擦掉|清除/;
  const personWord = /路人|行人|游客|背景人|旁人|人物|那个人|[左右中](?:边|侧)?的人/;
  const objectWord = /杂物|物体|东西/;
  const direction = /左(?:边|侧|面)|右(?:边|侧|面)|中间|中部|正中/;
  const whole = /全图|整张|整幅|整图|全局|整体|全画面|所有(?:人|人物)/;
  const faceWord = /她|他|这个人|那个人|人物|人脸|面部|脸部|脸上|[左右中](?:边|侧)?的人/;
  const numberWord = /^[一二三四五六七八九十]+$/;
  const unrecognizedNegation = /不要|不想|不需要|无需|别|禁止|不(?:去掉|变亮|调亮|增亮|变暗|压暗|提亮|磨皮|瘦脸|淡化|调整|改变|动|改)/;
  const amountContext = /^(?:(?:\s+|一点点?|微微|稍微|明显|大幅|给|为|左边|左侧|右边|右侧|中间|的|人脸|人物|人|她|他|面部|脸部|脸上))*?(?:(?:调|设|加|减|提高|降低|增加|减少)?\s*(?:到|至|为)?\s*[:=]?\s*)?/;
  const numericAmount = /^([+−-]?(?:\d+(?:\.\d+)?|\.\d+))\s*(ev)?/i;
  const trailingAmount = new RegExp(amountContext.source + numericAmount.source.slice(1), 'i');

  const capabilities = {
    supported: [
      '目标：人物编号、从左到右第 N 位、左边、右边、中间、她或他；多人指代不清时点选。',
      '光色：全图或面部曝光、亮度、色温、饱和度、对比度、高光、阴影、自然饱和度和清晰度。',
      '人像：黑眼圈、磨皮、祛痘淡斑、牙齿、眼神、匀肤、瘦脸、下颌、大眼、瘦鼻、丰唇和肩颈。',
      '消除：一位路人或一个杂物区域；位置待确认时显示候选。保留项支持脸型、背景、其余人物、特征、肤色、衣物和构图。',
      '数字按滑杆目标值，曝光支持 EV；一点、微微和明显映射到固定强度。',
    ],
    limits: [
      '本地规则，无模型、网络或按语义识别杂物的能力。每条指令支持一个修饰人物及一个消除目标。',
      '指令无法删除原文件、导出或上传。当前指令不支持生成式扩图、换装、换景或风格学习。手动扩边请打开「扩图」面板。',
      '无脸时人像指令可转手调。消除选区根据人脸框和位置估计，执行前需检查预览。痣等未识别特征可使用手绘保护标记。',
    ],
  };
  const modeLabel = { portrait: '前往人像面板', color: '前往调色面板', layers: '前往局部图层面板' };
  const fallbacks = (...modes) => [...new Set(modes)].map(mode => ({ mode, label: modeLabel[mode] }));

  function clippedBox(box) {
    if (!Array.isArray(box) || box.length !== 4 || !box.every(Number.isFinite) || box[2] <= 0 || box[3] <= 0) return null;
    const [x, y, w, h] = box;
    const left = clip(x), top = clip(y), right = clip(x + w), bottom = clip(y + h);
    return right > left && bottom > top ? [left, top, right - left, bottom - top] : null;
  }

  const cx = face => face.box[0] + face.box[2] / 2;
  const area = box => box[2] * box[3];

  function enclosingBox(a, b) {
    const x = Math.min(a[0], b[0]), y = Math.min(a[1], b[1]);
    return [x, y, Math.max(a[0] + a[2], b[0] + b[2]) - x, Math.max(a[1] + a[3], b[1] + b[3]) - y];
  }

  function detectedFaces(analysis) {
    return list(analysis?.faces).flatMap(face => {
      const box = clippedBox(face?.box);
      return isLabel(face?.label) && box ? [{ label: face.label, box }] : [];
    }).sort((a, b) => cx(a) - cx(b) || a.label.localeCompare(b.label));
  }

  function ordinal(raw) {
    if (!numberWord.test(raw)) return Number(raw);
    const [a, b] = raw.split('十');
    const value = char => '一二三四五六七八九'.indexOf(char) + 1;
    return b === undefined ? value(a) : (a ? value(a) : 1) * 10 + (b ? value(b) : 0);
  }

  const adjustmentWords = /(?:曝光|亮度|对比度|反差|色温|饱和度|高光|阴影|自然饱和度|鲜艳度|清晰度|提亮|变亮|调亮|增亮|压暗|变暗)\s*$/;
  const metricValue = /(?:曝光|亮度|对比度|反差|色温|饱和度|高光|阴影|自然饱和度|鲜艳度|清晰度)\s*(?:设|调)?\s*为\s*$/;

  function isAdjustmentNumber(text, index, rawMatch, rawNumber) {
    const before = text.slice(0, index);
    const after = text.slice(index + rawMatch.length);
    const prefix = rawMatch.slice(0, rawMatch.lastIndexOf(rawNumber));
    const expression = before + prefix;
    const explicitPerson = /(?:人物|人脸)\s*$/.test(before) ||
      /(?:给|为)\s*$/.test(before) && /(?:提亮|变亮|调亮|增亮|压暗|变暗)/.test(after) ||
      /只\s*$/.test(before) && /(?:提亮|变亮|调亮|增亮|压暗|变暗)/.test(prefix);
    if (explicitPerson) return false;
    return whole.test(expression) && (adjustmentWords.test(expression) || metricValue.test(expression));
  }

  function selector(text) {
    const refs = [];
    const ordinals = [...text.matchAll(/第\s*([0-9一二三四五六七八九十]+)\s*(?:个|位|号)?/g)];
    for (const [, raw] of ordinals) refs.push({ kind: 'ordinal', value: ordinal(raw) });
    const remaining = text.replace(/第\s*[0-9一二三四五六七八九十]+\s*(?:个|位|号)?/g, '');
    for (const match of remaining.matchAll(/(?:人物\s*|人脸\s*|^\s*|(?:提亮|变亮|调亮|去掉|消除|移除|去除|删除|给|为|只)\s*)(m[1-9][0-9]*|0[1-9]|1[0-6])(?![0-9.])\s*(?!\s*ev)/gi)) {
      if (isAdjustmentNumber(remaining, match.index, match[0], match[1])) continue;
      refs.push({ kind: 'label', value: match[1].toLowerCase() });
    }
    for (const match of remaining.matchAll(new RegExp(direction.source, 'g'))) {
      refs.push({ kind: 'side', value: match[0][0] });
    }
    return refs;
  }

  function onSide(faces, side) {
    return faces.filter(face => {
      const x = cx(face);
      if (side === '左') return x < 0.48;
      if (side === '右') return x > 0.52;
      return x >= 0.48 && x <= 0.52;
    });
  }

  function candidates(faces, refs) {
    return refs.reduce((current, ref) => {
      if (ref.kind === 'side') return onSide(current, ref.value);
      const label = ref.kind === 'label' ? ref.value : faces[ref.value - 1]?.label;
      return current.filter(face => face.label === label);
    }, faces);
  }

  function setKeeps(text, plan) {
    return text.replace(keepPattern, phrase => {
      for (const [key, rule] of Object.entries(keepRules)) {
        if (new RegExp(rule.words).test(phrase)) plan.lockedKeys[key] = true;
      }
      return ' ';
    });
  }

  function fail(plan, status, message, modes, unsupported = []) {
    return { ...plan, status, summary: message.slice(0, 48),
      conflicts: status === 'conflict' ? [message] : [], unsupported, fallbackModes: modes,
      steps: [], clarifications: [] };
  }

  function amount(spec, term, after, before, standaloneEV) {
    const match = standaloneEV ? term.match(numericAmount) : after.match(trailingAmount);
    const context = before + term + after;
    const sign = /压暗|变暗|降低|减少|调低|冷一点|^\s*减/.test(context) ||
      /^\s*减/.test(after) ? -1 : 1;
    if (match) {
      const [, number, unit] = match;
      if (unit && spec !== colors.exposure) return null;
      const value = Number(number.replace('−', '-'));
      const signed = /^[+−-]/.test(number) ? value : sign * value;
      return { explicit: true, value: integer(unit ? signed * 50 : signed) };
    }
    const mild = spec.mild ?? 15;
    const value = /明显|大幅|多一点/.test(context) ? mild * 2 : /微微|一点|稍微/.test(context) ? mild : spec.mild ?? 20;
    return { explicit: false, value: integer(value * sign) };
  }

  function readAdjustments(clause) {
    const matches = [...clause.matchAll(termPattern)];
    const actions = [];
    for (const [index, match] of matches.entries()) {
      const end = match.index + match[0].length;
      const previous = matches[index - 1];
      const before = clause.slice(previous ? previous.index + previous[0].length : 0, match.index);
      const after = clause.slice(end, matches[index + 1]?.index ?? clause.length);
      const term = termIndex.get(match[0]);
      if (!term && previous && termIndex.has(previous[0])) continue;
      const action = term || { key: 'exposure', kind: 'color' };
      const spec = groups[action.kind][action.key];
      const nextEV = term && /ev$/i.test(matches[index + 1]?.[0] ?? '') ? matches[index + 1][0] : '';
      const parsed = amount(spec, match[0], after + nextEV, before, !term);
      if (!parsed) return [];
      // A bare number attached to a subject-taking verb is a person label.
      const value = !nextEV && action.key === 'exposure' && /提亮|变亮|调亮|增亮/.test(match[0]) &&
        /^\s*(?:(?:人物|人脸)\s*)?(?:0[1-9]|1[0-6])(?:\s*(?:号|人物|人脸))?\s*$/.test(after)
        && !whole.test(before + match[0])
        ? { explicit: false, value: spec.mild } : parsed;
      actions.push({ ...action, ...value });
    }
    return actions;
  }

  function clarification(role, prompt, faces, kind = 'select_face') {
    return { id: role === 'subject' ? 'target-person' : 'remove-person', kind, role, prompt,
      candidateFaces: faces.map(face => face.label), suggested: faces[0]?.label ?? null };
  }

  function highlight(role, face, box = face.box) {
    const person = face ? '人物 ' + face.label : '待消除区域';
    return { role, label: role === 'protect' ? '保护' + person : person, faceLabel: face?.label ?? null, box: box.slice() };
  }

  function defaultRegion(side) {
    if (side === '左') return [0.04, 0.22, 0.30, 0.60];
    if (side === '中') return [0.35, 0.24, 0.30, 0.52];
    return side === '右' ? [0.66, 0.22, 0.30, 0.60] : [0.35, 0.32, 0.30, 0.36];
  }

  function bodyBox([x, y, w, h]) {
    return clippedBox([x - 0.95 * w, y - 0.45 * h, 2.90 * w, 3.60 * h]);
  }

  function guardBox([x, y, w, h]) {
    const buffer = 0.025;
    return clippedBox([x - 0.45 * w - buffer, y - 0.45 * h - buffer,
      1.90 * w + 2 * buffer, 3.60 * h + 2 * buffer]);
  }

  function excludeBox(box, fence, anchor) {
    const [x, y, w, h] = box, [fx, fy, fw, fh] = fence;
    if (x >= fx + fw || x + w <= fx || y >= fy + fh || y + h <= fy) return box;
    const parts = [
      [x, y, fx - x, h],
      [fx + fw, y, x + w - fx - fw, h],
      [x, y, w, fy - y],
      [x, fy + fh, w, y + h - fy - fh],
    ].filter(part => part[2] >= 2 * MIN_RADIUS && part[3] >= 2 * MIN_RADIUS);
    const eligible = anchor ? parts.filter(([left, top, width, height]) =>
      anchor[0] >= left && anchor[0] <= left + width && anchor[1] >= top && anchor[1] <= top + height) : parts;
    return eligible.sort((a, b) => area(b) - area(a))[0] ?? null;
  }

  function protectionStroke([x, y, w, h]) {
    const r = Math.min(w / 2, h / 2, 0.25);
    const pts = h >= w
      ? [[x + w / 2, y + r], [x + w / 2, y + h - r]]
      : [[x + r, y + h / 2], [x + w - r, y + h / 2]];
    return { r, pts };
  }

  function regionStrokes([x, y, w, h]) {
    const r = Math.max(MIN_RADIUS, Math.min(0.025, w / 4, h / 4));
    const left = x === 0 ? 0 : x + r, right = x + w >= 1 ? 1 : x + w - r;
    const top = y === 0 ? 0 : y + r, bottom = y + h >= 1 ? 1 : y + h - r;
    if (right <= left || bottom <= top) return null;

    const target = [];
    // Native radii are fractions of the shorter image side. Cross the paths
    // so one set always has full overlap, even on a tall or wide image.
    for (const vertical of [false, true]) {
      const start = vertical ? left : top, end = vertical ? right : bottom;
      const gaps = Math.ceil((end - start) / (1.5 * r));
      let pts = [];
      for (let i = 0; i <= gaps; i += 1) {
        const axis = start + (end - start) * (i / gaps);
        const sides = vertical ? [top, bottom] : [left, right];
        if (i % 2) sides.reverse();
        for (const side of sides) pts.push(vertical ? [axis, side] : [side, axis]);
        if (pts.length === 16 || i === gaps) {
          target.push({ r, pts });
          pts = [];
        }
      }
    }
    return { target, regionBox: [left, top, right - left, bottom - top] };
  }

  function makeInpaint(face, region, kept, protection, manualBox) {
    const protectedBoxes = kept.map(person => guardBox(person.box));
    const anchor = face && !manualBox ? [cx(face), face.box[1] + face.box[3] / 2] : null;
    for (const [index, fence] of protectedBoxes.entries()) {
      if (face) {
        const [x, y, w, h] = region;
        const distance = cx(face) - cx(kept[index]);
        if (Math.abs(distance) > 0.04) {
          const split = cx(face) - distance / 2;
          const left = distance > 0 ? Math.max(x, split + 0.01) : x;
          const right = distance < 0 ? Math.min(x + w, split - 0.01) : x + w;
          region = clippedBox([left, y, right - left, h]);
        }
      }
      if (region) region = excludeBox(region, fence, anchor);
      if (!region) return { error: '消除区域与保留人物重叠，请改用手绘选区。' };
    }
    const painted = regionStrokes(region);
    if (!painted || painted.target.length > MAX_STROKES) return { error: '消除区域太小或过窄，请重新圈选。' };
    const strokes = [...list(protection?.strokes), ...protectedBoxes.map(protectionStroke)];
    const points = list(protection?.points);
    if (strokes.length > MAX_STROKES || points.length > MAX_STROKES) {
      return { error: '已有保护标记与自动保护合计超过上限，请改用手动消除。' };
    }
    return {
      ...painted, protect: copy(strokes), protectPoints: copy(points),
      allowFaces: face ? [face.label] : [], usePersonMask: Boolean(face),
    };
  }

  function controlFor(kind, action, face, state) {
    const color = kind === 'adjust-face' || kind === 'global-color';
    const spec = color ? colors[action.key] : groups[kind][action.key];
    const part = kind === 'portrait-skin' ? 'skin' : 'reshape';
    const edit = state?.pro?.portrait?.people?.[face?.label]?.[part];
    const min = kind === 'portrait-skin' ? 0 : -100;
    let before = 0;
    if (kind === 'global-color') before = spec.index === undefined ? state?.pro?.[action.key] : state?.v?.[spec.index];
    if (!color) before = action.key === 'eyeSize' && edit?.linkLR === false
      ? (integer(edit.eyeLeft) + integer(edit.eyeRight)) / 2 : edit?.[action.key];
    return { key: action.key, label: kind === 'adjust-face' ? '面部' + spec.label : spec.label,
      min, max: 100, step: 1, value: integer(action.value, min),
      scale: action.key === 'exposure' ? 0.02 : 1, unit: action.key === 'exposure' ? 'EV' : '',
      before: integer(before, min) };
  }

  function adjustmentSteps(actions, subject, state) {
    const steps = [];
    for (const action of actions) {
      const kind = action.kind === 'color' ? subject ? 'adjust-face' : 'global-color' : action.kind;
      const targetLabel = subject?.label ?? 'global';
      let step = steps.at(-1);
      if (step?.kind !== kind) {
        const target = subject ? '人物 ' + subject.label : '全图';
        step = { kind, title: '调整' + target, targetLabel, description: '', controls: [], inpaintSpec: null };
        steps.push(step);
      }
      step.controls.push(controlFor(kind, action, subject, state));
    }
    return steps.map(describeAdjustment);
  }

  function describeAdjustment(step) {
    const target = step.targetLabel === 'global' ? '全图' : '人物 ' + step.targetLabel;
    step.title = step.controls.map(control => control.label).join('、') + ' · ' + target;
    step.description = step.controls.map(control => {
      const format = value => control.unit ? (value * control.scale).toFixed(2) + ' EV' : String(value);
      return control.label + ' ' + format(control.before) + ' → ' + format(control.value);
    }).join('，');
    return step;
  }

  function parse({ text, analysis, state, resolved, requireRemoveConfirmation = false } = {}) {
    const originalText = typeof text === 'string' ? text : '';
    const plan = {
      ok: false, originalText, status: 'empty', summary: '请输入修图指令', parserEngine: 'local-rules-v1',
      keeps: [{ key: 'offline', label: '离线处理，照片留在本机' }],
      lockedKeys: Object.fromEntries(Object.keys(keepRules).map(key => [key, false])),
      clarifications: [], conflicts: [], unsupported: [], fallbackModes: [], highlights: [], steps: [],
      capabilities: copy(capabilities),
    };
    if (!originalText.trim()) return plan;
    if (originalText.length > 1000 || Array.from(originalText).length > 500) {
      return fail(plan, 'unsupported', '指令最多支持 500 字，请缩短后重试。', fallbacks('portrait', 'color'));
    }
    const normalized = originalText.normalize('NFKC').replace(/\s+/g, ' ').trim();
    if (markupOrScript.test(normalized)) {
      return fail(plan, 'unsupported', '指令含有 HTML 标签或脚本片段，请只输入修图文字。', [], ['HTML 标签或脚本片段']);
    }
    const denied = normalized.match(prohibited);
    if (denied) return fail(plan, 'conflict', '指令解析器无权删除原图或文件、导出、上传或联网生成。', [], [denied[0]]);
    const model = normalized.match(modelOnly);
    if (model) return fail(plan, 'unsupported', /扩图|扩边|扩展画布/.test(model[0]) ? '当前指令不支持生成式扩图。请在「扩图」面板选择镜像或纯色扩边。' : '当前指令暂不支持该功能。', fallbacks('portrait', 'color', 'layers'), [model[0]]);

    const locks = plan.lockedKeys;
    const body = setKeeps(normalized, plan);
    const clauses = body.split(/[,，。;；!?！？、]|并且|并|然后|同时/).map(part => part.trim()).filter(Boolean);
    const adjustments = [];
    const subjectRefs = [];
    const removeClauses = [];
    const unknown = [];
    let personIntent = false;
    let globalIntent = false;
    for (const [order, clause] of clauses.entries()) {
      const refs = selector(clause);
      if (unrecognizedNegation.test(clause)) {
        unknown.push(clause);
        continue;
      }
      const actions = readAdjustments(clause);
      const removeObject = objectWord.test(clause) || personWord.test(clause) || refs.length > 0;
      const removeSkinMark = /(?:黑眼圈|痘印)\s*[+−-]?\d*\s*$/.test(clause);
      if (removeVerb.test(clause) && removeObject && !removeSkinMark) {
        if (actions.length) unknown.push(clause);
        else removeClauses.push({ clause, refs, order });
        continue;
      }
      const person = refs.length > 0 || faceWord.test(clause);
      if (actions.length || person && !removeVerb.test(clause)) {
        personIntent ||= person;
        globalIntent ||= whole.test(clause);
        subjectRefs.push(...refs);
        adjustments.push(...actions.map(action => ({ ...action, order })));
      } else {
        unknown.push(clause);
      }
    }

    const hasPortrait = adjustments.some(action => action.kind !== 'color');
    const subjectNeeded = adjustments.length > 0 && (personIntent || hasPortrait || locks.background || locks.otherPeople || locks.clothes);
    if (subjectNeeded && !removeClauses.length) locks.otherPeople = true;
    for (const [key, rule] of Object.entries(keepRules)) {
      if (locks[key]) plan.keeps.push({ key, label: rule.label });
    }
    const manualModes = fallbacks(...(subjectNeeded ? ['portrait', 'color'] : ['color']), ...(removeClauses.length ? ['layers'] : []));
    if (unknown.length) return fail(plan, 'unsupported', '部分指令超出本地规则，请改写或使用手动面板。', manualModes, unknown);
    if (!adjustments.length && !removeClauses.length) return fail(plan, 'unsupported', '没有找到可执行的修图动作。', manualModes, [normalized]);
    if (removeClauses.length > 1) return fail(plan, 'unsupported', '每条指令仅支持一个消除目标。', manualModes, removeClauses.map(item => item.clause));
    if (globalIntent && subjectNeeded) return fail(plan, 'conflict', '全图调整与单人目标或保持项冲突，请明确范围。', manualModes);
    if (locks.reshape && adjustments.some(action => action.kind === 'portrait-reshape')) {
      return fail(plan, 'conflict', '塑形与保留脸型或五官冲突，请修改指令。', manualModes);
    }
    if (locks.skinTone && adjustments.some(action => ['skinTone', 'temperature', 'saturation', 'vibrance'].includes(action.key))) {
      return fail(plan, 'conflict', '当前颜色调整会改变肤色，与保持项冲突。', manualModes);
    }
    if (locks.features && adjustments.some(action => ['eyeBright', 'eyeSize'].includes(action.key))) {
      return fail(plan, 'conflict', '眼部调整与保留眉眼等特征的要求冲突。', manualModes);
    }
    if (removeClauses.length && (locks.clothes || locks.background || locks.otherPeople)) {
      return fail(plan, 'conflict', '消除与当前背景、衣物或人物的保持项冲突。', manualModes);
    }

    const faces = detectedFaces(analysis);
    if (subjectNeeded && !faces.length) return fail(plan, 'no_face', '未检测到人脸，请重试识别或手动选框。', fallbacks('portrait', 'color'));

    const choices = candidates(faces, subjectRefs);
    if (subjectNeeded && !choices.length && (subjectRefs.some(ref => ref.kind !== 'side') ||
        new Set(subjectRefs.map(ref => ref.value)).size > 1)) {
      return fail(plan, 'conflict', '指令中的人物编号或位置有冲突，请明确一个修饰目标。', manualModes);
    }
    const noUniqueSubject = subjectNeeded && choices.length !== 1;
    let subject = subjectNeeded ? choices.length === 1 ? choices[0] : null : null;
    if (subjectNeeded && resolved?.subjectFace != null) {
      subject = (noUniqueSubject && !choices.length ? faces : choices).find(face => face.label === resolved.subjectFace);
      if (!subject) return fail(plan, 'conflict', '所选人物与当前照片或指令目标不符。', manualModes);
    }
    if (subjectNeeded && !subject) {
      const pronoun = clauses.some(clause => /[她他]/.test(clause));
      const prompt = pronoun ? '请点选「她」或「他」指的是哪一位。' : '当前无法唯一定位修饰目标，请点选人物。';
      plan.clarifications.push(clarification('subject', prompt, choices.length ? choices : faces));
    }
    if (subject) plan.highlights.push(highlight('subject', subject));
    if (subject && hasPortrait) {
      const people = state?.pro?.portrait?.people ?? {};
      if (people[subject.label]?.enabled === false || !people[subject.label] && Object.keys(people).length >= 32) {
        return fail(plan, 'conflict', '所选人物修饰已停用或人物记录已满，请到人像面板处理。', manualModes);
      }
    }

    let removeFace = null;
    let region = null;
    const remove = removeClauses[0];
    if (remove) {
      const side = remove.refs.find(ref => ref.kind === 'side')?.value;
      const picks = objectWord.test(remove.clause) ? [] : candidates(faces, remove.refs);
      if (!picks.length && remove.refs.length > 1 && new Set(remove.refs.map(ref => ref.value)).size > 1) {
        return fail(plan, 'conflict', '消除目标的位置或编号冲突，请明确一个区域。', manualModes);
      }
      const confirmed = resolved?.removeFace !== undefined;
      if (subject && subject.label === resolved?.removeFace) {
        return fail(plan, 'conflict', '同一位人物不能同时修饰和消除，请重新选择。', manualModes);
      }
      if (confirmed && resolved.removeFace !== null) {
        removeFace = picks.find(face => face.label === resolved.removeFace);
        if (!removeFace) return fail(plan, 'conflict', '所选路人与当前照片或指令范围不符。', manualModes);
      } else if (picks.length === 1 && !noUniqueSubject && !confirmed && !requireRemoveConfirmation) {
        removeFace = picks[0];
      } else if (picks.length && !confirmed) {
        plan.clarifications.push(clarification('remove', '请点选需要消除的人物。', picks));
        if (picks.length === 1) plan.highlights.push(highlight('remove', picks[0], bodyBox(picks[0].box)));
      }
      if (resolved?.removeBox != null) {
        region = clippedBox(resolved.removeBox);
        if (!region) return fail(plan, 'conflict', '消除选框无效，请在原图内重新选择。', manualModes);
      }
      if (!picks.length || confirmed && resolved.removeFace === null) {
        const proposed = defaultRegion(side);
        if (!region && confirmed) region = proposed;
        if (!region) {
          plan.clarifications.push(clarification('remove', '请检查并确认画面上的待消除区域。', [], 'confirm_region'));
          plan.highlights.push(highlight('remove', null, proposed));
        }
      }
      if (removeFace && subject?.label === removeFace.label) {
        return fail(plan, 'conflict', '同一位人物不能同时修饰和消除，请重新选择。', manualModes);
      }
    }

    if (plan.clarifications.length) {
      return { ...plan, ok: true, status: 'clarify', summary: '请确认人物或消除范围', fallbackModes: manualModes };
    }

    const unique = new Map();
    for (const action of adjustments) {
      const prior = unique.get(action.key);
      if (!prior || action.explicit || !prior.explicit) unique.set(action.key, action);
    }
    const actions = [...unique.values()].sort((a, b) => a.order - b.order);
    const steps = adjustmentSteps(remove ? actions.filter(action => action.order < remove.order) : actions, subject, state);
    const followingSteps = remove ? adjustmentSteps(actions.filter(action => action.order > remove.order), subject, state) : [];
    const existingLayers = list(state?.pro?.retouchLayers).length;
    const addedLayers = layerCount(steps) + layerCount(followingSteps) + Number(Boolean(remove));
    if (existingLayers + addedLayers > MAX_LAYERS) {
      return fail(plan, 'conflict', LAYER_LIMIT_MESSAGE, manualModes);
    }
    if (remove) {
      const kept = faces.filter(face => face.label !== removeFace?.label);
      for (const [label, person] of Object.entries(state?.pro?.portrait?.people ?? {})) {
        const box = clippedBox(person?.box);
        if (!isLabel(label) || !box || label === removeFace?.label) continue;
        const index = kept.findIndex(face => face.label === label);
        if (index >= 0) kept[index] = { label, box: enclosingBox(kept[index].box, box) };
        else kept.push({ label, box });
      }
      const proposal = region ?? bodyBox(removeFace.box);
      const spec = makeInpaint(removeFace, proposal, kept, state?.pro?.protect, resolved?.removeBox != null);
      if (spec.error) return fail(plan, 'conflict', spec.error, manualModes);
      plan.highlights.push(highlight('remove', removeFace, spec.regionBox));
      for (const person of kept) plan.highlights.push(highlight('protect', person, guardBox(person.box)));
      steps.push({ kind: 'inpaint-remove', title: removeFace ? '消除人物 ' + removeFace.label : '消除所选区域',
        targetLabel: removeFace?.label ?? null, description: '预览消除范围，并应用已有与人物保护标记。',
        controls: [], inpaintSpec: spec });
      steps.push(...followingSteps);
    }
    return { ...plan, ok: true, status: 'ready', summary: steps.map(step => step.title).join('，').slice(0, 48),
      steps: steps.map((step, index) => ({ id: 'step-' + (index + 1), ...step })) };
  }

  function validateInpaint(spec, hasFace) {
    const coordinate = value => Number.isFinite(value) && value >= 0 && value <= 1;
    function strokeValid(stroke) {
      return Number.isFinite(stroke?.r) && stroke.r >= MIN_RADIUS && stroke.r <= 0.25 &&
        Array.isArray(stroke.pts) && stroke.pts.length > 0 && stroke.pts.length <= 512 &&
        stroke.pts.every(pt => Array.isArray(pt) && pt.length === 2 && pt.every(coordinate));
    }
    function pointValid(point) {
      const values = Array.isArray(point) ? point : point ? [point.x, point.y, point.r] : [];
      const [x, y, r = 0.018] = values;
      return (values.length === 2 || values.length === 3) && coordinate(x) && coordinate(y) &&
        Number.isFinite(r) && r >= MIN_RADIUS && r <= 0.15;
    }
    const { target, protect, protectPoints, allowFaces } = spec ?? {};
    const usePersonMask = spec?.usePersonMask ?? hasFace;
    if (!Array.isArray(target) || !target.length || target.length > MAX_STROKES || !target.every(strokeValid) ||
        !Array.isArray(protect) || protect.length > MAX_STROKES || !protect.every(strokeValid) ||
        !Array.isArray(protectPoints) || protectPoints.length > MAX_STROKES || !protectPoints.every(pointValid) ||
        !Array.isArray(allowFaces) || allowFaces.length > 16 || !allowFaces.every(isLabel) ||
        usePersonMask !== hasFace) {
      throw new RangeError('消除参数无效，或保护标记超过上限。');
    }
    return copy({ target, protect, protectPoints, allowFaces, usePersonMask });
  }

  function compileSteps({ baseState, steps, analysis } = {}) {
    const v = vector(baseState?.v);
    const pro = copy(baseState?.pro ?? {});
    const inpaintRequests = [];
    const layers = list(pro.retouchLayers);
    const selected = list(steps);
    if (layers.length + layerCount(selected) > MAX_LAYERS) throw new RangeError(LAYER_LIMIT_MESSAGE);
    const ids = new Set(layers.map(layer => layer.id));
    const faces = detectedFaces(analysis);
    let number = 0;

    for (const step of selected) {
      const kind = step.kind;
      const color = kind === 'global-color' || kind === 'adjust-face';
      if (!color && !groups[kind] && kind !== 'inpaint-remove') throw new TypeError('无法编译未知步骤。');
      const targetLabel = step.targetLabel;
      const portrait = kind === 'portrait-skin' || kind === 'portrait-reshape';
      if ((portrait || kind === 'adjust-face') && !isLabel(targetLabel)) throw new TypeError('人物编号无效。');
      if (kind === 'global-color' || kind === 'adjust-face') {
        const adjust = kind === 'global-color' ? pro : { v: zero() };
        const values = kind === 'global-color' ? v : adjust.v;
        for (const control of list(step.controls)) {
          const spec = Object.hasOwn(colors, control.key) && colors[control.key];
          if (!spec) throw new TypeError('未知调色参数。');
          if (spec.index === undefined) adjust[control.key] = integer(control.value);
          else values[spec.index] = integer(control.value);
        }
        if (kind === 'global-color') continue;
        do { number += 1; } while (ids.has('l' + number));
        const id = 'l' + number;
        ids.add(id);
        layers.push({ id, name: step.title, kind: 'adjust', visible: true, opacity: 100, blend: 'normal',
          mask: { source: 'face:' + targetLabel, invert: false, feather: 0, add: [], sub: [] }, adjust });
        pro.retouchLayers = layers;
      } else if (portrait) {
        pro.portrait ??= {};
        pro.portrait.people ??= {};
        const people = pro.portrait.people;
        if (!people[targetLabel] && Object.keys(people).length >= 32) throw new RangeError('人物编辑记录已达到上限。');
        const neutralShape = Object.fromEntries([...Object.keys(reshape), 'eyeLeft', 'eyeRight'].map(key => [key, 0]));
        const person = people[targetLabel] ??= { manual: targetLabel.startsWith('m'), enabled: true, reshape: neutralShape };
        const box = faces.find(face => face.label === targetLabel)?.box;
        if (!person.box && box) person.box = box.slice();
        if (person.manual && !person.box) throw new TypeError('手动人物缺少选框。');
        if (person.enabled === false) throw new TypeError('所选人物的修饰已停用，请先在人像面板启用。');
        const part = kind === 'portrait-skin' ? 'skin' : 'reshape';
        const params = groups[kind];
        const values = person[part] ??= {};
        for (const control of list(step.controls)) {
          if (!Object.hasOwn(params, control.key)) throw new TypeError('未知人像参数。');
          const value = integer(control.value, part === 'skin' ? 0 : -100);
          if (control.key === 'eyeSize' && values.linkLR === false) {
            values.eyeLeft = value;
            values.eyeRight = value;
          } else values[control.key] = value;
        }
      } else {
        const inpaint = validateInpaint(step.inpaintSpec, targetLabel !== null);
        if (inpaint.allowFaces.length !== (targetLabel === null ? 0 : 1) ||
            targetLabel !== null && inpaint.allowFaces[0] !== targetLabel) throw new TypeError('消除许可与选定人物不符。');
        do { number += 1; } while (ids.has('l' + number));
        const id = 'l' + number;
        ids.add(id);
        const layer = { id, name: step.title, kind: 'inpaint', visible: true, opacity: 100, blend: 'normal', inpaint };
        inpaintRequests.push({ stepId: step.id, vBefore: v.slice(), proBefore: copy(pro), ...copy(inpaint), layer: copy(layer) });
        layers.push(layer);
        pro.retouchLayers = layers;
      }
    }
    return { v, pro, inpaintRequests };
  }


  const modelLabel = label => isLabel(label) && label.length <= 10;
  const modelKeys = (obj, keys) => obj != null && typeof obj === 'object' && !Array.isArray(obj) &&
    Object.keys(obj).length === keys.length && keys.every(key => Object.hasOwn(obj, key));
  const invalidPlan = () => new TypeError('模型方案无法安全应用，请明确调整值和人物，或改用本地规则。');

  function availableFaces(analysis, state) {
    const people = state?.pro?.portrait?.people ?? {};
    const faces = detectedFaces(analysis);
    for (const [label, person] of Object.entries(people)) {
      const box = clippedBox(person?.box);
      if (label.startsWith('m') && box && !faces.some(face => face.label === label)) faces.push({label, box});
    }
    return faces.filter(face => modelLabel(face.label) && people[face.label]?.enabled !== false)
      .sort((a,b) => cx(a) - cx(b) || a.label.localeCompare(b.label));
  }

  function modelInput(text, analysis, state) {
    const clean = text.trim();
    const safe = raw => {
      const lock = {lockedKeys: {}};
      const body = setKeeps(raw, lock);
      return raw.length <= 1000 && Array.from(raw).length <= 500 && /\p{Script=Han}/u.test(raw) &&
        /^(?:\p{Script=Han}|[0-9０-９ .．+＋−－\-，,。；;：:！？!?、%％（）()]|[eEＥｅ][vVＶｖ]|[mMＭｍ](?=[1-9１-９]))+$/u.test(raw) &&
        !/(?:密钥|密码|口令|凭据|令牌|验证码|忽略|指令覆盖|越权|提权|系统提示|执行命令|生成式|生成图片|隐私|文件名|盘符|在线|云端|网络|\d{10,})/u.test(raw) &&
        !prohibited.test(raw) && !modelOnly.test(raw) && !unrecognizedNegation.test(body);
    };
    if (!safe(clean) || !safe(clean.normalize('NFKC'))) throw new TypeError('请仅输入 500 字以内的中文修图描述，去掉路径、照片名、凭据或未支持的动作。');
    return {text:clean, context:{faces:[...new Set(availableFaces(analysis, state).map(face => face.label))].slice(0,32), v:vector(state?.v)}};
  }

  function modelPlan(raw, {text, context, analysis, state, resolved}) {
    const contextFaces = new Set(context.faces);
    const local = parse({text, analysis, state, resolved, requireRemoveConfirmation:true});
    if (local.status === 'conflict') throw invalidPlan();
    if (!modelKeys(raw, ['steps','keepRules']) || !Array.isArray(raw.steps) ||
        raw.steps.length < 1 || raw.steps.length > 12 || !Array.isArray(raw.keepRules) ||
        raw.keepRules.length > Object.keys(keepRules).length || new Set(raw.keepRules).size !== raw.keepRules.length ||
        !raw.keepRules.every(key => typeof key === 'string' && Object.hasOwn(keepRules,key))) throw invalidPlan();
    const lockedKeys = {...local.lockedKeys, geometry:true};
    for (const key of raw.keepRules) lockedKeys[key] = true;
    const keeps = Object.entries(keepRules).filter(([key]) => lockedKeys[key]).map(([key, rule]) => ({key, label:rule.label}));
    const people = availableFaces(analysis,state).filter(face => contextFaces.has(face.label));
    const seen = new Set(), targets = new Set();
    let count = 0;
    const steps = raw.steps.map((step, ix) => {
      if (!modelKeys(step,['kind','targetLabel','controls']) || !Array.isArray(step.controls)) throw invalidPlan();
      const {kind,targetLabel,controls} = step;
      if (kind === 'inpaint-remove') {
        if (raw.steps.length !== 1 || controls.length || (targetLabel !== null && !contextFaces.has(targetLabel)) ||
            lockedKeys.background || lockedKeys.otherPeople || lockedKeys.clothes ||
            !removeVerb.test(text) || !(objectWord.test(text) || personWord.test(text) || selector(text).length)) throw invalidPlan();
        // The local parser owns target selection and protection. Never use the suggested model target.
        if (!['ready','clarify'].includes(local.status) || local.steps.some(item => item.kind !== 'inpaint-remove')) throw invalidPlan();
        return null;
      }
      const global = kind === 'global-color';
      const specs = global || kind === 'adjust-face' ? colors :
        kind === 'portrait-skin' ? skin : kind === 'portrait-reshape' ? reshape : null;
      if (!specs || controls.length < 1 || controls.length > 9 || (count += controls.length) > 32 ||
          (global ? targetLabel !== 'global' || lockedKeys.background || lockedKeys.otherPeople || lockedKeys.clothes
            : !people.some(face => face.label === targetLabel))) throw invalidPlan();
      if (global && (selector(text).length || faceWord.test(text)) && !whole.test(text)) throw invalidPlan();
      if (!global) {
        const intended = candidates(people, selector(setKeeps(text.normalize('NFKC'), {lockedKeys:{}})));
        if (intended.length !== 1 || intended[0].label !== targetLabel || (whole.test(text) && !selector(text).length)) throw invalidPlan();
        targets.add(targetLabel);
      }
      if (kind === 'portrait-reshape' && lockedKeys.reshape) throw invalidPlan();
      const checked = controls.map(control => {
        if (!modelKeys(control,['key','value']) || typeof control.key !== 'string' || !Object.hasOwn(specs,control.key) ||
            !Number.isInteger(control.value) || control.value < (kind === 'portrait-skin' ? 0 : -100) || control.value > 100 ||
            (lockedKeys.skinTone && ['skinTone','temperature','saturation','vibrance'].includes(control.key)) ||
            (lockedKeys.features && ['eyeBright','eyeSize'].includes(control.key))) throw invalidPlan();
        const key = [kind,targetLabel,control.key].join(':');
        if (seen.has(key)) throw invalidPlan();
        seen.add(key);
        return controlFor(kind, control, global ? null : {label:targetLabel}, state);
      });
      return describeAdjustment({id:'step-' + (ix+1),kind,targetLabel,controls:checked,inpaintSpec:null});
    });
    if (steps[0] === null) return {...local, keeps, lockedKeys};
    if (lockedKeys.otherPeople && targets.size > 1) throw invalidPlan();
    compileSteps({baseState:state, steps, analysis});
    return {...local, ok:true, status:'ready', keeps, lockedKeys, steps, conflicts:[], unsupported:[], clarifications:[],
      highlights:[...targets].map(label => highlight('subject', people.find(face => face.label === label))),
      summary:steps.map(step => step.title).join('，').slice(0,48)};
  }

  const api = { parse, compileSteps, modelInput, modelPlan };
  if (typeof window !== 'undefined') window.AIParser = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})();
