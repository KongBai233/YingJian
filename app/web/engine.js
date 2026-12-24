// 影简 · sRGB preview math shared with the v0.2 prototype. Full-size export is native.
(() => {
'use strict';
const ids = [0,5,2,9,6,7,1,8];
const names = ['亮度','色温','饱和度','','','对比度','高光','阴影','色调','曝光'];
const looks = {
  自然: [6,5,-4,0,0,5,-9,10,0,0],
  清透: [12,-10,-15,0,0,8,-14,18,0,0],
  暖调: [5,27,12,0,0,12,-8,6,6,0]
};
const zero = () => Array(10).fill(0);
const cap = (x, limit=100) => Math.round(Math.min(limit, Math.max(-limit,x)));
const val = (i,x) => i===9 ? (x/50).toFixed(2)+' EV' : String(x);
const pending = new Map();
let sequence = 0;
window.yjReply = (id, result, error) => {
  const r = pending.get(id);
  if (!r) return;
  pending.delete(id);
  if (error) r.reject(new Error(error));
  else r.resolve(result);
};
function call(op, data={}) {
  return new Promise((resolve,reject) => {
    const bridge = window.webkit?.messageHandlers?.yj;
    if (!bridge) throw new Error('请从「影简.app」打开工作台。');
    const id = String(++sequence);
    pending.set(id,{resolve,reject});
    try { bridge.postMessage({id,op,data}); }
    catch (e) { pending.delete(id); reject(e); }
  });
}

function pixels(img,limit=1600) {
  const w = img.naturalWidth, h = img.naturalHeight;
  if (!w || !h) throw new Error('这张照片没有可用的预览。');
  const k = Math.min(1,limit/Math.max(w,h));
  const c = document.createElement('canvas');
  c.width = Math.max(1, Math.round(w*k));
  c.height = Math.max(1, Math.round(h*k));
  try {
    const ctx = c.getContext('2d');
    ctx.drawImage(img,0,0,c.width,c.height);
    return ctx.getImageData(0,0,c.width,c.height);
  } finally { c.width = c.height = 1; }
}
async function decode(src,limit=1600) {
  if (!/^data:image\/(png|jpe?g);base64,/i.test(src)) throw new Error('无法识别照片预览格式。');
  const img = new Image();
  img.src = src;
  try { await img.decode(); return pixels(img,limit); }
  catch { throw new Error('预览读取失败，请尝试重新打开照片。'); }
}

function processColor(p,v) {
  const out = new ImageData(p.width,p.height), d = p.data, z = out.data;
  const bias=v[0]*.89, c=1+v[5]/100, s=1+v[2]/100, gain=2**(v[9]/50);
  const warm=v[1]*.55, tint=v[8]*.36, a=gain*c*s;
  const red=(warm+tint*.4)*s, green=tint*s, blue=(-warm+tint*.4)*s;
  const hi=v[6], lo=v[7];
  for(let j=0;j<d.length;j+=4){
    const r=d[j], g=d[j+1], b=d[j+2], y=.2126*r+.7152*g+.0722*b, t=y/255;
    const l=(y*gain-128)*c+128+bias*4*t*(1-t)+.84*(hi*t*t+lo*(1-t)*(1-t));
    z[j]=l+(r-y)*a+red;
    z[j+1]=l+(g-y)*a-green;
    z[j+2]=l+(b-y)*a+blue;
    z[j+3]=d[j+3];
  }
  return out;
}
function render(c,p,v) {
  if(c.width!==p.width) c.width=p.width;
  if(c.height!==p.height) c.height=p.height;
  c.getContext('2d').putImageData(ids.some(i=>v[i]) ? processColor(p,v) : p,0,0);
  return c;
}
function stats(p) {
  const d=p.data;
  let n=0,l=0,l2=0,w=0,k=0,s=0;
  for(let i=0;i<d.length;i+=4){
    if(d[i+3]<128) continue;
    const r=d[i],g=d[i+1],b=d[i+2],y=.2126*r+.7152*g+.0722*b;
    n++; l+=y; l2+=y*y; w+=r-b; k+=(r+b)*.5-g; s+=Math.max(r,g,b)-Math.min(r,g,b);
  }
  if(n<10) throw new Error('可见区域太小，请换一张照片。');
  return [l/n,Math.sqrt(Math.max(0,l2/n-(l/n)**2)),s/n,w/n,k/n];
}
function estimate(base,ref,range='color') {
  const a=stats(base), b=stats(ref), v=zero();
  if(range!=='color'){
    v[0]=cap((b[0]-a[0])*1.15,55);
    v[5]=cap((b[1]/Math.max(a[1],5)-1)*90,55);
  }
  if(range!=='light'){
    v[2]=cap((b[2]/Math.max(a[2],6)-1)*68,65);
    v[1]=cap((b[3]-a[3])*.72,65);
    v[8]=cap((b[4]-a[4])*1.4,55);
  }
  return v;
}
function layer(title,v,range='all',currentV=zero()) {
  const base=currentV.slice(), target=base.slice();
  for (const i of range==='color' ? [1,2,8] : range==='light' ? [0,5,9,6,7] : ids) target[i]=v[i];
  return {title,base,target,mix:100};
}
const blend=({base,target,mix})=>base.map((x,i)=>ids.includes(i)?cap(x+(target[i]-x)*mix/100):x);

const groupFields = {
  basic: ids.map(i => names[i]),
  tone: ['whites', 'blacks', 'vibrance'],
  curves: ['curves'],
  hsl: ['hsl'],
  detail: ['texture', 'clarity', 'sharpen', 'lumaNoise', 'chromaNoise', 'dehaze', 'grain', 'vignette'],
  lut: ['lut'],
};
const groups = Object.keys(groupFields);
const neutralCurve = [0, 64, 128, 192, 255];
const unsigned = new Set(['sharpen', 'lumaNoise', 'chromaNoise', 'grain']);
const object = value => !!value && typeof value === 'object' && !Array.isArray(value);
const exact = (value, keys) => object(value) && Object.keys(value).length === keys.length && keys.every(k => Object.hasOwn(value,k));
const array = (value, n, check) => Array.isArray(value) && value.length === n && Object.keys(value).length === n && value.every(check);
const integer = (value, min = -100, max = 100) => Number.isInteger(value) && value >= min && value <= max;
const validLut = value => exact(value, ['size','values']) && integer(value.size,2,65) &&
  array(value.values, 3 * value.size ** 3, n => Number.isFinite(n) && n >= 0 && n <= 1);
const comparable = value => JSON.stringify(value, (_, item) =>
  item && typeof item === 'object' && !Array.isArray(item)
    ? Object.fromEntries(Object.keys(item).sort().map(key => [key, item[key]]))
    : item);
const sameValue = (a, b) => a === b || comparable(a) === comparable(b);

const secretPattern = /(?:www\.|\b[a-z0-9-]+\.(?:com|net|org|cn|io|app|dev)\b|\beyJ[a-z0-9_-]{5,}\.[a-z0-9_-]+\.[a-z0-9_-]+|\bbearer\s+[a-z0-9._~+\/-]{8,}|\b(?:bearer|api[ _-]?key|access[ _-]?token|token|password|secret)\s*[=:]|\b(?:sk|gh[pousr]|github_pat|xox[baprs])[-_][a-z0-9_-]{8,}|\bAIza[a-z0-9_-]{30,}|\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|[a-z0-9+_=-]{40,})/iu;
const ignorableCodePoint = code => code === 0x00ad || code === 0x034f || code === 0x061c ||
  (code >= 0x115f && code <= 0x1160) || (code >= 0x17b4 && code <= 0x17b5) ||
  (code >= 0x180b && code <= 0x180f) || (code >= 0x200b && code <= 0x200f) ||
  (code >= 0x202a && code <= 0x202e) || (code >= 0x2060 && code <= 0x206f) ||
  (code >= 0xfe00 && code <= 0xfe0f) || code === 0xfeff || code === 0xe0001 ||
  (code >= 0xe0020 && code <= 0xe007f);
const hasUnsafeNameCodePoint = value => [...value].some(char => {
  const code = char.codePointAt(0);
  return /[\p{Cc}\p{Cf}\p{Cs}]/u.test(char) || ignorableCodePoint(code);
});

function cleanName(name) {
  if (typeof name !== 'string') throw Error('请填写有效的配方名称。');
  const trimmed = name.trim();
  if (![...trimmed].length || [...trimmed].length > 64)
    throw Error('配方名称无效，请使用普通名称。');
  for (const candidate of [name, name.normalize('NFKC')]) {
    const clean = candidate.trim();
    if (!clean || clean === '.' || clean === '..' ||
        hasUnsafeNameCodePoint(candidate) || /[\/\\:<>∕⁄⧵]/u.test(candidate) ||
        secretPattern.test(clean))
      throw Error('配方名称无效，请使用普通名称。');
  }
  return trimmed;
}
function checkGroup(key, value) {
  if (key === 'lut') return validLut(value);
  if (key === 'curves') return array(value,4,row => array(row,5,n => integer(n,0,255)));
  if (key === 'hsl') return array(value,8,row => array(row,3,n => integer(n)));
  const fields = groupFields[key];
  return exact(value,fields) && fields.every(k => integer(value[k],unsigned.has(k) ? 0 : -100));
}
function checkRecord(record) {
  if (!exact(record,['format','name','params'])) throw Error('配方字段不完整或包含额外数据。');
  const name = cleanName(record.name);
  const {format,params} = record;
  if (format === 'YJ-color-1' && checkGroup('basic',params)) return {format,name,params};
  if (format === 'YJ-color-2' && object(params)) {
    const keys = Object.keys(params);
    if (keys.length && keys.every(k => groups.includes(k) && checkGroup(k,params[k])))
      return {format,name,params:Object.fromEntries(groups.filter(k => Object.hasOwn(params,k)).map(k => [k,params[k]]))};
  }
  throw Error('配方格式无效，请选择有效的 YJ-color-1 或 YJ-color-2 文件。');
}
function unpack(record) {
  const look = checkRecord(record);
  const v = zero(), basic = look.format === 'YJ-color-1' ? look.params : look.params.basic;
  if (basic) for (const i of ids) v[i] = basic[names[i]];
  const entry = {name:look.name,v};
  if (look.format === 'YJ-color-2') entry.record = look;
  return entry;
}
function pack({name,v,record,format,params}) {
  if (format) return checkRecord({format,name,params});
  if (record) return checkRecord({...record,name});
  return checkRecord({format:'YJ-color-1',name,params:Object.fromEntries(ids.map(i => [names[i],v[i]]))});
}
const paramsOf = look => look.format === 'YJ-color-1' ? {basic:look.params} : look.params;
function projectGroup(step, group) {
  const pro = step.pro || {};
  if (group === 'basic') return Object.fromEntries(ids.map(i => [names[i],step.v[i]]));
  if (group === 'curves') return pro.curves || Array.from({length:4},() => neutralCurve.slice());
  if (group === 'hsl') return pro.hsl || Array.from({length:8},() => [0,0,0]);
  if (group === 'lut') return pro.lut && {size:pro.lut.size,values:pro.lut.values};
  return Object.fromEntries(groupFields[group].map(key => [key,pro[key] ?? 0]));
}
function recipe(name,step,selection) {
  const params = Object.fromEntries(groups.filter(k => selection.includes(k)).map(k => [k,projectGroup(step,k)]));
  return checkRecord(selection.length === 1 && selection[0] === 'basic'
    ? {format:'YJ-color-1',name,params:params.basic} : {format:'YJ-color-2',name,params});
}
const controlled = groups.slice(1).flatMap(k => groupFields[k]);
function layerRecipe(layer) {
  return recipe(layer.title,{v:layer.target,pro:layer.targetPro},layer.groups || ['basic']);
}
function readRecord(text) {
  if (typeof text !== 'string' || new TextEncoder().encode(text).length > 24*1024*1024)
    throw Error('配方文件超过大小上限。');
  const byteLength = new TextEncoder().encode(text).length;
  const json = text.replace(/^\uFEFF/,'');
  const record = JSON.parse(json);
  // The native reader checks the raw format. Also reject repeated decoded keys in bridge fixtures.
  const scopes = [];
  for (const match of json.matchAll(/"(?:[^"\\]|\\.)*"(?=\s*:)?|[{}\[\]:]|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/g)) {
    const token = match[0];
    if (token === '{' || token === '[') {
      scopes.push(token === '{' ? new Set() : null);
      if (scopes.length > 12) throw Error('配方嵌套过深。');
    } else if (token === '}' || token === ']') scopes.pop();
    else if (token[0] === '"') {
      let next = match.index + token.length;
      while (next < json.length && /\s/.test(json[next])) next++;
      if (json[next] !== ':') continue;
      const scope = scopes.at(-1), key = JSON.parse(token);
      if (scope?.has(key)) throw Error('配方含重复字段，未更改滤镜库。');
      scope?.add(key);
    } else if (/^-?\d/.test(token) && token.length > 64) throw Error('配方数值过长。');
  }
  const result = checkRecord(record);
  if (!paramsOf(result).lut && byteLength > 128*1024) throw Error('配方文件超过大小上限。');
  return result;
}
async function load() {
  const response = await window.YJ.call('loadLooks');
  if (!Array.isArray(response?.looks)) throw Error('滤镜库读取失败，原文件已保留。');
  return response.looks.map(unpack);
}
let writing = false;
async function saveRecord(record) {
  if (writing) throw Error('正在保存，请稍候。');
  writing = true;
  try {
    const look = checkRecord(record);
    const all = await window.YJ.load(), used = new Set(all.map(x => x.name));
    const stem = look.name;
    for (let k = 2; used.has(look.name); k++) {
      const suffix = ' (' + k + ')';
      look.name = [...stem].slice(0,64 - suffix.length).join('') + suffix;
    }
    all.unshift(unpack(look));
    const result = await window.YJ.call('saveLooks',{looks:all.map(pack)});
    if (result?.ok === false) throw Error(result.message || '滤镜库未保存。');
    return all;
  } finally { writing = false; }
}
const save = (name,v) => saveRecord(pack({name,v}));
async function importLook() {
  const res = await window.YJ.call('importLook');
  if (res.cancelled) return null;
  if (res.ok === false) throw Error(res.message || '配方文件未读取。');
  return saveRecord(readRecord(res.text));
}
const exportLook = look => {
  const packed = pack(look);
  const pretty = JSON.stringify(packed, null, 2);
  const hasLut = !!paramsOf(packed).lut;
  const text = hasLut || new TextEncoder().encode(pretty).length > 24 * 1024 * 1024
    ? JSON.stringify(packed)
    : pretty;
  return window.YJ.call('exportLook', {text});
};
const color = Object.freeze({pack,unpack,saveRecord,readRecord,recipe,projectGroup,layerRecipe,groups,controlled,paramsOf,validLut,cleanName,sameValue});
window.YJ=Object.freeze({call,ids,names,zero,looks,val,decode,pixels,processColor,render,estimate,blend,layer,load,save,importLook,exportLook,color});
})();
