/*
 * Synthetic photographs of a figure: a cluttered scene with a screen in it, perspective, light,
 * glare, a finger, blur, noise and JPEG. Everything follows from one seed.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('../src/draw.js'));
  else root.BaukodeScene = factory(root.BaukodeDraw);
})(typeof self !== 'undefined' ? self : this, function (draw) {
'use strict';
const { PALETTE, MARGIN, colorAt } = draw;

function rng(seed) {
  let s = seed >>> 0;
  const next = () => {
    s = (s + 0x6d2b79f5) >>> 0;
    let t = s;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  next.range = (a, b) => a + (b - a) * next();
  next.int = (n) => Math.floor(next() * n);
  next.gauss = () => Math.sqrt(-2 * Math.log(1 - next())) * Math.cos(2 * Math.PI * next());
  return next;
}

const toLinear = new Float32Array(256);
for (let i = 0; i < 256; i++) toLinear[i] = (i / 255) ** 2.2;
const TONE = new Float32Array(4097);
for (let i = 0; i <= 4096; i++) TONE[i] = 255 * (i / 4096) ** (1 / 2.2);
const GAUSS = new Float32Array(65536);
{ const r = rng(1); for (let i = 0; i < GAUSS.length; i++) GAUSS[i] = r.gauss(); }
const PALETTE_LINEAR = PALETTE.map((c) => c.map((v) => toLinear[v]));

function invert3(m) {
  const [a, b, c, d, e, f, g, h, i] = m;
  const A = e * i - f * h, B = f * g - d * i, C = d * h - e * g;
  const det = a * A + b * B + c * C;
  return [A, c * h - b * i, b * f - c * e, B, a * i - c * g, c * d - a * f, C, b * g - a * h, a * e - b * d].map((v) => v / det);
}

/** Figure plane (cells, centred) to pixels: rotation, tilt around an axis, a camera at `far` widths. */
function pose(o, grid, width, height, r) {
  const size = Math.max(grid.width, grid.height) + 2 * MARGIN;
  const scale = o.size / size;
  const turn = (o.turn * Math.PI) / 180;
  const tilt = (o.tilt * Math.PI) / 180;
  const axis = r.range(0, 2 * Math.PI);
  const cos = Math.cos(axis), sin = Math.sin(axis), k = Math.cos(tilt), t = Math.sin(tilt);
  // Rotation by `tilt` around the unit axis (cos, sin, 0) in the plane, after the turn.
  const R = [
    [k + cos * cos * (1 - k), cos * sin * (1 - k)],
    [cos * sin * (1 - k), k + sin * sin * (1 - k)],
    [-sin * t, cos * t],
  ];
  const ct = Math.cos(turn), st = Math.sin(turn);
  const columns = [0, 1, 2].map((i) => [R[i][0] * ct + R[i][1] * st, -R[i][0] * st + R[i][1] * ct]);
  const far = 3 * size; // the distance in cells: three figure widths
  const h = [
    columns[0][0], columns[0][1], 0,
    columns[1][0], columns[1][1], 0,
    columns[2][0] / far, columns[2][1] / far, 1,
  ];
  const slackX = Math.max(0, width / 2 - o.size * 0.62), slackY = Math.max(0, height / 2 - o.size * 0.62);
  const cx = width / 2 + r.range(-1, 1) * slackX, cy = height / 2 + r.range(-1, 1) * slackY;
  const m = [];
  for (let j = 0; j < 3; j++) m[j] = h[j] * scale + cx * h[6 + j];
  for (let j = 0; j < 3; j++) m[3 + j] = h[3 + j] * scale + cy * h[6 + j];
  for (let j = 0; j < 3; j++) m[6 + j] = h[6 + j];
  // Move the origin from the figure's middle to the grid's corner.
  for (let i = 0; i < 9; i += 3) m[i + 2] -= (grid.width / 2) * m[i] + (grid.height / 2) * m[i + 1];
  return m;
}

const DEFAULTS = {
  width: 800, height: 600, size: 260, turn: null, tilt: 0,
  blur: 0.7, motion: 0, noise: 3, light: [1, 1, 1], exposure: 0.85, veil: 0, gradient: 1, shadow: 0,
  glare: 0, finger: 0, fingerAt: 'side', jpeg: 0, moire: 0, lens: 0, wrong: 0, surround: null, figure: true,
};

