// C07. No image access, persistence or history writes: the caller supplies the selected images.
(() => {
  'use strict';

  const SCHEMA = 'YJ-style-profiles-1';
  const MIN_SAMPLES = 3;
  const MIN_LUT_SAMPLES = 4;
  const SIDE = 17;
  const CELLS = SIDE ** 3;
  const LUT_NAME = '个人风格 17³';
  const NEUTRAL = [0, 64, 128, 192, 255];
  const SCENES = ['indoor-warm', 'cool-mixed', 'bright-outdoor', 'balanced'];
  const EXTRA = ['whites', 'blacks', 'vibrance'];
  const CENTER = ['meanLuma', 'warm', 'tint', 'chroma', 'dynamicRange'];
  const FEATURES = [...CENTER, 'p10', 'p50', 'p90', 'highlightRatio', 'shadowRatio'];
  const list = value => Array.isArray(value) ? value : [];
  const clamp = (n, lo, hi) => Math.min(hi, Math.max(lo, n));
  const round = n => Math.round(n * 1e6) / 1e6;
  const mix = (a, b, t) => Math.round(a + (b - a) * t) || 0;
  const copy = value => JSON.parse(JSON.stringify(value));
  const zero = () => Array(10).fill(0);
  const pick = (object, keys) => Object.fromEntries(keys.map(key => [key, object[key]]));
  const bounded = (value, lo, hi) => Number.isFinite(value) && value >= lo && value <= hi;
  const slider = n => Number.isInteger(n) && bounded(n, -100, 100);
  const vector = v => Array.isArray(v) && v.length === 10 && Array.from(v).every(slider);
  const curve = v => Array.isArray(v) && v.length === 5 && Array.from(v).every(n => Number.isInteger(n) && bounded(n, 0, 255));
  const sceneOf = f => SCENES.includes(f?.scene) ? f.scene : 'balanced';

  // The same local Match.pair and YJ.processColor serve both hosts. The two browser
  // scripts require an isolated window and ImageData when loaded from CommonJS.
  let localHost;
  function engines() {
    if (typeof window !== 'undefined' && window.Match && window.YJ) return window;
    if (!localHost && typeof module !== 'undefined' && module.exports && typeof require === 'function') {
      const fs = require('node:fs');
      const vm = require('node:vm');
      class ImageData {
        constructor(width, height) {
          this.width = width;
          this.height = height;
          this.data = new Uint8ClampedArray(width * height * 4);
        }
      }
      const context = vm.createContext({ ImageData });
      context.window = context;
      for (const file of ['./engine.js', './match.js']) {
        vm.runInContext(fs.readFileSync(require.resolve(file), 'utf8'), context, { filename: file });
      }
      localHost = context;
    }
    return localHost;
  }

  function hash(text) {
    let value = 2166136261;
    for (let i = 0; i < text.length; i++) value = Math.imul(value ^ text.charCodeAt(i), 16777619);
    return (value >>> 0).toString(16).padStart(8, '0');
  }

  function safeText(value, fallback) {
    if (typeof value !== 'string') return fallback;
    const text = value.trim();
    const normalized = text.normalize('NFKC');
    if (!text || /[\\/:<>\p{Cc}\p{Cf}\p{Cs}]|^\.{1,2}$|www\.|[a-z0-9+_=]{40,}/iu.test(normalized)) return fallback;
    return Array.from(text).slice(0, 48).join('').trim();
  }

  const safeId = (id, fallback) => typeof id === 'string' && /^[a-z0-9_-]{1,80}$/i.test(id) ? id : fallback;
  function opticalKey(key, fallback) {
    if (typeof key !== 'string' || !key.trim()) return fallback;
    return /^sig-[0-9a-f]{8,32}$/.test(key) ? key : 'sig-' + hash(key);
  }

  function validFeatures(f, keys = FEATURES) {
    return keys.every(key => {
      if (key === 'warm' || key === 'tint') return bounded(f?.[key], -255, 255);
      return bounded(f?.[key], 0, key.endsWith('Ratio') ? 1 : 255);
    });
  }

  function checkImage(image) {
    const { width, height, data } = image ?? {};
    if (!Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width <= 0 || height <= 0 ||
        !data || data.length !== width * height * 4) throw Error('原图像素无效，请重新选择样片。');
  }

  // Sample at most 96² places, ignoring transparent RGB. Coarse spatial comparisons
  // distinguish images with identical histograms without retaining a thumbnail.
  function extractFeatures(image) {
    checkImage(image);
    const { width, height, data } = image;
    const cols = Math.min(width, 96), rows = Math.min(height, 96);
    const sums = new Float64Array(64), counts = new Uint16Array(64);
    const luma = [];
    let total = 0, warm = 0, tint = 0, chroma = 0, highlights = 0, shadows = 0;
    for (let row = 0; row < rows; row++) {
      const y = Math.floor((row + 0.5) * height / rows);
      for (let col = 0; col < cols; col++) {
        const x = Math.floor((col + 0.5) * width / cols);
        const i = (y * width + x) * 4;
        if (data[i + 3] < 128) continue;
        const r = data[i], g = data[i + 1], b = data[i + 2];
        const light = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        luma.push(light);
        total += light;
        warm += r - b;
        tint += g - (r + b) / 2;
        chroma += Math.max(r, g, b) - Math.min(r, g, b);
        if (light >= 245) highlights++;
        if (light <= 10) shadows++;
        const cell = Math.floor(row * 8 / rows) * 8 + Math.floor(col * 8 / cols);
        sums[cell] += light;
        counts[cell]++;
      }
    }
    const n = luma.length;
    if (n < 10 || !Number.isFinite(total)) throw Error('可见区域太小，请换一张清晰的样片。');
    luma.sort((a, b) => a - b);
    const quantile = p => round(luma[Math.round(p * (n - 1))]);
    const meanLuma = round(total / n), p10 = quantile(0.1), p50 = quantile(0.5), p90 = quantile(0.9);
    const f = { meanLuma, p10, p50, p90, dynamicRange: round(p90 - p10),
      warm: round(warm / n), tint: round(tint / n), chroma: round(chroma / n),
      highlightRatio: round(highlights / n), shadowRatio: round(shadows / n) };
    if (!validFeatures(f)) throw Error('样片颜色数据无效。');
    let scene = 'balanced';
    if (meanLuma >= 165 && p50 >= 155) scene = 'bright-outdoor';
    else if (f.warm >= 12) scene = 'indoor-warm';
    else if (f.warm <= -12 || Math.abs(f.tint) >= 14) scene = 'cool-mixed';
    let bits = '';
    for (let i = 0; i < 64; i += 4) {
      let code = 0;
      for (let j = i; j < i + 4; j++) {
        const other = (j * 17 + 13) % 64;
        const a = sums[j] / counts[j], b = sums[other] / counts[other];
        code = 2 * code + Number(a > b);
      }
      bits += code.toString(16);
    }
    const tone = hash(CENTER.map(key => Math.round(f[key] / 3)).join(','));
    return { ...f, scene, signature: 'sig-' + bits + tone };
  }

  function similar(a, b) {
    if (!a?.signature || !b?.signature) return false;
    if (a.signature === b.signature) return true;
    if (!/^sig-[0-9a-f]{24}$/.test(a.signature) || !/^sig-[0-9a-f]{24}$/.test(b.signature)) return false;
    const x = a.features ?? a, y = b.features ?? b;
    if (!CENTER.every(key => Math.abs(x[key] - y[key]) <= 3)) return false;
    let difference = 0;
    for (let i = 4; i < 20; i++) {
      let bits = parseInt(a.signature[i], 16) ^ parseInt(b.signature[i], 16);
      while (bits) { difference++; bits &= bits - 1; }
      if (difference > 4) return false;
    }
    return true;
  }

  function recipe(data) {
    if (!vector(data?.v) || !curve(data.curveRgb) || !EXTRA.every(key => slider(data[key]))) {
      throw Error('光色参数或曲线无效，请检查样片。');
    }
    const v = Array.from(data.v);
    v[3] = v[4] = 0;
    return { v, ...pick(data, EXTRA), curveRgb: Array.from(data.curveRgb) };
  }

  function fromState(v, pro) {
    return recipe({ v: v ?? zero(), whites: pro?.whites ?? 0, blacks: pro?.blacks ?? 0,
      vibrance: pro?.vibrance ?? 0, curveRgb: pro?.curves?.[0] ?? NEUTRAL });
  }

  function edited(r) {
    return r.v.some(Boolean) || EXTRA.some(key => r[key]) || r.curveRgb.some((n, i) => n !== NEUTRAL[i]);
  }

  function sampleWith(features, r, label, key) {
    const { signature, scene } = features;
    return { id: 'smp-' + hash(signature), label: safeText(label, '样片'), photoKey: opticalKey(key, signature),
      signature, scene, features: pick(features, FEATURES), ...r };
  }

  function extractSampleFromEdited({ origData, v, pro, label, photoKey } = {}) {
    try {
      const r = fromState(v, pro);
      if (!edited(r)) throw Error('请先调整照片的光色或主曲线，再加入样片。');
      return { ok: true, sample: sampleWith(extractFeatures(origData), r, label, photoKey), reason: '' };
    } catch (error) {
      return { ok: false, sample: null, reason: error.message };
    }
  }

  // Only per-cell residual statistics are kept, and only while the draft sample lives.
  // Bin in the output space of the fitted recipe, because Cube runs after Color and Tone.
  const residuals = new WeakMap();
  function colorResiduals(before, after, v, host) {
    const width = Math.min(96, before.width, after.width), height = Math.min(96, before.height, after.height);
    const data = new Uint8ClampedArray(width * height * 4);
    const offsets = new Uint32Array(width * height);
    function offset(image, u, v) {
      return (Math.floor(v * image.height) * image.width + Math.floor(u * image.width)) * 4;
    }
    for (let i = 0; i < offsets.length; i++) {
      const u = (i % width + 0.5) / width, v = (Math.floor(i / width) + 0.5) / height;
      const j = offset(before, u, v);
      offsets[i] = offset(after, u, v);
      for (let c = 0; c < 4; c++) data[i * 4 + c] = before.data[j + c];
    }
    const predicted = host.YJ.processColor({ width, height, data }, v).data;
    const bins = new Map();
    let changed = 0;
    for (let i = 0; i < offsets.length; i++) {
      const j = i * 4, k = offsets[i];
      if (data[j + 3] < 128 || after.data[k + 3] < 128) continue;
      let index = 0, maxDelta = 0;
      const residual = [];
      for (let c = 2; c >= 0; c--) {
        index = index * SIDE + Math.round(predicted[j + c] * 16 / 255);
        maxDelta = Math.max(maxDelta, Math.abs(after.data[k + c] - data[j + c]));
        residual[c] = after.data[k + c] - predicted[j + c];
      }
      if (maxDelta > 0) changed++;
      // Large isolated changes often come from retouching, a crop or a moving object.
      if (residual.some(x => Math.abs(x) > 32)) continue;
      const sum = bins.get(index) ?? [0, 0, 0, 0];
      for (let c = 0; c < 3; c++) sum[c] += residual[c];
      sum[3]++;
      bins.set(index, sum);
    }
    if (!changed) throw Error('两张照片没有可学习的光色差异。');
    return bins;
  }

  function extractSampleFromPair({ beforeData, afterData, label, photoKey } = {}) {
    let aligned = false;
    try {
      checkImage(beforeData);
      checkImage(afterData);
      const host = engines();
      if (!host?.Match?.pair || !host?.YJ?.processColor) throw Error('本地追色引擎未就绪，请重新打开工作台。');
      const fit = host.Match.pair(beforeData, afterData);
      aligned = fit.aligned === true;
      if (!aligned) throw Error((fit.reason || '构图未对齐').split('，')[0] + '，请选同一构图的原片和成片。');
      const features = extractFeatures(beforeData);
      const sample = sampleWith(features, fromState(fit.v), label, photoKey);
      residuals.set(sample, colorResiduals(beforeData, afterData, sample.v, host));
      return { ok: true, aligned, sample, reason: fit.reason };
    } catch (error) {
      return { ok: false, aligned, sample: null, reason: error.message };
    }
  }

  function robust(values) {
    values.sort((a, b) => a - b);
    const n = values.length;
    const median = sorted => (sorted[(n - 1) >> 1] + sorted[n >> 1]) / 2;
    const center = median(values);
    const deviations = values.map(value => Math.abs(value - center)).sort((a, b) => a - b);
    const cutoff = Math.max(2, 1.5 * 1.4826 * median(deviations));
    let estimate = center;
    for (let pass = 0; pass < 4; pass++) {
      let sum = 0, weights = 0;
      for (const value of values) {
        const w = cutoff / Math.max(cutoff, Math.abs(value - estimate));
        sum += value * w;
        weights += w;
      }
      estimate = sum / weights;
    }
    return Math.round(estimate) || 0;
  }

  function aggregate(samples) {
    const parameter = get => robust(samples.map(get));
    return {
      v: zero().map((_, i) => parameter(s => s.v[i])),
      ...Object.fromEntries(EXTRA.map(key => [key, parameter(s => s[key])])),
      curveRgb: NEUTRAL.map((_, i) => parameter(s => s.curveRgb[i])),
    };
  }

  function interpolate(a, b, t) {
    return {
      v: a.v.map((x, i) => mix(x, b.v[i], t)),
      ...Object.fromEntries(EXTRA.map(key => [key, mix(a[key], b[key], t)])),
      curveRgb: a.curveRgb.map((x, i) => mix(x, b.curveRgb[i], t)),
    };
  }

  function identity(i) {
    const cell = Math.floor(i / 3);
    return Math.floor(cell / (SIDE ** (i % 3))) % SIDE / (SIDE - 1);
  }

  function fitLut(samples) {
    const totals = new Float64Array(CELLS * 3);
    const counts = new Uint32Array(CELLS);
    let contributing = 0, occupied = 0;
    for (const sample of samples) {
      const bins = residuals.get(sample);
      if (!bins?.size) continue;
      contributing++;
      for (const [index, sum] of bins) {
        if (!counts[index]++) occupied++;
        for (let c = 0; c < 3; c++) totals[index * 3 + c] += sum[c] / sum[3];
      }
    }
    const coverage = occupied / CELLS;
    if (contributing < MIN_LUT_SAMPLES || coverage < 0.18) return { lut: null, coverage };
    // Each pair has at most one vote per cell. Two neutral observations
    // regularize sparse cells; an unseen cell remains exactly the identity.
    const values = Array.from(totals, (sum, i) => {
      const count = counts[Math.floor(i / 3)];
      if (!count) return identity(i);
      return round(clamp(identity(i) + sum / ((count + 2) * 255), 0, 1));
    });
    return { lut: { size: SIDE, values, name: LUT_NAME }, coverage };
  }

  function cleanSample(s) {
    if (!validFeatures(s?.features) || !SCENES.includes(s.scene) || !/^sig-[0-9a-f]{8,32}$/.test(s.signature) ||
        typeof s.signature !== 'string') throw Error('样片特征无效，请重新选取样片。');
    const clean = sampleWith({ ...pick(s.features, FEATURES), scene: s.scene, signature: s.signature },
      recipe(s), s.label, s.photoKey);
    clean.id = safeId(s.id, clean.id);
    return clean;
  }

  const countsFor = samples => Object.fromEntries(SCENES.map(scene =>
    [scene, samples.filter(s => s.scene === scene).length]).filter(([, n]) => n));

  function makeModel(samples, lut) {
    const global = aggregate(samples);
    const scenes = {};
    for (const scene of SCENES) {
      const group = samples.filter(s => s.scene === scene);
      const count = group.length;
      if (count) scenes[scene] = { count, ...interpolate(global, aggregate(group), count / (count + 2)) };
    }
    const centroid = Object.fromEntries(CENTER.map(key =>
      [key, round(samples.reduce((sum, s) => sum + s.features[key], 0) / samples.length)]));
    return { sampleCount: samples.length, global, scenes, centroid, lut };
  }

  function cleanLut(lut) {
    if (lut == null) return null;
    if (lut.size !== SIDE || !Array.isArray(lut.values) || lut.values.length !== CELLS * 3 ||
        !Array.from(lut.values).every(n => bounded(n, 0, 1))) throw Error('个人风格查找表损坏，请恢复旧版。');
    return { size: SIDE, values: Array.from(lut.values), name: LUT_NAME };
  }

  // Rebuild every nested record from an allowlist. Never serialize the incoming
  // object itself, even in a version snapshot. Fail the save instead of dropping profiles.
  function snapshot(p) {
    if (p?.schema !== SCHEMA || !safeId(p.id) || !Array.isArray(p.samples) ||
        !Number.isSafeInteger(p.createdAt) || p.createdAt < 0 ||
        !Number.isSafeInteger(p.updatedAt) || p.updatedAt < p.createdAt) throw Error('风格档案格式无效。');
    const samples = Array.from(p.samples, cleanSample);
    const n = samples.length;
    const status = n < MIN_SAMPLES ? 'insufficient_samples' : 'ready';
    if (status !== p.status || new Set(samples.map(s => s.signature)).size !== n ||
        new Set(samples.map(s => s.id)).size !== n) throw Error('风格档案样片状态不符。');
    let model = null;
    if (status === 'ready') {
      const m = p.model;
      if (m?.sampleCount !== n || !validFeatures(m.centroid, CENTER) || (m.lut && n < MIN_LUT_SAMPLES)) {
        throw Error('风格模型与样片不匹配。');
      }
      const scenes = {};
      for (const [key, count] of Object.entries(countsFor(samples))) {
        if (m.scenes?.[key]?.count !== count) throw Error('风格场景样片数量不符。');
        scenes[key] = { count, ...recipe(m.scenes[key]) };
      }
      model = { sampleCount: n, global: recipe(m.global), scenes,
        centroid: pick(m.centroid, CENTER), lut: cleanLut(m.lut) };
    }
    return { schema: SCHEMA, id: p.id, name: safeText(p.name, '个人风格'),
      createdAt: p.createdAt, updatedAt: p.updatedAt, minSamples: MIN_SAMPLES, status, samples, model };
  }

  function sanitizeProfiles(profiles) {
    if (!Array.isArray(profiles) || profiles.length > 32) throw Error('风格列表无效或超过 32 份档案。');
    const ids = new Set();
    return Array.from(profiles, p => {
      const current = snapshot(p);
      if (ids.has(current.id)) throw Error('风格档案编号重复。');
      ids.add(current.id);
      const versions = list(p.versions).slice(0, 3).map(snapshot);
      if (versions.some(v => v.id !== current.id)) throw Error('历史版本与当前档案不符。');
      return { ...current, versions };
    });
  }

  function trainProfile({ id, name, samples, prevProfile } = {}) {
    const warnings = [], unique = [];
    let duplicates = 0;
    const info = () => ({ warnings, sampleCount: unique.length, minSamples: MIN_SAMPLES,
      sceneCounts: countsFor(unique), hasLut: false, lutCoverage: 0 });
    try {
      if (!Array.isArray(samples)) throw Error('请先选择样片。');
      const prev = prevProfile ? sanitizeProfiles([prevProfile])[0] : null;
      if (prev && id && id !== prev.id) throw Error('不能覆盖另一个风格档案。');
      for (const raw of samples) {
        const s = cleanSample(raw);
        if (unique.some(old => similar(old, s))) { duplicates++; continue; }
        if (residuals.has(raw)) residuals.set(s, residuals.get(raw));
        unique.push(s);
      }
      if (duplicates) warnings.push('已忽略 ' + duplicates + ' 张重复或近似样片。');
      // A draft containing only near duplicates must not replace a saved LUT with
      // a recipe-only model. Its original color pairs no longer exist after saving.
      if (prev && duplicates && JSON.stringify(unique) === JSON.stringify(prev.samples)) {
        throw Error('没有新增的有效样片，原档案已保留。请另选不同的照片。');
      }
      const now = Math.max(Date.now(), (prev?.updatedAt ?? 0) + 1);
      const status = unique.length < MIN_SAMPLES ? 'insufficient_samples' : 'ready';
      const { lut, coverage } = fitLut(unique);
      if (status !== 'ready') warnings.push('样片不足，还需 ' + (MIN_SAMPLES - unique.length) + ' 张不同的样片，暂用内置预设。');
      else if (!lut) warnings.push('请在同一批次加入至少 4 对已对齐的原片与成片，且色域覆盖达到 18% 才能生成查找表。当前仅使用光色配方。');
      const profile = {
        schema: SCHEMA, id: prev?.id ?? safeId(id, 'style-' + now + '-' + hash(unique.map(s => s.signature).join(','))),
        name: safeText(name, prev?.name ?? '个人风格'), createdAt: prev?.createdAt ?? now, updatedAt: now,
        minSamples: MIN_SAMPLES, status, samples: unique,
        model: status === 'ready' ? makeModel(unique, lut) : null,
        versions: prev ? [snapshot(prev), ...prev.versions.slice(0, 2)] : [],
      };
      if (new Set(unique.map(s => s.id)).size !== unique.length) throw Error('样片编号重复，请重新选择。');
      return { ok: true, profile, status, ...info(), hasLut: !!lut, lutCoverage: coverage };
    } catch (error) {
      warnings.push(error.message);
      return { ok: false, profile: null, status: 'insufficient_samples', reason: error.message, ...info() };
    }
  }

  function rollbackProfile(profile, versionIndex) {
    const current = sanitizeProfiles([profile])[0];
    if (!Number.isInteger(versionIndex) || !current.versions[versionIndex]) throw Error('未找到指定的历史版本。');
    const versions = [snapshot(current), ...current.versions.filter((_, i) => i !== versionIndex)];
    return { ...current.versions[versionIndex], updatedAt: Math.max(Date.now(), current.updatedAt + 1), versions };
  }

  // Find the single preset closest to a conservative light/temperature adjustment.
  function closestLook(features, builtinLooks) {
    let options = list(builtinLooks).filter(l => vector(l?.v));
    if (!options.length) options = Object.entries(engines()?.YJ?.looks ?? {}).map(([name, v]) => ({ name, v }));
    if (!options.length) throw Error('内置预设不可用。');
    const f = features ?? {};
    const desired = zero();
    desired[0] = clamp((145 - (f.meanLuma ?? 128)) / 4, -12, 18);
    desired[1] = clamp(-(f.warm ?? 0) / 2, -25, 30);
    desired[2] = clamp((45 - (f.chroma ?? 45)) / 4, -15, 12);
    desired[6] = -12;
    desired[7] = 10;
    const distance = l => l.v.reduce((sum, x, i) => sum + (x - desired[i]) ** 2, 0);
    return options.reduce((best, next) => distance(next) < distance(best) ? next : best);
  }

  function ready(p) {
    return p?.status === 'ready' && p.model?.sampleCount >= MIN_SAMPLES &&
      p.model.sampleCount === p.samples?.length && vector(p.model.global?.v);
  }

  function recommend({ profiles, targetFeatures, targetPhotoKey, builtinLooks } = {}) {
    const key = opticalKey(targetPhotoKey);
    const candidates = list(profiles).map(profile => {
      const samples = list(profile.samples);
      const isTrainingSample = samples.some(s => (key && s.photoKey === key) || similar(s, targetFeatures));
      const usable = ready(profile);
      let score = 0;
      if (usable) {
        const { centroid, scenes, sampleCount } = profile.model;
        const count = scenes[sceneOf(targetFeatures)]?.count ?? 0;
        const distance = CENTER.reduce((sum, k) =>
          sum + (((targetFeatures?.[k] ?? centroid[k]) - centroid[k]) / 60) ** 2, 0);
        score = 0.50 / (1 + distance / CENTER.length) + 0.30 * count / (count + 1) +
          0.20 * sampleCount / (sampleCount + 3);
      }
      return { profile, name: profile.name, score: round(score), isTrainingSample, fallbackUsed: !usable };
    }).sort((a, b) => b.score - a.score);
    const fallbackUsed = !candidates.length || candidates[0].fallbackUsed;
    if (fallbackUsed) {
      const look = closestLook(targetFeatures, builtinLooks);
      candidates.unshift({ profile: null, name: look.name, v: Array.from(look.v), score: 0,
        fallbackUsed: true, isTrainingSample: candidates.some(c => c.isTrainingSample) });
    }
    return { ok: true, best: candidates[0], candidates, fallbackUsed };
  }

  // Sample an existing cube on the 17³ grid for intermediate strengths. Red is
  // the fastest axis, matching Cube.map in Pro.swift.
  function baseChannel(cube, i) {
    if (!cube) return identity(i);
    const n = cube.size;
    if (n === SIDE) return cube.values[i];
    const channel = i % 3, start = i - channel;
    const pos = [0, 1, 2].map(c => identity(start + c) * (n - 1));
    const lo = pos.map(x => Math.min(n - 2, Math.floor(x)));
    const [r, g, b] = lo;
    const [dr, dg, db] = pos.map((x, c) => x - lo[c]);
    const row = offset => cube.values[offset] * (1 - dr) + cube.values[offset + 3] * dr;
    const plane = offset => row(offset) * (1 - dg) + row(offset + 3 * n) * dg;
    const offset = 3 * ((b * n + g) * n + r) + channel;
    return plane(offset) * (1 - db) + plane(offset + 3 * n * n) * db;
  }

  function applyPreview({ profile, targetFeatures, baseState = {}, strength = 100, builtinLooks } = {}) {
    const t = clamp(Number.isFinite(strength) ? strength : 0, 0, 100) / 100;
    const scene = sceneOf(targetFeatures), fallbackUsed = !ready(profile);
    const warnings = [];
    const pro = copy(baseState.pro ?? {});
    const result = { v: Array.from(baseState.v ?? zero()), pro, layer: copy(baseState.layer ?? null),
      usedLut: false, fallbackUsed, scene, warnings };
    if (!t) return result;
    const base = fromState(baseState.v, pro);
    let target;
    if (fallbackUsed) {
      const look = closestLook(targetFeatures, builtinLooks);
      warnings.push('样片不足或尚无可用档案，使用内置预设「' + look.name + '」。');
      target = { ...base, v: Array.from(look.v) };
    } else {
      const m = profile.model;
      target = recipe(m.scenes[scene] ?? m.global);
      if (profile.samples.some(s => similar(s, targetFeatures))) warnings.push('这是训练样片，建议另选未参与学习的照片验证。');
      if (m.lut) {
        const lut = cleanLut(m.lut);
        if (t < 1) lut.values = lut.values.map((x, i) => round(baseChannel(pro.lut, i) * (1 - t) + t * x));
        pro.lut = lut;
        result.usedLut = true;
      }
    }
    const out = interpolate(base, target, t);
    for (const key of EXTRA) pro[key] = out[key];
    pro.curves = [out.curveRgb, ...[1, 2, 3].map(i => pro.curves?.[i] ?? NEUTRAL.slice())];
    return { ...result, v: out.v, layer: null };
  }

  const api = Object.freeze({ SCHEMA, MIN_SAMPLES, MIN_LUT_SAMPLES, extractFeatures,
    extractSampleFromEdited, extractSampleFromPair, trainProfile, recommend, applyPreview,
    rollbackProfile, sanitizeProfiles });
  if (typeof window !== 'undefined') window.StyleEngine = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})();
