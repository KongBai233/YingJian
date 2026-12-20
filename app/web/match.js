// 影简 · local color matching for the eight controls in engine.js.
(() => {
'use strict';

const SIZE = 40;
const TILE = SIZE/4;
const LUMA = [.2126, .7152, .0722];
const TINT = [.4, -1, .4];
const PAIR_LIMITS = [100, 100, 100, 0, 0, 100, 100, 100, 100, 100];
const ADAPT_LIMITS = [45, 55, 45, 0, 0, 45, 45, 45, 45, 45];
const clamp = (x, min, max) => Math.max(min, Math.min(max, x));
const luminance = rgb => rgb[0]*LUMA[0] + rgb[1]*LUMA[1] + rgb[2]*LUMA[2];

function sample({width, height, data}) {
  const grid = [];
  for (let row = 0; row < SIZE; row++) {
    const y = clamp((row + .5)*height/SIZE - .5, 0, height - 1);
    const top = Math.floor(y), bottom = Math.min(top + 1, height - 1), dy = y - top;
    for (let col = 0; col < SIZE; col++) {
      const x = clamp((col + .5)*width/SIZE - .5, 0, width - 1);
      const left = Math.floor(x), right = Math.min(left + 1, width - 1), dx = x - left;
      const positions = [(top*width + left)*4, (top*width + right)*4,
        (bottom*width + left)*4, (bottom*width + right)*4];
      const weights = [(1-dx)*(1-dy), dx*(1-dy), (1-dx)*dy, dx*dy];
      const rgb = [0, 0, 0];
      let visible = 0;
      for (let i = 0; i < positions.length; i++) {
        const j = positions[i], weight = weights[i];
        if (data[j+3] < 128) continue;
        visible += weight;
        for (let c = 0; c < 3; c++) rgb[c] += data[j+c]*weight;
      }
      grid.push(visible >= .75 ? rgb.map(x => x/visible) : null);
    }
  }
  return grid;
}

function structure(grid) {
  const light = grid.map(rgb => rgb ? luminance(rgb) : null);
  return light.map((center, i) => {
    const x = i % SIZE, y = Math.floor(i/SIZE);
    if (center === null || x < 2 || y < 2 || x >= SIZE-2 || y >= SIZE-2) return null;
    const left = light[i-2], right = light[i+2], top = light[i-2*SIZE], bottom = light[i+2*SIZE];
    if ([left, right, top, bottom].includes(null)) return null;
    // Opposite differences measure direction. The center term ignores smooth ramps.
    return [(right-left)/2, (bottom-top)/2, center-(left+right+top+bottom)/4];
  });
}

function structureScore(a, b, dx = 0, dy = 0) {
  const totals = Array.from({length: 16}, () => [0, 0, 0, 0, 0, 0, 0]);
  for (let y = 2; y < SIZE-2; y++) {
    for (let x = 2; x < SIZE-2; x++) {
      if (x+dx < 2 || x+dx >= SIZE-2 || y+dy < 2 || y+dy >= SIZE-2) continue;
      const p = a[y*SIZE+x], q = b[(y+dy)*SIZE+x+dx];
      if (!p || !q) continue;
      const t = totals[Math.floor(y/TILE)*4+Math.floor(x/TILE)];
      t[0] += p[0]*q[0]+p[1]*q[1];
      t[1] += p[0]**2+p[1]**2;
      t[2] += q[0]**2+q[1]**2;
      t[3] += p[2]*q[2];
      t[4] += p[2]**2;
      t[5] += q[2]**2;
      t[6]++;
    }
  }
  const detail = t => t[3]/Math.sqrt(t[4]*t[5]);
  const sum = [0, 0, 0, 0, 0, 0, 0];
  let textured = 0, matching = 0;
  for (const t of totals) {
    for (let i = 0; i < t.length; i++) sum[i] += t[i];
    if (t[6] < 12 || Math.max(t[4], t[5]) < 2.25*t[6]) continue;
    textured++;
    if (Math.min(t[4], t[5]) >= .64*t[6] && detail(t) >= .55) matching++;
  }
  const gradient = sum[0]/Math.sqrt(sum[1]*sum[2]);
  return {gradient, detail: detail(sum), textured, matching, count: sum[6]};
}

function alignment(a, b) {
  const first = structure(a), second = structure(b);
  const here = structureScore(first, second);
  if (here.count < 100 || here.textured < 3) return '两张照片缺少足够的共同纹理';
  if (!(here.gradient >= .74 && here.detail >= .62 && here.matching >= Math.max(3, .68*here.textured))) {
    return '两张照片的构图或纹理不一致';
  }
  const offsets = [[-2,0], [2,0], [0,-2], [0,2], [-2,-2], [-2,2], [2,-2], [2,2]];
  for (const [dx, dy] of offsets) {
    const shifted = structureScore(first, second, dx, dy);
    if (shifted.detail > here.detail + .06 && shifted.gradient > here.gradient + .03) {
      return '两张照片存在可见的位置偏移';
    }
  }
  return '';
}

const toneBasis = t => [(1-t)**2, 2*t*(1-t), t*t];

function addEquation(matrix, basis, target, weight) {
  for (let i = 0; i < basis.length; i++) {
    for (let j = 0; j <= i; j++) matrix[i][j] += weight*basis[i]*basis[j];
    matrix[i][basis.length] += weight*basis[i]*target;
  }
}

function solve(matrix, ridge) {
  const n = matrix.length;
  for (let i = 0; i < n; i++) {
    matrix[i][i] += ridge[i];
    for (let j = i+1; j < n; j++) matrix[i][j] = matrix[j][i];
  }
  // The positive diagonal prior keeps the normal equations invertible.
  for (let i = 0; i < n; i++) {
    const pivot = matrix[i][i];
    for (let k = i; k <= n; k++) matrix[i][k] /= pivot;
    for (let j = 0; j < n; j++) {
      if (j === i) continue;
      const factor = matrix[j][i];
      for (let k = i; k <= n; k++) matrix[j][k] -= factor*matrix[i][k];
    }
  }
  return matrix.map(row => row[n]);
}

function fitPair(a, b) {
  const pairs = [];
  for (let i = 0; i < a.length; i++) {
    if (!a[i] || !b[i]) continue;
    const y = luminance(a[i]), tone = toneBasis(y/255);
    pairs.push(a[i].map((input, c) => ({
      basis: [...tone, (input-y)/100, c === 0 ? 1 : c === 2 ? -1 : 0, TINT[c]],
      input,
      target: b[i][c]
    })));
  }
  let fit = Array(6).fill(0);
  for (let pass = 0; pass < 9; pass++) {
    const matrix = Array.from({length: 6}, () => Array(7).fill(0));
    for (const pixel of pairs) {
      const residuals = pixel.map(({basis, input, target}) => {
        const predicted = input + basis.reduce((sum, x, j) => sum+x*fit[j], 0);
        return clamp(predicted, 0, 255)-target;
      });
      // A local edit may affect all channels. Reduce its influence as a pixel.
      const error = Math.hypot(...residuals)/Math.sqrt(3);
      const weight = pass === 0 ? 1 : Math.min(1, 4/Math.max(error, 4))**2;
      pixel.forEach(({basis, input, target}, c) => {
        // Clipped endpoints are inequalities and stop pulling once satisfied.
        if ((target === 0 || target === 255) && Math.abs(residuals[c]) < .5) return;
        addEquation(matrix, basis, target-input, weight);
      });
    }
    fit = solve(matrix, [.0003, .0003, .0003, .0002, .0001, .0001].map(x => x*pairs.length));
  }
  return fit;
}

// A quadratic luma curve admits several equivalent slider combinations. Search
// integer contrast and exposure for a bounded, low-magnitude representation.
function sliders([black, middle, white, chroma, warm, tint], limits) {
  const low = black, mid = 127.5+.25*(black+white)+.5*middle, high = 255+white;
  const chromaScale = Math.max(0, 1+chroma/100);
  let best, bestCost = Infinity;
  for (let ev = -limits[9]; ev <= limits[9]; ev++) {
    const gain = 2**(ev/50);
    for (let contrast = -limits[5]; contrast <= limits[5]; contrast++) {
      const scale = (1+contrast/100)*gain;
      const offset = -1.28*contrast;
      const highlights = (high-255*scale-offset)/.84;
      const shadows = (low-offset)/.84;
      const brightness = (mid-127.5*scale-offset-.21*(highlights+shadows))/.89;
      const saturation = scale > 0 ? chromaScale/scale : 0;
      const temperature = saturation > .001 ? warm/(.55*saturation) : 0;
      const tone = saturation > .001 ? tint/(.36*saturation) : 0;
      const values = [brightness,temperature,(saturation-1)*100,0,0,contrast,highlights,shadows,tone,ev];
      let cost = scale === 0 && chromaScale > .001 ? 1e7 : 0;
      if (saturation <= .001) cost += (warm*warm+tint*tint)*500;
      for (const i of YJ.ids) {
        const value = values[i], excess = Math.max(0, Math.abs(value)-limits[i]);
        cost += value*value + excess*excess*350;
      }
      if (cost < bestCost) {
        bestCost = cost;
        best = values;
      }
    }
  }
  return best.map((value, i) => Math.round(clamp(value, -limits[i], limits[i])) || 0);
}

function renderedSamples(grid, v) {
  const src = new ImageData(SIZE, SIZE);
  grid.forEach((rgb, i) => { if (rgb) src.data.set([...rgb, 255], i*4); });
  return YJ.processColor(src, v).data;
}

function fallback(before, after, reason) {
  // The existing estimator rejects inputs with fewer than ten visible pixels.
  try {
    return {aligned: false, v: YJ.estimate(before, after, 'all'), reason: reason+'，已使用参考图追色。'};
  } catch (error) {
    return {aligned: false, v: YJ.zero(), reason: error.message};
  }
}

function pair(before, after) {
  if (Math.min(before.width, before.height, after.width, after.height) < 6) {
    return fallback(before, after, '照片尺寸不足以检查对齐');
  }
  const a = sample(before), b = sample(after);
  const issue = alignment(a, b);
  if (issue) return fallback(before, after, issue);
  const v = sliders(fitPair(a, b), PAIR_LIMITS);
  const output = renderedSamples(a, v);
  let count = 0, different = 0;
  for (let i = 0; i < a.length; i++) {
    if (!a[i] || !b[i]) continue;
    count++;
    if (b[i].some((target, c) => Math.abs(output[i*4+c]-target) > 12)) different++;
  }
  const reason = different > .08*count
    ? '构图已对齐，已提取全局光色，部分区域与成片仍有差异。'
    : '构图已对齐，已提取全局光色。';
  return {aligned: true, v, reason};
}

function percentile(sorted, p) {
  const i = (sorted.length-1)*p, lo = Math.floor(i), hi = Math.ceil(i);
  return sorted[lo] + (sorted[hi]-sorted[lo])*(i-lo);
}

function overexposed(rgb) {
  const y = luminance(rgb);
  return y >= 245 || (y >= 217 && rgb.filter(x => x >= 250).length >= 2);
}

function describe(grid) {
  const rgb = grid.filter(Boolean);
  if (rgb.length < 32) return null;
  const luma = rgb.map(luminance).sort((a, b) => a-b);
  const warm = [], tint = [];
  let blown = 0;
  for (const pixel of rgb) {
    const [r, g, b] = pixel;
    warm.push((r-b)/2);
    tint.push(((r+b)/2-g)/1.4);
    if (overexposed(pixel)) blown++;
  }
  warm.sort((a, b) => a-b);
  tint.sort((a, b) => a-b);
  const spread = values => percentile(values, .85)-percentile(values, .15);
  return {
    luma, count: rgb.length, blown: blown/rgb.length,
    warm: percentile(warm, .5), tint: percentile(tint, .5),
    chroma: Math.hypot(spread(warm), spread(tint))
  };
}

function adapt(source, reference) {
  if (Math.min(source.width*source.height, reference.width*reference.height) < 10) {
    return {v: YJ.zero(), review: true, reason: '可见区域太小，光色待检查。'};
  }
  const a = sample(source), b = sample(reference);
  const src = describe(a), ref = describe(b);
  if (!src || !ref) return {v: YJ.zero(), review: true, reason: '可见区域太小，光色待检查。'};
  const levels = [.05, .15, .3, .5, .7, .85, .95];
  const matrix = Array.from({length: 3}, () => Array(4).fill(0));
  for (const p of levels) {
    const from = percentile(src.luma, p), to = percentile(ref.luma, p);
    addEquation(matrix, toneBasis(from/255), clamp(to-from, -65, 65), p === .5 ? 2 : 1);
  }
  const correction = solve(matrix, [.065, .045, .065]);
  const scale = src.chroma >= 5 ? clamp((ref.chroma+8)/(src.chroma+8), .65, 1.5) : 1;
  const v = sliders([...correction, (scale-1)*100,
    clamp(ref.warm-src.warm*scale, -30, 30), clamp(ref.tint-src.tint*scale, -24, 24)], ADAPT_LIMITS);

  const reasons = [];
  if (src.blown >= .17) reasons.push('原图疑似过曝');
  if (ref.blown >= .17) reasons.push('参考图疑似过曝');
  const rendered = renderedSamples(a, v);
  let blown = 0;
  for (let i = 0; i < rendered.length; i += 4) {
    if (rendered[i+3] && overexposed([rendered[i], rendered[i+1], rendered[i+2]])) blown++;
  }
  const outBlown = blown/src.count;
  if (outBlown >= .15 && outBlown-src.blown >= .10) reasons.push('套用后高光溢出增加');
  const cast = info => Math.abs(info.warm) >= 44 || Math.abs(info.tint) >= 35;
  if (cast(src)) reasons.push('原图疑似严重偏色');
  if (cast(ref)) reasons.push('参考图疑似严重偏色');
  const lowDetail = info => percentile(info.luma, .9)-percentile(info.luma, .1) < 14;
  if (lowDetail(src) || lowDetail(ref)) reasons.push('明暗信息不足');
  return {v, review: reasons.length > 0, reason: reasons.length ? reasons.join('、')+'，待检查。' : ''};
}

window.Match = Object.freeze({pair, adapt});
})();