function blurPass(src, width, height, sigma) {
  if (sigma < 0.3) return src;
  const radius = Math.ceil(sigma * 2.6);
  const kernel = new Float32Array(radius + 1);
  let sum = 0;
  for (let i = 0; i <= radius; i++) { kernel[i] = Math.exp(-(i * i) / (2 * sigma * sigma)); sum += i ? 2 * kernel[i] : kernel[i]; }
  for (let i = 0; i <= radius; i++) kernel[i] /= sum;
  const run = (from, to, stepIn, stepOut, count, lines, lineStep) => {
    for (let line = 0; line < lines; line++) {
      const base = line * lineStep;
      for (let i = 0; i < count; i++) {
        for (let ch = 0; ch < 3; ch++) {
          let v = from[base + i * stepIn + ch] * kernel[0];
          for (let k = 1; k <= radius; k++) {
            const a = i - k < 0 ? 0 : i - k, b = i + k >= count ? count - 1 : i + k;
            v += kernel[k] * (from[base + a * stepIn + ch] + from[base + b * stepIn + ch]);
          }
          to[base + i * stepOut + ch] = v;
        }
      }
    }
  };
  const tmp = new Float32Array(src.length);
  run(src, tmp, 3, 3, width, height, width * 3);
  run(tmp, src, width * 3, width * 3, height, width, 3);
  return src;
}

function motionPass(src, width, height, length, angle) {
  const steps = Math.max(2, Math.ceil(length));
  const out = new Float32Array(src.length);
  const dx = Math.cos(angle), dy = Math.sin(angle);
  for (let s = 0; s < steps; s++) {
    const off = ((s + 0.5) / steps - 0.5) * length;
    const ox = Math.round(off * dx), oy = Math.round(off * dy);
    for (let y = 0; y < height; y++) {
      const yy = Math.min(height - 1, Math.max(0, y + oy));
      for (let x = 0; x < width; x++) {
        const xx = Math.min(width - 1, Math.max(0, x + ox));
        const a = (y * width + x) * 3, b = (yy * width + xx) * 3;
        out[a] += src[b]; out[a + 1] += src[b + 1]; out[a + 2] += src[b + 2];
      }
    }
  }
  for (let i = 0; i < out.length; i++) out[i] /= steps;
  return out;
}

// --- JPEG: the lossy part only (chroma at half size, 8x8 DCT, quantization) ---

const Q_LUMA = [
  16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
  18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99];
const Q_CHROMA = Array.from({ length: 64 }, (_, i) => {
  const small = [[17, 18, 24, 47], [18, 21, 26, 66], [24, 26, 56, 99], [47, 66, 99, 99]];
  const r = i >> 3, c = i & 7;
  return r < 4 && c < 4 ? small[r][c] : 99;
});
const COS = Array.from({ length: 64 }, (_, i) => {
  const k = i >> 3, x = i & 7;
  return Math.cos(((2 * x + 1) * k * Math.PI) / 16) * (k ? 0.5 : Math.SQRT1_2 / 2);
});

function quantizePlane(plane, width, height, table, quality) {
  const scale = quality < 50 ? 5000 / quality : 200 - 2 * quality;
  const q = table.map((v) => Math.min(255, Math.max(1, Math.floor((v * scale + 50) / 100))));
  const block = new Float32Array(64), tmp = new Float32Array(64);
  for (let by = 0; by < height; by += 8) for (let bx = 0; bx < width; bx += 8) {
    for (let i = 0; i < 64; i++) {
      const y = Math.min(height - 1, by + (i >> 3)), x = Math.min(width - 1, bx + (i & 7));
      block[i] = plane[y * width + x] - 128;
    }
    for (let y = 0; y < 8; y++) for (let k = 0; k < 8; k++) {
      let v = 0; for (let x = 0; x < 8; x++) v += block[y * 8 + x] * COS[k * 8 + x]; tmp[y * 8 + k] = v;
    }
    for (let k = 0; k < 8; k++) for (let c = 0; c < 8; c++) {
      let v = 0; for (let y = 0; y < 8; y++) v += tmp[y * 8 + c] * COS[k * 8 + y];
      block[k * 8 + c] = Math.round(v / q[k * 8 + c]) * q[k * 8 + c];
    }
    for (let y = 0; y < 8; y++) for (let c = 0; c < 8; c++) {
      let v = 0; for (let k = 0; k < 8; k++) v += block[k * 8 + c] * COS[k * 8 + y]; tmp[y * 8 + c] = v;
    }
    for (let y = 0; y < 8 && by + y < height; y++) for (let x = 0; x < 8 && bx + x < width; x++) {
      let v = 0; for (let k = 0; k < 8; k++) v += tmp[y * 8 + k] * COS[k * 8 + x];
      plane[(by + y) * width + bx + x] = v + 128;
    }
  }
}

