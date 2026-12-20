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

// Only serialize the eight public parameters. Never persist the source photo or its path.
function cleanName(name) {
  if (typeof name!=='string' || !name.trim() || /[\u0000-\u001f\u007f\ud800-\udfff]/u.test(name))
    throw new Error('请填写有效的配方名称。');
  return [...name.trim()].slice(0,64).join('');
}
function unpack(b) {
  if (b?.format!=='YJ-color-1'||Object.keys(b).length!==3||
      !b.params||Object.keys(b.params).length!==ids.length||!ids.every(i=>{
    const x=b.params?.[names[i]];
    return Number.isInteger(x)&&Math.abs(x)<=100;
  })) throw new Error('配方格式不匹配，请选择有效的 YJ-color-1 文件。');
  const v=zero();
  for(const i of ids) v[i]=b.params[names[i]];
  return {name:cleanName(b.name),v};
}
function pack({name,v}) {
  const params=Object.fromEntries(ids.map(i=>[names[i],v[i]]));
  const rec={format:'YJ-color-1',name:cleanName(name),params};
  unpack(rec);
  return rec;
}
async function load() {
  const response=await call('loadLooks');
  if (!Array.isArray(response?.looks)) throw new Error('滤镜库读取失败，原文件已保留。');
  return response.looks.map(unpack);
}
let writing=false;
async function save(name,v) {
  if(writing) throw new Error('正在保存，请稍候。');
  writing=true;
  try {
    const look=unpack(pack({name,v}));
    const all=await load(), used=new Set(all.map(x=>x.name));
    const stem=[...look.name].slice(0,55).join('');
    for(let k=2;used.has(look.name);k++) look.name=stem+' ('+k+')';
    all.unshift(look);
    await call('saveLooks',{looks:all.map(pack)});
    return all;
  } finally { writing=false; }
}
async function importLook() {
  const res=await call('importLook');
  if(res.cancelled) return null;
  let b;
  try { b=JSON.parse(res.text.replace(/^\uFEFF/,'')); }
  catch { throw new Error('配方文件损坏，未更改滤镜库。'); }
  const {name,v}=unpack(b);
  // Parsed schema has exactly eleven keys. Count separators in the original
  // JSON too: duplicate keys (including escaped spellings) disappear in parse().
  const punctuation=res.text.replace(/"(?:[^"\\]|\\.)*"/g,'');
  if (punctuation.split(':').length!==4+ids.length)
    throw new Error('配方含重复字段，未更改滤镜库。');
  return save(name,v);
}
const exportLook=look=>call('exportLook',{text:JSON.stringify(pack(look),null,2)});
window.YJ=Object.freeze({call,ids,names,zero,looks,val,decode,pixels,processColor,render,estimate,blend,layer,load,save,importLook,exportLook});
})();
