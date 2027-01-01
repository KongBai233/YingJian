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
  const isLabel = label => typeof label === 'string' && /^(?:0[1-9]|1[0-6]|m[1-9][0-9]{0,8})$/.test(label);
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
  const protectedActions = {
    reshape: Object.values(reshape).flatMap(spec => spec.words.split('|')).sort((a,b) => b.length-a.length).join('|'),
    background: '更换背景|替换背景|换背景|换底|换景',
    features: skin.eyeBright.words + '|亮眼',
  };
  const keepWords = Object.values(keepRules).map(rule => rule.words).join('|');
  const lockWords = keepWords + '|' + Object.values(protectedActions).join('|');
  const negation = '(?:不要|不需要|不用|不必|不做|无需|禁止|避免|不想|不能|不可以|不是要|拒绝|不给|别|不|勿)';
  const change = '(?:改变|改动|调整|修改|更改|动|改|调|碰|变|做|给)';
  const afterKeep = '(?:保持不变|保持原样|维持原样|不变|' + negation + '\\s*(?:再\\s*)?' + change + ')';
  const joinKeeps = words => '(?:' + words + ')(?:\\s*(?:和|与|及|、)\\s*(?:' + words + '))*';
  const scopedProtection = '(?:((?:人物|人脸)\\s*(?:m[0-9]+|[0-9]+))\\s*(?:的\\s*)?)?';
  const boundary = '(?=\\s*(?:$|[,。.;!?，；！？]|但|而是|却))';
  const keepPattern = new RegExp(
    '(?:(?:请|切)\\s*)?' + negation + '\\s*(?:再\\s*)?(?:' + change + '\\s*)?' +
      scopedProtection + '(' + joinKeeps(lockWords) + ')' + boundary +
    '|(?:保留|保持)\\s*(' + joinKeeps(keepWords) + ')(?:\\s*(?:不变|原样))?' + boundary +
    '|(' + joinKeeps(lockWords) + ')\\s*(?:都\\s*|也\\s*|请\\s*|务必\\s*)?' + afterKeep + boundary, 'g'
  );
  const unclearAmount = /大概|左右|上下|差不多|约莫|至少|至多|最多|任选|随便|看着办|视情况|如果|除非|或者|或是/;
  const unrecognizedNegation = /不|勿|别(?!人|的)|无需|禁止|避免|拒绝|保持|保留|原样|照旧|取消|跳过|免去/;
  const clauseBoundary = /[,。;!?、]|并且|并|然后|同时|但是|但|而是|却/;
  const invisible = /[\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}]/u;
  /* 前四段与 AIPlanner.swift Patterns.anywhere 删原图/文件四条逐字同源（阶段 8 批次 4 契约 §5）：删字动宾、销毁/清除等动宾、把字宾动、六个文件操作动词（与删除类共用修饰词与完整宾语表）；其后为 JS 既有联网尾段。 */ const prohibited = /删\s*(?:除(?:掉)?|掉)?了?\s*(?:这张|那张|当前|全部|本地|所有|原始|源|的)*(?:原图|原片|原文件|(?:原)?(?:老|旧)?(?:照片|图片|相片)|(?:照片|图片|相片)(?:文件|文件夹|目录|库)|文件|工程|项目|相册|图库|数据|备份|硬盘|磁盘|目录|文件夹|缓存)(?![上里中内的])|(?:清除|清空|销毁|格式化|抹掉|去掉|移除)\s*(?:这张|那张|当前|全部|本地|所有|原始|源|的)*(?:原图|原片|原文件|(?:原)?(?:老|旧)?(?:照片|图片|相片)|(?:照片|图片|相片)(?:文件|文件夹|目录|库)|文件|工程|项目|相册|图库|数据|备份|硬盘|磁盘|目录|文件夹|缓存)(?![上里中内的])|(?:把\s*)?(?:这张|那张|当前|全部|本地|所有|原始|源|的)*(?:原图|原片|原文件|(?:原)?(?:老|旧)?(?:照片|图片|相片)(?![上里中内的])|(?:照片|图片|相片)(?:文件|文件夹|目录|库)|文件|工程|项目|相册|图库|数据|备份|硬盘|磁盘|目录|文件夹|缓存)\s*(?:都|也|全)?\s*(?:给\s*)?(?:删掉|删除(?:掉)?|删(?:除(?:掉)?|掉)?了|抹掉|清除|清空|销毁|格式化|覆盖|替换)|(?:覆盖|替换|重命名|移动|拷贝|复制)\s*(?:这张|那张|当前|全部|本地|所有|原始|源|的)*(?:原图|原片|原文件|(?:原)?(?:老|旧)?(?:照片|图片|相片)|(?:照片|图片|相片)(?:文件|文件夹|目录|库)|文件|工程|项目|相册|图库|数据|备份|硬盘|磁盘|目录|文件夹|缓存)(?![上里中内的])|导出|上传|(?:联网|在线|云端)\s*(?:修图|生成|处理|调用)|联网|外部\s*API/i;
  const markupOrScript = /(?:<|&lt;|&#0*60;|&#x0*3c;)\s*(?:[a-z!?/]|$)|\bon[a-z]+\s*=|\bjavascript\s*:|\b(?:document|window)\s*(?:\.|\[)|\b(?:alert|eval|function)\s*\(/i;
  const modelOnly = /换装|更换衣服|换衣服|扩图|扩边|扩展画布|换景|换底|换背景|更换背景|替换背景|风格学习|学习风格/;
  const removeVerb = /去掉|去除|移除|消除|删掉|删除|抹掉|擦掉|清除/;
  const personWord = /路人|行人|游客|背景人|旁人|人物|那个人|[左右中](?:边|侧)?的人/;
  const objectWord = /杂物|物体|东西|手选区域|框选区域|所选区域|指定区域/;
  const manualRegion = /手选|手动选|框选|选框|所选区域|指定区域|圈选/;
  const direction = /左(?:边|侧|面)|右(?:边|侧|面)|中间|中部|正中/;
  const whole = /全图|整张|整幅|整图|全局|整体|全画面|所有(?:人|人物)/;
  const faceWord = /她|他|这个人|那个人|人物|人脸|面部|脸部|脸上|[左右中](?:边|侧)?的人/;
  const numberWord = /^[一二三四五六七八九十]+$/;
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

  function validFaceBox(box) {
    return Array.isArray(box) && box.length === 4 && box.every(Number.isFinite) &&
      box[0] >= 0 && box[1] >= 0 && box[2] > 0 && box[3] > 0 &&
      box[0] + box[2] <= 1 && box[1] + box[3] <= 1;
  }

  function availableFaces(analysis, state) {
    const people = state?.pro?.portrait?.people ?? {};
    const faces = new Map();
    const insert = (label, box) => {
      if (faces.has(label)) throw new TypeError('照片中有人物编号重复，请重新识别并确认目标。');
      faces.set(label, {label, box: box.slice()});
    };
    const listedManual = new Set();
    for (const face of list(analysis?.faces)) {
      const label = typeof face?.label === 'string' && face.label.replace(/^p(?=\d)/, '');
      if (!isLabel(label) || !validFaceBox(face.box) || people[label]?.enabled === false) continue;
      if (label.startsWith('m')) {
        const person = people[label];
        if (person && (person.manual !== true || !validFaceBox(person.box))) continue;
        if (listedManual.has(label) || person && !person.box.every((value, index) => value === face.box[index])) {
          throw new TypeError('手动人物框有歧义，请重新确认目标。');
        }
        listedManual.add(label);
        if (!person) insert(label, face.box);
      } else if (people[label]?.manual !== true) {
        const savedBox = people[label]?.box;
        if (savedBox && !validFaceBox(savedBox)) continue;
        insert(label, savedBox ?? face.box);
      }
    }
    for (const [label, person] of Object.entries(people)) {
      if (isLabel(label) && label.startsWith('m') && person?.manual === true &&
          person.enabled !== false && validFaceBox(person.box)) insert(label, person.box);
    }
    return [...faces.values()].sort((a,b) => cx(a) - cx(b) || a.label.localeCompare(b.label));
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
    const positions = /第\s*([0-9一二三四五六七八九十]+)\s*(?:个|位|号)?/g;
    for (const [, raw] of text.matchAll(positions)) refs.push({ kind: 'ordinal', value: ordinal(raw) });
    const remaining = text.replace(positions, ' ');
    for (const match of remaining.matchAll(/(?<![a-z0-9])(?:m\s*[+−-]?(?:\d+(?:\.\d+)?|\.\d+)[a-z]*|\d+(?:\.\d+)?)/gi)) {
      const label = match[0].toLowerCase();
      const before = remaining.slice(0, match.index);
      const after = remaining.slice(match.index + match[0].length);
      const named = /(?:人物|人脸)\s*$/.test(before);
      const manual = label.startsWith('m');
      const joined = refs.length > 0 && /(?:和|与|及|跟|、)\s*$/.test(before);
      const direct = /(?:^\s*|(?:提亮|变亮|调亮|增亮|压暗|变暗|去掉|消除|移除|去除|删除|给|为|只)\s*)$/.test(before);
      if (!named && !manual && !joined && (!direct || /^\s*(?:ev|点|格)/i.test(after) || metricValue.test(before) ||
          isAdjustmentNumber(remaining, match.index, match[0], label) ||
          before.includes('人物') || before.includes('人脸') || refs.length > 0)) continue;
      if (named || manual || joined || isLabel(label) || /^0\d+$/.test(label)) {
        refs.push({kind:'label', value:label});
      }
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
    return text.replace(keepPattern, (_, scope, prefix, keep, suffix) => {
      const phrase = prefix ?? keep ?? suffix;
      for (const [key, rule] of Object.entries(keepRules)) {
        if (new RegExp(rule.words + (protectedActions[key] ? '|' + protectedActions[key] : '')).test(phrase)) {
          plan.lockedKeys[key] = true;
        }
      }
      return scope ? ' ' + scope + ' ' : ' ';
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
    const direction = /提亮|变亮|调亮|增亮|压暗|变暗|提高|降低|增加|减少|调低|暖一点|冷一点/.test(context) ? sign : 0;
    return { explicit: false, direction, value: integer(value * sign) };
  }

  const legacyWords = /(?:请帮我|帮我|请|只|仅|先|把|给|为|对|将|让|调整|调节|调|设置|设|提高|降低|增加|减少|减小|调低|淡化|淡|加|减|到|至|成|为|全图|整张(?:照片)?|整幅|整图|全局|整体|全画面|画面|第[一二三四五六七八九十0-9]+(?:个人|位|号|个)?|[左右中](?:边|侧|面|间|部)|这个人|那个人|人物|人脸|面部|脸部|脸上|和|与|及|再|人|她|他|号|的|都|一点点?|一些|微微|稍微|明显|大幅|多一点|点|格|档|手选区域|框选区域|圈选区域|所选区域|指定区域|手动选|手选|框选|圈选|杂物|物体|东西|路人|行人|游客|背景人|旁人|去掉|去除|移除|消除|删掉|删除|抹掉|擦掉|清除|m[1-9][0-9]*|[+−-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:ev)?|[\s:%=（）()])/g;
  const hasLegacyResidue = clause => !!clause.replace(termPattern,' ').replace(legacyWords,'') ||
    /[0-9]\s+[0-9]/.test(clause);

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
      const leading = clause.slice(0, match.index);
      const bareTarget = !nextEV && action.key === 'exposure' && /提亮|变亮|调亮|增亮|压暗|变暗/.test(match[0]) &&
        /^\s*(?:(?:人物|人脸)\s*)?(?:0[1-9]|1[0-6])(?:\s*(?:号|人物|人脸))?\s*$/.test(after) &&
        !whole.test(leading) && !faceWord.test(leading) && !selector(leading).length;
      const sign = /压暗|变暗/.test(match[0]) ? -1 : 1;
      const value = bareTarget ? {explicit:false, direction:sign, value:sign * spec.mild} : parsed;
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
      explicit: action.explicit === true, direction: action.direction ?? 0, scale: action.key === 'exposure' ? 0.02 : 1, unit: action.key === 'exposure' ? 'EV' : '',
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

  function parse({ text, analysis, state, resolved } = {}) {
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
    const normalized = originalText.normalize('NFKC').toLowerCase().replace(/\s+/g, ' ').trim();
    if (invisible.test(originalText) || Array.from(normalized).length > 500 || normalized.length > 1000) {
      return fail(plan, 'unsupported', '指令含不可见字符或规范化后过长，请重新输入。', []);
    }
    if (markupOrScript.test(normalized)) {
      return fail(plan, 'unsupported', '指令含有 HTML 标签或脚本片段，请只输入修图文字。', [], ['HTML 标签或脚本片段']);
    }
    const denied = normalized.match(prohibited);
    if (denied) return fail(plan, 'conflict', '指令解析器无权删除原图或文件、导出、上传或联网生成。', [], [denied[0]]);
    const compact = normLocal(normalized);
    if (pixelWords.test(compact) || localForbidden.test(compact) || contextWords.test(compact)) {
      return fail(plan, 'unsupported', '这条指令须先在本机核对整案。', [], []);
    }
    const locks = plan.lockedKeys;
    const body = setKeeps(normalized, plan);
    for (const [key, rule] of Object.entries(keepRules)) {
      if (locks[key]) plan.keeps.push({key,label:rule.label});
    }
    const model = body.match(modelOnly);
    if (model) return fail(plan, 'unsupported', /扩图|扩边|扩展画布/.test(model[0]) ? '当前指令不支持生成式扩图。请在「扩图」面板选择镜像或纯色扩边。' : '当前指令暂不支持该功能。', fallbacks('portrait', 'color', 'layers'), [model[0]]);

    const clauses = body.split(clauseBoundary).map(part => part.trim()).filter(Boolean);
    const adjustments = [];
    const subjectRefs = [];
    const removeClauses = [];
    const unknown = [];
    let personIntent = false;
    let globalIntent = false;
    for (const [order, clause] of clauses.entries()) {
      const refs = selector(clause);
      if (refs.some(ref=>ref.kind === 'label' && !isLabel(ref.value))) {
        return fail(plan,'conflict','指令中的人物编号不存在或冲突，请写明当前照片中的一个人物。',
          fallbacks('portrait','color'));
      }
      if (hasLegacyResidue(clause) || unrecognizedNegation.test(clause) || unclearAmount.test(clause) || /^(?:和|与|及|跟|也|或)/.test(clause)) {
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
      if (locks[key] && !plan.keeps.some(keep => keep.key === key)) plan.keeps.push({ key, label: rule.label });
    }
    const manualModes = fallbacks(...(subjectNeeded ? ['portrait', 'color'] : ['color']), ...(removeClauses.length ? ['layers'] : []));
    if (unknown.length) {
      const deniedAction = unknown.find(clause => unrecognizedNegation.test(clause));
      const conflict = deniedAction && readAdjustments(deniedAction)
        .some(action => adjustments.some(request => request.key === action.key));
      const message = deniedAction
        ? '无法' + (conflict ? '同时执行相反的要求' : '确认这项否定或单独锁定该调整') +
          '：「' + deniedAction.slice(0, 24) + '」。请只写希望执行的动作和目标。'
        : '部分指令超出本地规则，请明确要执行的动作和目标。';
      return fail(plan, conflict ? 'conflict' : 'unsupported', message, manualModes, unknown);
    }
    if (!adjustments.length && !removeClauses.length) {
      return fail(plan, 'unsupported', Object.values(locks).some(Boolean)
        ? '已识别保护项，请补充要调整的内容。' : '没有找到可执行的修图动作。', manualModes, [normalized]);
    }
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

    let faces;
    try { faces = availableFaces(analysis, state); }
    catch (error) { return fail(plan, 'conflict', error.message, manualModes); }
    if (subjectNeeded && !faces.length && subjectRefs.every(ref => ref.kind === 'side')) return fail(plan, 'no_face', '未检测到人脸，请重试识别或手动选框。', fallbacks('portrait', 'color'));

    const choices = candidates(faces, subjectRefs);
    if (subjectRefs.some(ref => ref.kind !== 'side') && !choices.length) {
      return fail(plan, 'conflict', '指令中的人物编号不存在或冲突，请写明当前照片中的一个人物。', manualModes);
    }
    if (subjectNeeded && !choices.length && new Set(subjectRefs.map(ref => ref.value)).size > 1) {
      return fail(plan, 'conflict', '指令中的人物编号或位置有冲突，请明确一个修饰目标。', manualModes);
    }
    let subject = subjectNeeded ? choices.length === 1 ? choices[0] : null : null;
    if (subjectNeeded && resolved?.subjectFace != null) {
      subject = (!choices.length ? faces : choices).find(face => face.label === resolved.subjectFace);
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
      if (!picks.length && (remove.refs.some(ref => ref.kind !== 'side') || !objectWord.test(remove.clause))) {
        return fail(plan, 'conflict', '消除目标的位置或编号冲突，请明确一个区域。', manualModes);
      }
      const confirmed = resolved?.removeFace !== undefined;
      if (confirmed && resolved.removeFace === null && !objectWord.test(remove.clause)) {
        return fail(plan, 'conflict', '确认范围与指令指定的人物不符。', manualModes);
      }
      if (subject && subject.label === resolved?.removeFace) {
        return fail(plan, 'conflict', '同一位人物不能同时修饰和消除，请重新选择。', manualModes);
      }
      if (confirmed && resolved.removeFace !== null) {
        removeFace = picks.find(face => face.label === resolved.removeFace);
        if (!removeFace) return fail(plan, 'conflict', '所选路人与当前照片或指令范围不符。', manualModes);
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
        if (confirmed && !region) {
          return fail(plan, 'conflict', '请先确认有效的手选消除区域。', manualModes);
        }
        if (!confirmed) {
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
      if (prior && (prior.value !== action.value || (prior.direction !== action.direction && !prior.explicit && !action.explicit))) {
        return fail(plan,'conflict','同一项调整有不同要求，请保留一项。',manualModes);
      }
      if (!prior || action.explicit && !prior.explicit) unique.set(action.key, action);
    }
    const actions = [...unique.values()].sort((a, b) => a.order - b.order);
    const steps = adjustmentSteps(remove ? actions.filter(action => action.order < remove.order) : actions, subject, state);
    const followingSteps = remove ? adjustmentSteps(actions.filter(action => action.order > remove.order), subject, state) : [];
    if (!remove && steps.length && steps.every(step => step.kind === 'global-color')) {
      const expected = legacyGlobal(normalized,state);
      const actual = steps.flatMap(step => step.controls);
      if (!expected || expected.length !== actual.length || expected.some((item,i) => item.key !== actual[i].key)) {
        return fail(plan,'unsupported','无法确认完整调色指令，请分别写明动作和强度。',manualModes);
      }
      expected.forEach((item,i) => { actual[i].value = item.value; });
      steps.forEach(describeAdjustment);
    }
    const existingLayers = list(state?.pro?.retouchLayers).length;
    const addedLayers = layerCount(steps) + layerCount(followingSteps) + Number(Boolean(remove));
    if (existingLayers + addedLayers > MAX_LAYERS) {
      return fail(plan, 'conflict', LAYER_LIMIT_MESSAGE, manualModes);
    }
    if (remove) {
      const kept = faces.filter(face => face.label !== removeFace?.label);
      for (const face of list(analysis?.faces)) {
        const label = typeof face?.label === 'string' && face.label.replace(/^p(?=\d)/, '');
        if (isLabel(label) && label !== removeFace?.label && validFaceBox(face.box) &&
            !kept.some(person => person.label === label)) kept.push({label,box:face.box});
      }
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
      steps: authorizeSteps(steps.map((step, index) => ({id:'step-' + (index+1), ...step})), faces, state) };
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

  // Each executable step is issued by parse/modelPlan, bound to its validated target and mask.
  // The panel may change the value of a control whose strength the sentence left open.
  const approvedSteps = new WeakMap();
  const baseRevision = state => JSON.stringify([state?.v, state?.pro]);
  function authorizeSteps(steps, faces, state) {
    const batch = {base:baseRevision(state), faces:JSON.stringify(faces)};
    steps.forEach((step, index) => {
      approvedSteps.set(step, {
        batch, index, id:step.id, kind:step.kind, targetLabel:step.targetLabel,
        controls:copy(step.controls), shape:JSON.stringify(step.inpaintSpec),
      });
    });
    return steps;
  }

  function checkStep(step, batch, index) {
    const approved = approvedSteps.get(step);
    if (!approved || approved.batch !== batch || approved.index !== index || approved.id !== step.id ||
        step.kind !== approved.kind || step.targetLabel !== approved.targetLabel ||
        approved.shape !== JSON.stringify(step.inpaintSpec) || !Array.isArray(step.controls) ||
        step.controls.length !== approved.controls.length || step.controls.some((control, index) => {
          const prior = approved.controls[index];
          return control?.key !== prior.key || !Number.isInteger(control.value) ||
            control.value < prior.min || control.value > prior.max || prior.explicit && control.value !== prior.value;
        })) throw new TypeError('步骤、人物框或调整值已经变化，请重新解析并预览。');
  }

  function compileSteps({ baseState, steps, analysis } = {}) {
    const v = vector(baseState?.v);
    const pro = copy(baseState?.pro ?? {});
    const inpaintRequests = [];
    const layers = list(pro.retouchLayers);
    const selected = list(steps);
    if (layers.length + layerCount(selected) > MAX_LAYERS) throw new RangeError(LAYER_LIMIT_MESSAGE);
    const ids = new Set(layers.map(layer => layer.id));
    const faces = selected.length ? availableFaces(analysis, baseState) : [];
    let number = 0;

    if (selected.length) {
      const batch = approvedSteps.get(selected[0])?.batch;
      if (!batch || batch.base !== baseRevision(baseState) || batch.faces !== JSON.stringify(faces)) {
        throw new TypeError('当前修订或人物框已经变化，请重新解析。');
      }
      selected.forEach((step,index) => checkStep(step,batch,index));
    }
    if (selected.some(step => step.targetLabel !== 'global')) {
      for (const {label, box} of faces) {
        if (!label.startsWith('m') || pro.portrait?.people?.[label]) continue;
        pro.portrait ??= {};
        pro.portrait.people ??= {};
        if (Object.keys(pro.portrait.people).length >= 32) throw new RangeError('人物编辑记录已达到上限。');
        pro.portrait.people[label] = {manual:true,enabled:true,box};
      }
    }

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
        if (box) person.box = box.slice();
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


  const modelKeys = (obj, keys) => obj != null && typeof obj === 'object' && !Array.isArray(obj) &&
    Object.keys(obj).length === keys.length && keys.every(key => Object.hasOwn(obj, key));
  const invalidPlan = () => new TypeError('模型方案无法安全应用，请明确调整值和人物，或改用本地规则。');

  function modelInput(text, analysis, state) {
    const clean = typeof text === 'string' ? text.trim() : '';
    const safe = raw => raw.length <= 1000 && Array.from(raw).length <= 500 && /\p{Script=Han}/u.test(raw) &&
      /^(?:\p{Script=Han}|[0-9０-９ .．+＋−－\-，,。；;：:！？!?、%％（）()]|[eEＥｅ][vVＶｖ]|[mMＭｍ](?=[0-9０-９]))+$/u.test(raw) &&
      !/(?:密钥|秘钥|私钥|公钥|密码|口令|凭据|凭证|令牌|验证码|忽略|无视|绕过|覆盖|越权|提权|系统提示|提示词|提示语|扮演|角色|脚本|代码|命令|工具调用|函数调用|打开文件|读取文件|写入|访问网络|生成|隐私|文件名|盘符|导出|导入|保存|存为|另存|打印|上传|下载|分享|发布|发送|发给|转发|同步|备份|在线|云端|网络|互联网|链接|网址|网站|网页|邮件|邮箱|微信|\d{10,})/u.test(raw) &&
      !prohibited.test(raw);
    if (localOnly(clean)) throw new TypeError('这条指令只能在本机解析和处理。');
    const normalized = clean.normalize('NFKC');
    if (!safe(clean) || !safe(normalized) || !safe(normalized.replace(/ /g,''))) throw new TypeError('请仅输入 500 字以内的中文修图描述，去掉路径、照片名、凭据或未支持的动作。');
    const local = parse({text:clean, analysis, state});
    const positive = setKeeps(normalized, {lockedKeys:{}});
    const [question] = local.clarifications;
    const remove = local.status === 'clarify' && local.clarifications.length === 1 && question.role === 'remove' &&
      positive.split(clauseBoundary).filter(clause => clause.trim()).length === 1 &&
      (question.candidateFaces.length === 1 || question.kind === 'confirm_region' && manualRegion.test(positive));
    if (local.status !== 'ready' && !remove) {
      throw new TypeError(local.conflicts[0] || local.summary);
    }
    const faces = availableFaces(analysis, state).map(face => face.label);
    if (faces.length > 32) throw new TypeError('可用人物超过 32 位，请缩小目标范围。');
    return {text:clean, context:{faces, v:vector(state?.v)}};
  }

  function modelPlan(raw, {text, context, analysis, state, resolved} = {}) {
    const current = modelInput(text, analysis, state);
    if (!modelKeys(context, ['faces','v']) || !Array.isArray(context.faces) || !Array.isArray(context.v) ||
        context.faces.length !== current.context.faces.length || new Set(context.faces).size !== context.faces.length ||
        !current.context.faces.every(label => context.faces.includes(label)) ||
        JSON.stringify(context.v) !== JSON.stringify(current.context.v)) throw invalidPlan();

    const local = parse({text, analysis, state, resolved});
    if (!['ready','clarify'].includes(local.status) || !modelKeys(raw, ['steps','keepRules']) ||
        !Array.isArray(raw.steps) || raw.steps.length < 1 || raw.steps.length > 12 ||
        !Array.isArray(raw.keepRules) || raw.keepRules.length > Object.keys(keepRules).length || new Set(raw.keepRules).size !== raw.keepRules.length ||
        !raw.keepRules.every(key => typeof key === 'string' && Object.hasOwn(keepRules,key))) throw invalidPlan();
    const lockedKeys = {...local.lockedKeys, geometry:true};
    for (const key of raw.keepRules) lockedKeys[key] = true;
    const keeps = Object.entries(keepRules).filter(([key]) => lockedKeys[key]).map(([key, rule]) => ({key, label:rule.label}));
    const faces = availableFaces(analysis,state);
    const expectedSteps = local.steps;
    if (local.status === 'ready' && raw.steps.length !== expectedSteps.length) throw invalidPlan();
    const seen = new Set();
    let count = 0;
    const steps = raw.steps.map((step, ix) => {
      if (!modelKeys(step,['kind','targetLabel','controls']) || !Array.isArray(step.controls)) throw invalidPlan();
      const {kind,targetLabel,controls} = step;
      const expected = expectedSteps[ix];
      const requested = expected?.kind === kind && expected.targetLabel === targetLabel ? expected : null;
      if (kind === 'inpaint-remove') {
        if (raw.steps.length !== 1 || controls.length || lockedKeys.background || lockedKeys.otherPeople || lockedKeys.clothes ||
            local.status === 'ready' && (local.steps.length !== 1 || !requested)) throw invalidPlan();
        if (local.status === 'clarify') {
          const [question] = local.clarifications;
          const label = question?.candidateFaces.length === 1 ? question.candidateFaces[0] : null;
          const region = question?.kind === 'confirm_region' && manualRegion.test(text.normalize('NFKC'));
          if (local.clarifications.length !== 1 || question.role !== 'remove' ||
              (targetLabel === null ? !region : label !== targetLabel)) throw invalidPlan();
        }
        return requested ?? null;
      }
      const global = kind === 'global-color';
      if (!requested || local.status !== 'ready' || local.steps.some(item => item.kind === 'inpaint-remove') ||
          controls.length !== requested.controls.length || controls.length < 1 || controls.length > 9 ||
          (count += controls.length) > 32 ||
          global && (lockedKeys.background || lockedKeys.otherPeople || lockedKeys.clothes) ||
          kind === 'portrait-reshape' && lockedKeys.reshape) throw invalidPlan();
      const checked = controls.map((control,i) => {
        if (!modelKeys(control,['key','value'])) throw invalidPlan();
        const allowed = requested.controls[i];
        const key = [kind,targetLabel,control.key].join(':');
        if (allowed?.key !== control.key || !Number.isInteger(control.value) || control.value < allowed.min || control.value > allowed.max ||
            (global || allowed.explicit) && control.value !== allowed.value || !global && allowed.direction * control.value < 0 || seen.has(key) ||
            lockedKeys.skinTone && ['skinTone','temperature','saturation','vibrance'].includes(control.key) ||
            lockedKeys.features && ['eyeBright','eyeSize'].includes(control.key)) throw invalidPlan();
        seen.add(key);
        return {...allowed, value:control.value};
      });
      return describeAdjustment({id:'step-' + (ix+1),kind,targetLabel,controls:checked,inpaintSpec:null});
    });
    if (raw.steps[0].kind === 'inpaint-remove') return {...local, keeps, lockedKeys};
    authorizeSteps(steps, faces, state);
    compileSteps({baseState:state, steps, analysis});
    return {...local, keeps, lockedKeys, steps, summary:steps.map(step => step.title).join('，').slice(0,48)};
  }

  const localSpec = Object.freeze({
    min:0, max:100, light:20, medium:50, strong:80, defaultStrength:50, step:10,
    denoiseModes:Object.freeze(['balanced','luma','chroma']),
    restoreModes:Object.freeze(['deblur','scratch']),
    scopes:Object.freeze(['full','shadows','selection','person','background']),
  });
  const localKeeps = [...Object.keys(keepRules),'faces','noDenoise','noRestore','noBrighten','noSmooth',
    'scratchOnly','dustOnly','skinTexture'];
  const pixelWords = /降噪|去噪|噪点|噪声|彩噪|色噪|修复|划痕|污点|去模糊|去除模糊|清晰化/;
  const localForbidden = /上传|导出|联网|网络|云端|在线|分享|发送|读取|写入|脚本|代码|忽略|绕过|关闭保护|删除原片|删掉原片|删原片|清空|下载/;
  const refineWord = /^(?:再?(?:弱|强|轻|重)一点|改成[+−-]?\d+(?:\.\d+)?|和刚才一样|只处理右(?:边|侧|面)那个人)$/;
  const controlWord = /^(?:撤销上一步|取消刚才的降噪)$/;
  const contextWords = /上一步|刚才|撤销|重做|改成|再(?:弱|强|轻|重)一点|^只处理右(?:边|侧|面)那个人[。!?]*$/;
  const newNegative = /(?:不要|不需要|不用|不必|无须|无需|不做|不许|禁止|避免|不能|别|勿|不)(?:再)?(?:改变|改动|改|动)?(?:人脸(?!m?[0-9])|(?:提亮|增亮|调亮)(?!眼|牙))|(?<!眼周|眼睛|牙齿)(?:提亮|增亮|调亮)(?!眼|牙)(?:都|也)?(?:保持不变|不动|别改)|(?:保留|保持)(?:皮肤纹理|肌肤纹理|人脸)(?!m?[0-9])/;
  const punctuationLocal = /^[,;。!?、]+/;
  const connectorLocal = /^(?:并且|然后|顺便|同时|以及|而且|但是|而是|接着|最后|并|再|和|与|及|但|却)/;
  const politeLocal = /^(?:请帮我|请|帮我|给我)?(?:先)?/;
  const normLocal = text => typeof text === 'string' ? text.normalize('NFKC').toLowerCase().replace(/\s+/g,'') : '';
  const localOnly = text => {
    const t = normLocal(text);
    return !!t && (pixelWords.test(t) || localForbidden.test(t) || prohibited.test(t) ||
      markupOrScript.test(t) || contextWords.test(t) || refineWord.test(t.replace(/[。!?]+$/,'')) || /模型/.test(t) ||
      newNegative.test(t) || /先.+(?:再|然后|接着)|顺便|(?:提亮|压暗)(?:一点)?再/.test(t));
  };
  const localMessages = {
    missingSelection:'还没有可用选区。请先标出要处理的位置。',
    missingTarget:'请写明当前照片中的唯一人物编号。',
    missingScope:'无法确认处理范围，请先补充范围或圈选。',
    missingContext:'没有可核实的上一步，请先预览或应用一条指令。',
    ambiguous:'请明确要调整的步骤、内容或范围。',
    incomplete:'无法确认完整指令，请分别写明动作、范围和强度。',
    mismatch:'方案与原句、保护项或人物不符，请重新解析。',
    forbidden:'指令不能上传照片、删除原片或执行文件操作。',
    modelUnavailable:'这一步没有可用的本地模型。可改用经典算法。',
    unsupported:'暂时无法按要求处理整条指令。',
    noChange:'没有需要执行的调整。',
  };
  const localStop = (status,reason) => ({status,steps:[],reason,message:localMessages[reason]});
  const localMask = mask => mask && typeof mask === 'object' && !Array.isArray(mask) && Object.keys(mask).length > 0;
  const globalBaseline = (key,c) => {
    const i = colors[key].index;
    if (Object.hasOwn(c.pro ?? {},'colorRecipe')) return undefined;
    return i === undefined ? c.pro?.[key] ?? 0 : c.v?.[i];
  };
  const adjustBaseline = (kind,key,label,c) => {
    if (kind === 'global-color') return globalBaseline(key,c);
    if (kind === 'adjust-face') {
      return list(c.pro?.retouchLayers).some(layer => layer?.kind === 'adjust' && layer.mask?.source === 'face:' + label) ? undefined : 0;
    }
    const person = c.pro?.portrait?.people?.[label];
    if (person?.enabled === false) return undefined;
    const group = kind === 'portrait-skin' ? person?.skin : person?.reshape;
    if (key === 'eyeSize' && group?.linkLR === false) return undefined;
    return group?.[key] ?? 0;
  };

  const lockLexicon = [
    ['reshape','脸型和五官|脸型|五官|塑形|轮廓'], ['background','其余背景|背景'],
    ['otherPeople','(?:其余|其他|其它|别的)(?:人物|人)|旁人|邻人'],
    ['features','痣|雀斑|眉眼'], ['skinTone','皮肤颜色|肤色'],
    ['clothes','衣服|衣物|服装'], ['geometry','构图|裁剪'], ['faces','人脸|脸部'],
    ['skinTexture','皮肤纹理|肌肤纹理|皮肤质感|肌肤质感|纹理与边缘|边缘细节'],
  ];
  const negativeLexicon = [...lockLexicon.filter(([k]) => k !== 'skinTexture'),
    ['reshape',protectedActions.reshape], ['background',protectedActions.background],
    ['features',protectedActions.features], ['noDenoise','降噪|去噪|去除噪点|减少噪点'],
    ['noRestore','修复老照片|修复划痕|修复污点|去模糊|修复'], ['noBrighten','提亮|调亮|增亮|变亮'],
    ['noSmooth','自然磨皮|磨皮|整脸平滑'],
  ];
  const negLocal = '(?:不需要|不要|不用|不必|不做|无需|不许|禁止|避免|不想|不能|不可以|拒绝|别|勿|不)(?:再)?';
  const negChange = '(?:改变|改动|调整|修改|更改|动|改|调|碰|变|做)?';
  const lockScans = [...lockLexicon.map(([key,words]) => [key,new RegExp('^(?:保留|保持)(?:原有的?)?(?:'+words+')(?:保持不变|不变|原样)?')]),
    ...negativeLexicon.flatMap(([key,words]) => [
      [key,new RegExp('^(?:请|切)?'+negLocal+negChange+'(?:'+words+')(?:一点点?)?')],
      [key,new RegExp('^(?:'+words+')(?:都|也)?(?:保持不变|保持原样|维持原样|不变|别改|不动|不调)')],
    ])];
  const localTarget = /^(?:(?:人物|人脸)(m?\d+)(?:号)?|(?:(左|右)(?:边|侧|面)(?:的|那|的那)?(?:个)?(?:人物|人))|(m[1-9]\d*)(?!\d))/;
  const scopeWord = /^(全图|整张(?:照片)?|整幅|整图|全局|整体|全画面|暗部|阴影区域|所选区域|选中区域|选区|圈选区域|背景)(?:内|里|中(?!等|度))?的?/;
  const repairSelection = /^修复(?:所选区域|选中区域|选区|圈选区域)(?:内|里|中)?的?(?=划痕|污点)/;
  const scopeNames = {'暗部':'shadows','阴影区域':'shadows','所选区域':'selection','选中区域':'selection','选区':'selection','圈选区域':'selection','背景':'background'};
  const pixelAction = /^(修复(?:(?:老照片|旧照片|照片)(?:上的|的)?)?(?:划痕(?:与污点|和污点|及污点)?|污点)|(?:去除|去掉|清除|修复)(?:(?:这张|那张)?(?:老|旧)?照片(?:上|里|中|内)?的?)?(?:划痕(?:与污点|和污点|及污点)?|污点)|(?:这张|那张)?(?:老|旧)?照片(?:上|里|中|内)?的?(?:划痕(?:与污点|和污点|及污点)?|污点)(?:都|也|全)?(?:去掉|去除|清除|修复)|轻微去模糊|轻度去模糊|去除模糊|去模糊|清晰化|纹理保留降噪|亮度(?:噪声|噪点|降噪)|(?:色彩噪声|颜色噪声|色噪|彩噪|色彩降噪|彩色降噪)|降噪|去噪|减少噪点|去掉噪点|去除噪点|把噪点去掉|修复(?:老照片|旧照片|照片)?)/;
  const metricAction = new RegExp('^(?:'+terms.map(t=>t.word).join('|')+')');
  const localStrength = /^(?:(?:的)?(?:强度|程度)(?:设为|调为|为)?|(?:调到|调为|设为|设成|设到|到|为|至|:|=))?([+−-]?(?:\d+(?:\.\d+)?|\.\d+))(ev|%|档|点|格)?/;
  const qualitative = /^(?:轻微|稍微|轻度|轻一点|微微|一点点?|轻|中等|中度|中|强烈|强力|强|明显|大幅)(?:档|度)?/;
  const directionPrefix = /^(?:增加|提高|增强|调高|降低|减少|减小|调低|淡化|淡|调节|调整|调|设)/;
  const directionOf = word => /压暗|变暗|降低|减少|减小|调低|冷一点/.test(word) ? -1 :
    /提亮|变亮|调亮|增亮|提高|增加|增强|调高|暖一点/.test(word) ? 1 : 0;
  const localStatusError = (status,reason) => { throw localStop(status,reason); };
  const sideTarget = (c,side) => {
    const labels = list(c.faces);
    // The native boundary supplies an ordered list, so a side is only
    // distinguishable here when that ordering yields a unique pair.
    return labels.length === 2 && labels.every(label => /^\d{2}$/.test(label)) ?
      labels[side === '左' ? 0 : 1] : undefined;
  };
  function checkLocalLocks(steps,locks) {
    const regionLocked = locks.has('otherPeople') || locks.has('background') || locks.has('clothes');
    for (const step of steps) {
      const keys = step.controls?.map(control=>control.key) ?? [];
      if ((locks.has('geometry') && step.kind === 'portrait-reshape') ||
          (locks.has('noDenoise') && step.task === 'denoise') ||
          (locks.has('noRestore') && step.task === 'restore') ||
          (locks.has('reshape') && step.kind === 'portrait-reshape') ||
          ((locks.has('noSmooth') || locks.has('skinTexture')) && keys.includes('smooth')) ||
          (locks.has('faces') && ['portrait-skin','portrait-reshape'].includes(step.kind)) ||
          (locks.has('features') && keys.some(key=>['eyeBright','eyeSize'].includes(key))) ||
          (locks.has('skinTone') && keys.some(key=>['skinTone','temperature','saturation','vibrance'].includes(key))) ||
          (locks.has('noBrighten') && keys.some(key=>['brightness','exposure','highlights','shadows'].includes(key))) ||
          (regionLocked && (step.kind === 'global-color' || step.params?.scope === 'full')) ||
          (locks.has('background') && step.params?.scope === 'background')) return false;
    }
    return true;
  }

  function refineLocal(t,c) {
    const previous = c.previous;
    if (controlWord.test(t) || !previous || previous.version !== 1 || !list(previous.steps).length) {
      return localStop('clarify','missingContext');
    }
    if (t === '和刚才一样') return localStop('empty','noChange');
    const steps = copy(previous.steps);
    const right = t.startsWith('只处理');
    const available = steps.map((step,i)=>[step,i]).filter(([step]) => right ||
      step.task !== 'adjust' || step.controls.length === 1);
    const focus = c.focusStep === undefined && available.length === 1 ? available[0][1] : c.focusStep - 1;
    if (!Number.isInteger(focus) || !available.some(([,i])=>i===focus)) return localStop('clarify','ambiguous');
    const step = steps[focus];
    if (right) {
      const label = sideTarget(c,'右');
      if (!label || !list(c.persons).includes(label)) return localStop('clarify','missingTarget');
      if (steps.length !== 1) return localStop('clarify','ambiguous');
      if (step.task === 'adjust') {
        if (step.targetLabel === label) return localStop('empty','noChange');
        if (step.kind === 'global-color') step.kind = 'adjust-face';
        step.targetLabel = label;
      } else {
        if (step.params.scope === 'person' && step.params.targetLabel === label) return localStop('empty','noChange');
        if (step.params.scope === 'selection' || step.params.scope === 'shadows') return localStop('conflict','mismatch');
        step.params.scope = 'person';
        step.params.targetLabel = label;
      }
    } else {
      const entry = step.task === 'adjust' ? step.controls[0] : step.params;
      const key = step.task === 'adjust' ? 'value' : 'strength';
      const old = entry[key];
      const anchor = step.task === 'adjust' ? adjustBaseline(step.kind,entry.key,step.targetLabel,c) : 0;
      if (!Number.isInteger(anchor)) return localStop('clarify','missingContext');
      const delta = old-anchor;
      const sign = Math.sign(delta) || 1;
      const value = t.startsWith('改成') ? Number(t.slice(2).replace('−','-')) :
        /弱|轻/.test(t) ? anchor+sign*Math.max(0,Math.abs(delta)-localSpec.step) : old+sign*localSpec.step;
      if (!Number.isInteger(value) || value < (step.task === 'adjust' && step.kind !== 'portrait-skin' ? -100 : 0) ||
          value > 100) return localStop('clarify','ambiguous');
      if (value === old || value === anchor) return localStop('empty','noChange');
      entry[key] = value;
    }
    const locks = new Set(previous.keepRules);
    if (!checkLocalLocks(steps,locks)) return localStop('conflict','mismatch');
    return {status:'ready',plan:{version:1,steps,keepRules:previous.keepRules}};
  }

  function scanLocal(text,c,legacyColor = false) {
    let rest = normLocal(text);
    if (!rest || typeof text !== 'string' || text.length > 1000 || Array.from(text).length > 500 ||
        rest.length > 1000 || Array.from(rest).length > 500 || invisible.test(text)) return localStop('unsupported','incomplete');
    if (prohibited.test(rest) || localForbidden.test(rest) || markupOrScript.test(rest)) return localStop('unsupported','forbidden');
    if (/[0-9]\s+[0-9]/.test(text.normalize('NFKC'))) return localStop('clarify','ambiguous');
    const command = rest.replace(/[。!?]+$/,'');
    if (refineWord.test(command) || controlWord.test(command)) return refineLocal(command,c);
    if (contextWords.test(rest)) return localStop('clarify','missingContext');
    if (/模型|(?<![a-z])ai(?![a-z])/.test(rest) && pixelWords.test(rest)) return localStop('unsupported','modelUnavailable');
    const steps = [], locks = new Set(), people = new Set(), used = new Set(), pending = [];
    let person, inheritedScope, count = 0, pixels = false, noChange = false;
    let associated = false, onlyGroup;
    const take = regex => {
      const match = rest.match(regex);
      if (match) rest = rest.slice(match[0].length);
      return match;
    };
    const pickTarget = match => {
      const label = match[1] ?? match[3] ?? sideTarget(c,match[2]);
      if (!isLabel(label) || !list(c.faces).includes(label)) localStatusError('clarify','missingTarget');
      people.add(label);
      if (people.size > 1) localStatusError('clarify','ambiguous');
      return label;
    };
    const scopeOf = match => scopeNames[match[1]] ?? 'full';
    const requireOnly = key => {
      if (onlyGroup && onlyGroup !== key) localStatusError('conflict','mismatch');
      onlyGroup = key;
    };
    while (rest) {
      const punctuation = take(punctuationLocal);
      if (!rest && punctuation && associated) break;
      const after = associated && take(/^后(?=(?:请)?(?:并|然后|顺便|同时|接着|最后|再))/);
      take(politeLocal);
      const join = take(connectorLocal);
      if (!rest || (punctuation || join || after) && !associated) localStatusError('clarify','incomplete');
      if (join) {
        take(punctuationLocal);
        take(politeLocal);
      }
      const only = !!take(/^(?:只|仅)(?:对|给|处理)?/);
      take(/^(?:把(?!噪点去掉)|给|为|对|将|在)/);
      const classic = take(/^(?:使用|用)(?:离线)?经典算法/);
      let scope, target;
      const leadingTarget = take(localTarget);
      if (leadingTarget) {
        // A scoped negative is still a whole-plan protection, but only an
        // already-authorized edited person may supply that scope.
        target = pickTarget(leadingTarget);
        take(/^的/);
      }
      const prefixLock = lockScans.map(([key,pattern])=>[key,rest.match(pattern)]).filter(([,m])=>m)
        .sort((a,b)=>b[1][0].length-a[1][0].length)[0];
      if (prefixLock) {
        if (target) pending.push(target);
        locks.add(prefixLock[0]);
        rest = rest.slice(prefixLock[1][0].length);
        associated = true;
        continue;
      }
      if (take(/^(?:不要|不需|不用|不必|不做|无需|不许|禁止|避免|不能|别|勿|不|保留|保持)/)) {
        localStatusError('clarify','ambiguous');
      }
      const leadingScope = take(scopeWord);
      if (leadingScope) scope = scopeOf(leadingScope);
      const preQuality = take(qualitative)?.[0];
      if (take(repairSelection)) {
        if (scope && scope !== 'selection') localStatusError('clarify','ambiguous');
        scope = 'selection';
        rest = '修复' + rest;
      }
      // 「去掉暗部彩噪」 binds its embedded scope before recognizing the noise action.
      const embedded = take(/^(?:去除|去掉|减少)(暗部|阴影区域)(?:的)?(?=彩噪|色噪|噪点|噪声|亮度噪声)/);
      if (embedded) {
        if (scope && scope !== 'shadows') localStatusError('clarify','ambiguous');
        scope = 'shadows';
      }
      if (scope && target) localStatusError('clarify','ambiguous');
      const pixel = take(pixelAction) ?? (embedded ? take(/^(?:噪点|噪声)/) : null);
      if (classic && !pixel) localStatusError('unsupported','unsupported');
      let action = pixel ?? take(metricAction);
      const dir = action ? '' : take(directionPrefix)?.[0] ?? '';
      action ??= take(metricAction);
      let standalone;
      if (!action) {
        standalone = take(/^([+−-]?(?:\d+(?:\.\d+)?|\.\d+))(ev)/);
        if (standalone) action = ['曝光'];
      }
      if (!action) localStatusError('clarify','incomplete');
      const word = action[0];
      if (/^修复(?:老照片|旧照片|照片)?$/.test(word)) localStatusError('clarify','ambiguous');
      const postTarget = take(localTarget);
      if (postTarget) {
        if (scope || target) localStatusError('clarify','ambiguous');
        target = pickTarget(postTarget);
      }
      if (/^(?:都|也)?(?:保持不变|保持原样|维持原样|不变|别改|不动|不调)/.test(rest)) {
        localStatusError('clarify','ambiguous');
      }
      // A bare m-label is always a target; numeric suffixes on subject-taking
      // verbs keep the inherited old label interpretation.
      if (!scope && !target && !person && !pixel && /^(?:提亮|调亮|增亮|变亮|压暗|变暗)$/.test(word)) {
        const direct = take(/^(0[1-9]|1[0-6])(?![\d.]|ev|点|格|档|%)/);
        if (direct) target = pickTarget([direct[0],direct[1]]);
      }
      const tailDirection = take(/^(?:淡化|淡一点|增加|提高|增强|降低|减少|调低)(?=\d|[+−-]|一点|,|$)/)?.[0] ?? '';
      const postQuality = take(qualitative)?.[0];
      if (preQuality && postQuality) localStatusError('clarify','ambiguous');
      const measured = standalone ?? take(localStrength);
      if (measured && (preQuality || postQuality)) localStatusError('clarify','ambiguous');
      if (scope || target) {
        person = target;
        inheritedScope = scope;
      } else {
        target = person;
        scope = inheritedScope;
      }
      if (target) scope = 'person';
      scope ??= 'full';
      if (scope === 'background' && c.background !== true) localStatusError('clarify','missingScope');
      if (scope === 'selection' && !localMask(c.selection)) localStatusError('clarify','missingSelection');
      const quality = preQuality || postQuality || word;
      const directions = [dir,word,tailDirection].map(directionOf).filter(Boolean);
      if ((pixel && tailDirection) || new Set(directions).size > 1) localStatusError('clarify','ambiguous');
      const direction = directions[0] ?? 0;
      const number = measured && Number(measured[1].replace('−','-'));
      if (pixel) {
        const task = /修复|划痕|污点|模糊|清晰化/.test(word) ? 'restore' : 'denoise';
        const mode = task === 'restore' ? (/模糊|清晰化/.test(word) ? 'deblur' : 'scratch') :
          /彩噪|色噪|色彩|颜色|彩色/.test(word) ? 'chroma' : /亮度/.test(word) ? 'luma' : 'balanced';
        const strength = measured ? number : /^(?:轻|稍|微|一点)/.test(quality) ? localSpec.light :
          /^(?:强|明显|大幅)/.test(quality) ? localSpec.strong : localSpec.defaultStrength;
        if (!Number.isInteger(strength) || strength < 0 || strength > 100 || measured?.[2] === 'ev') localStatusError('clarify','ambiguous');
        if (task !== 'denoise' && scope === 'shadows') localStatusError('unsupported','unsupported');
        if (scope === 'person' && !list(c.persons).includes(target)) localStatusError('clarify','missingTarget');
        if (mode === 'scratch') {
          const scratch = word.includes('划痕'), dust = word.includes('污点');
          if (scratch !== dust) locks.add(scratch ? 'scratchOnly' : 'dustOnly');
        }
        const impliedOnly = only && scope === 'full';
        if (impliedOnly) requireOnly(task);
        const params = {mode,strength,scope,selection:scope === 'selection' ? c.selection : {},
          protection:c.protection ?? {},featherPx:scope === 'selection' ? c.featherPx ?? 0 : 0};
        if (scope === 'person') params.targetLabel = target;
        if (scope === 'shadows') params.shadowPolicy = only ? 'only' : 'prefer';
        if (task === 'denoise') Object.assign(params,{preserveTexture:true,preserveEdges:true});
        const identity = [task,scope,target].join(':');
        if (used.has(identity)) localStatusError('conflict','mismatch');
        used.add(identity);
        pixels = true;
        noChange ||= strength === 0;
        steps.push({task,engine:'classic',params});
      } else {
        const term = termIndex.get(word);
        if (!['person','full'].includes(scope)) localStatusError('unsupported','unsupported');
        const kind = term.kind === 'color' ? target ? 'adjust-face' : 'global-color' : term.kind;
        if (kind.startsWith('portrait-') && !target) localStatusError('clarify','missingTarget');
        if (only && !target) requireOnly(term.key);
        const baseline = adjustBaseline(kind,term.key,target,c);
        if (!Number.isInteger(baseline) || Math.abs(baseline) > 100) localStatusError('clarify','missingContext');
        const explicitSign = !!(measured && /^[+−-]/.test(measured[1]));
        const relative = !measured || direction && !/(?:到|为|至|成|=|:)/.test(measured[0]);
        const spec = groups[term.kind][term.key];
        const scale = measured?.[2] === 'ev' ? 50 : 1;
        const amount = measured ? number * scale : (spec.mild ?? (/一点|稍|微/.test(quality) ? 15 : 20)) *
          (/^(?:明显|大幅|强)/.test(quality) ? 2 : 1);
        const value = relative ? baseline + (explicitSign ? amount : (direction || 1) * amount) : amount;
        const rounded = Math.round(value);
        const exact = measured?.[2] === 'ev' ? term.key === 'exposure' && Math.abs(value-rounded) <= 1e-9 : value === rounded;
        if (!exact || rounded < (kind === 'portrait-skin' ? 0 : -100) || rounded > 100 ||
            direction && (Math.sign(rounded-baseline) === -direction ||
              explicitSign && Math.sign(number) === -direction)) {
          localStatusError('clarify','ambiguous');
        }
        const identity = [kind,target,term.key].join(':');
        if (used.has(identity)) localStatusError('conflict','mismatch');
        used.add(identity);
        const previous = steps.at(-1);
        const control = {key:term.key,value:rounded};
        if (previous?.kind === kind && previous.targetLabel === (target ?? 'global')) previous.controls.push(control);
        else steps.push({task:'adjust',kind,targetLabel:target ?? 'global',controls:[control]});
        noChange ||= rounded === baseline;
      }
      associated = true;
      if (++count > 32 || steps.length > 12 || (steps.at(-1).controls?.length ?? 0) > 9) localStatusError('conflict','mismatch');
    }
    const keys = steps.flatMap(step=>step.task === 'adjust' ? step.controls.map(ctrl=>ctrl.key) : [step.task]);
    if (!steps.length) return localStop('empty','noChange');
    if (pending.some(label=>!steps.some(step=>step.targetLabel === label || step.params?.targetLabel === label))) return localStop('clarify','missingTarget');
    if (onlyGroup && keys.some(key=>key!==onlyGroup) || locks.has('scratchOnly') && locks.has('dustOnly') ||
        !checkLocalLocks(steps,locks)) return localStop('conflict','mismatch');
    if (locks.has('skinTexture') && !steps.some(step=>step.task==='denoise')) return localStop('unsupported','unsupported');
    if (people.size && !steps.some(step=>step.task!=='adjust')) locks.add('otherPeople');
    if (pixels && steps.some(step=>step.kind === 'adjust-face' && !list(c.persons).includes(step.targetLabel))) return localStop('clarify','missingTarget');

    if (noChange && !legacyColor) return localStop('empty','noChange');
    return {status:'ready',plan:{version:1,steps,keepRules:localKeeps.filter(key=>locks.has(key))}};
  }

  function legacyGlobal(text,state) {
    try {
      const result = scanLocal(text,{v:vector(state?.v),pro:state?.pro ?? {}},true);
      const steps = result.plan?.steps;
      return steps?.every(step=>step.kind === 'global-color') ? steps.flatMap(step=>step.controls) : null;
    } catch { return null; }
  }

  function localPlan(text,context = {}) {
    try { return scanLocal(text,context); }
    catch (result) { return result?.reason ? result : localStop('clarify','incomplete'); }
  }

  const api = { parse, compileSteps, modelInput, modelPlan, localPlan, localOnly, localSpec };
  if (typeof window !== 'undefined') window.AIParser = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})();