function jpegPass(data, width, height, quality) {
  const w2 = (width + 1) >> 1, h2 = (height + 1) >> 1;
  const Y = new Float32Array(width * height), Cb = new Float32Array(w2 * h2), Cr = new Float32Array(w2 * h2), hits = new Float32Array(w2 * h2);
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    const i = y * width + x, j = (y >> 1) * w2 + (x >> 1);
    const r = data[i * 4], g = data[i * 4 + 1], b = data[i * 4 + 2];
    Y[i] = 0.299 * r + 0.587 * g + 0.114 * b;
    Cb[j] += 128 - 0.168736 * r - 0.331264 * g + 0.5 * b;
    Cr[j] += 128 + 0.5 * r - 0.418688 * g - 0.081312 * b;
    hits[j]++;
  }
  for (let j = 0; j < hits.length; j++) { Cb[j] /= hits[j]; Cr[j] /= hits[j]; }
  quantizePlane(Y, width, height, Q_LUMA, quality);
  quantizePlane(Cb, w2, h2, Q_CHROMA, quality);
  quantizePlane(Cr, w2, h2, Q_CHROMA, quality);
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    const i = y * width + x, j = (y >> 1) * w2 + (x >> 1);
    const l = Y[i], cb = Cb[j] - 128, cr = Cr[j] - 128;
    data[i * 4] = l + 1.402 * cr; data[i * 4 + 1] = l - 0.344136 * cb - 0.714136 * cr; data[i * 4 + 2] = l + 1.772 * cb;
  }
}

// --- the photograph ---

/**
 * paint(u, v) gives a palette index at a point of the figure or -1; `size` of the options is the
 * longer side of the whole figure in pixels.
 * Returns { width, height, data (RGBA), covered (share of the figure hidden by a finger) }.
 */
function render(paint, grid, options, seed) {
  const o = { ...DEFAULTS, ...options };
  const r = rng(seed);
  if (o.turn === null) o.turn = r.range(0, 360);
  const { width, height } = o;
  const m = pose(o, grid, width, height, r);
  const cols = grid.width, rows = grid.height;
  const back = invert3(m);
  const img = new Float32Array(width * height * 3);

  // Background: soft patches, then rectangles, discs and stripes.
  const base = [r.range(0.05, 0.6), r.range(0.05, 0.6), r.range(0.05, 0.6)];
  const waves = Array.from({ length: 4 }, () => [r.range(-0.03, 0.03), r.range(-0.03, 0.03), r.range(0, 6), r.range(0.02, 0.12)]);
  for (let y = 0, p = 0; y < height; y++) for (let x = 0; x < width; x++, p += 3) {
    let s = 0;
    for (const [a, b, c, k] of waves) s += k * Math.sin(a * x + b * y + c);
    for (let ch = 0; ch < 3; ch++) img[p + ch] = Math.max(0.01, base[ch] + s);
  }
  const clutter = 14 + r.int(14);
  for (let k = 0; k < clutter; k++) {
    const color = r() < 0.4 ? [0.02, 0.02, 0.02] : [r() ** 2, r() ** 2, r() ** 2];
    const cx = r.range(0, width), cy = r.range(0, height), a = r.range(0, Math.PI), w = r.range(5, 160), h = r.range(3, 110);
    const kind = r.int(3), ca = Math.cos(a), sa = Math.sin(a), reach = Math.hypot(w, h);
    for (let y = Math.max(0, Math.floor(cy - reach)); y < Math.min(height, cy + reach); y++) {
      for (let x = Math.max(0, Math.floor(cx - reach)); x < Math.min(width, cx + reach); x++) {
        const dx = (x - cx) * ca + (y - cy) * sa, dy = (y - cy) * ca - (x - cx) * sa;
        const inside = kind === 1 ? Math.hypot(dx / w, dy / h) < 1 : Math.abs(dx) < w && Math.abs(dy) < h && (kind === 0 || Math.floor((dx + 999) / 7) % 2 === 0);
        if (inside) { const p = (y * width + x) * 3; img[p] = color[0]; img[p + 1] = color[1]; img[p + 2] = color[2]; }
      }
    }
  }

  // The screen: a card in a light or dark interface, wider than the figure.
  const size = Math.max(cols, rows) + 2 * MARGIN;
  const surround = o.surround !== null ? o.surround : r.int(3);
  const card = [[0.9, 0.9, 0.9], [0.012, 0.012, 0.014], PALETTE_LINEAR[4]][surround];
  const edge = r.range(0.08, 0.35) * size;
  const u0 = -MARGIN - edge, u1 = cols + MARGIN + edge, v0 = -MARGIN - 2 * edge, v1 = rows + MARGIN + 2 * edge;
  if (o.figure) {
    const fine = 4;
    // A lens that bends straight lines: `lens` is the shift at the picture's corner against its distance.
    const bend = o.lens / (width * width + height * height) * 4;
    for (let yy = 0; yy < height; yy++) for (let xx = 0; xx < width; xx++) {
      const lx = xx - width / 2, ly = yy - height / 2, k0 = 1 + bend * (lx * lx + ly * ly);
      const x = width / 2 + lx * k0, y = height / 2 + ly * k0;
      const w0 = back[6] * x + back[7] * y + back[8];
      const cu = (back[0] * x + back[1] * y + back[2]) / w0, cv = (back[3] * x + back[4] * y + back[5]) / w0;
      if (w0 <= 0 || cu < u0 - 1 || cu > u1 + 1 || cv < v0 - 1 || cv > v1 + 1) continue;
      let R = 0, G = 0, B = 0, hit = 0;
      for (let k = 0; k < fine * fine; k++) {
        const px = x + ((k % fine) + 0.5) / fine - 0.5, py = y + (Math.floor(k / fine) + 0.5) / fine - 0.5;
        const w = back[6] * px + back[7] * py + back[8];
        const u = (back[0] * px + back[1] * py + back[2]) / w, v = (back[3] * px + back[4] * py + back[5]) / w;
        if (u < u0 || u > u1 || v < v0 || v > v1) continue;
        const index = paint(u, v);
        const c = index < 0 ? card : PALETTE_LINEAR[index];
        R += c[0]; G += c[1]; B += c[2]; hit++;
      }
      if (!hit) continue;
      const p = (yy * width + xx) * 3, all = fine * fine, rest = 1 - hit / all;
      const wave = o.moire ? 1 + o.moire * Math.sin(cu * 9.1 + cv * 3.3) * Math.sin(cv * 7.7 - cu * 2.1) : 1;
      const wave2 = o.moire ? 1 + o.moire * Math.sin(cu * 8.3 - cv * 4.1 + 1) : 1;
      img[p] = img[p] * rest + (R / all) * wave; img[p + 1] = img[p + 1] * rest + (G / all) * wave2; img[p + 2] = img[p + 2] * rest + (B / all) * wave;
    }
  }

  // Light: color, exposure, a gradient across the picture, the hard edge of a shadow.
  const la = r.range(0, 2 * Math.PI), lc = Math.cos(la), ls = Math.sin(la);
  const mid = [m[0] * cols / 2 + m[1] * rows / 2 + m[2], m[3] * cols / 2 + m[4] * rows / 2 + m[5]].map((v) => v / (m[6] * cols / 2 + m[7] * rows / 2 + m[8]));
  // As wide as a square of the figure's area.
  const span = o.size * Math.sqrt((cols + 2 * MARGIN) * (rows + 2 * MARGIN)) / size;
  const reach = o.size * 0.5, shadowAt = r.range(-0.3, 0.3) * span;
  const glares = [];
  if (o.glare) {
    // One bright spot whose saturated core hides about this share of the figure.
    const radius = Math.sqrt((o.glare * span * span) / Math.PI);
    glares.push([mid[0] + r.range(-0.4, 0.4) * span, mid[1] + r.range(-0.4, 0.4) * span, radius]);
  }
  for (let y = 0, p = 0; y < height; y++) for (let x = 0; x < width; x++, p += 3) {
    const d = (x - mid[0]) * lc + (y - mid[1]) * ls;
    let k = o.exposure;
    if (o.gradient !== 1) k *= o.gradient ** (Math.max(-1, Math.min(1, d / reach)) / 2 - 0.5);
    if (o.shadow && d > shadowAt) k *= 1 - o.shadow;
    let add = 0;
    for (const [gx, gy, radius] of glares) {
      const q = Math.hypot(x - gx, y - gy) / radius;
      add += 1.3 * Math.exp(-((q * 0.9) ** 6)) + 0.12 * Math.exp(-q * q * 0.25);
    }
    for (let ch = 0; ch < 3; ch++) img[p + ch] = img[p + ch] * o.light[ch] * k + add;
  }

  // A finger: a capsule from outside, pushed in until it hides the asked share of the figure.
  let covered = 0;
  if (o.finger) {
    const skin = [[0.55, 0.3, 0.2], [0.35, 0.17, 0.1], [0.12, 0.06, 0.035]][r.int(3)].map((v, i) => v * o.exposure * o.light[i]);
    const wide = span * (o.finger > 0.25 ? 0.24 : 0.15);
    const corner = [[-1, -1], [cols + 1, -1], [cols + 1, rows + 1], [-1, rows + 1]][r.int(4)];
    const from = o.fingerAt === 'corner' ? corner : r() < 0.5 ? [r.range(1, cols - 1), r() < 0.5 ? -1 : rows + 1] : [r() < 0.5 ? -1 : cols + 1, r.range(1, rows - 1)];
    const pw = m[6] * from[0] + m[7] * from[1] + m[8];
    const start = [(m[0] * from[0] + m[1] * from[1] + m[2]) / pw, (m[3] * from[0] + m[4] * from[1] + m[5]) / pw];
    const dir = Math.atan2(mid[1] - start[1], mid[0] - start[0]) + r.range(-0.25, 0.25);
    const inFigure = [];
    for (let y = 0; y < height; y += 2) for (let x = 0; x < width; x += 2) {
      const w = back[6] * x + back[7] * y + back[8], u = (back[0] * x + back[1] * y + back[2]) / w, v = (back[3] * x + back[4] * y + back[5]) / w;
      if (u > -0.25 && v > -0.25 && u < cols + 0.25 && v < rows + 0.25) inFigure.push([x, y]);
    }
    const hides = (tip, x, y) => {
      const dx = x - start[0], dy = y - start[1];
      const along = Math.min(tip, dx * Math.cos(dir) + dy * Math.sin(dir));
      return Math.hypot(dx - along * Math.cos(dir), dy - along * Math.sin(dir)) < wide;
    };
    let tip = -wide;
    for (; tip < o.size * 1.5; tip += 3) {
      covered = inFigure.filter(([x, y]) => hides(tip, x, y)).length / inFigure.length;
      if (covered >= o.finger) break;
    }
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) if (hides(tip, x, y)) {
      const p = (y * width + x) * 3, shade = 0.8 + 0.2 * Math.sin(x * 0.03 + y * 0.05);
      for (let ch = 0; ch < 3; ch++) img[p + ch] = skin[ch] * shade;
    }
  }

  let linear = blurPass(img, width, height, o.blur);
  if (o.motion) linear = motionPass(linear, width, height, o.motion, r.range(0, Math.PI));

  const data = new Uint8ClampedArray(width * height * 4);
  for (let i = 0; i < width * height; i++) {
    for (let ch = 0; ch < 3; ch++) {
      const v = TONE[Math.round(4096 * Math.min(1, Math.max(0, linear[i * 3 + ch])))];
      const veiled = v * (1 - o.veil) + 150 * o.veil;
      data[i * 4 + ch] = veiled + (o.noise ? o.noise * GAUSS[Math.floor(r() * 65536)] : 0);
    }
    data[i * 4 + 3] = 255;
  }
  if (o.jpeg) jpegPass(data, width, height, o.jpeg);
  return { width, height, data, covered, homography: m };
}

const paintFigure = (figure) => (u, v) => colorAt(figure, u, v);

return { rng, render, paintFigure, DEFAULTS };
});
