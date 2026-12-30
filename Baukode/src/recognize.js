/*
 * Baukode: from a picture to the symbols of the grid. No libraries, no model: threshold,
 * outline, four lines, homography, colors measured on the figure itself, blurred templates.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./codec.js'), require('./content.js'), require('./draw.js'));
  else root.BaukodeRecognize = factory(root.BaukodeCodec, root.Baukode, root.BaukodeDraw);
})(typeof self !== 'undefined' ? self : this, function (codec, content, draw) {
  'use strict';

  const { FRAME, FIELD, PALETTE, partAt } = draw;
  const { MIN_SIDE, MAX_SIDE } = codec;
  const clock = typeof performance !== 'undefined' ? () => performance.now() : () => Date.now();

  // --- pictures: RGBA bytes at full size and halved ---

  function halve(img) {
    const width = img.width >> 1, height = img.height >> 1;
    const data = new Uint8ClampedArray(width * height * 4);
    const src = img.data, line = img.width * 4;
    for (let y = 0, o = 0; y < height; y++) {
      let i = y * 2 * line;
      for (let x = 0; x < width; x++, i += 8, o += 4) {
        for (let ch = 0; ch < 3; ch++) {
          data[o + ch] = (src[i + ch] + src[i + 4 + ch] + src[i + line + ch] + src[i + line + 4 + ch] + 2) >> 2;
        }
      }
    }
    return { width, height, data, scale: img.scale * 2 };
  }

  /** Full-size pixel coordinates to a halved picture's. */
  const toLevel = (v, scale) => (v + 0.5) / scale - 0.5;

  function sampleRGB(img, x, y, out, at) {
    const { width, height, data } = img;
    const fx = toLevel(x, img.scale), fy = toLevel(y, img.scale);
    let x0 = Math.floor(fx), y0 = Math.floor(fy);
    let tx = fx - x0, ty = fy - y0;
    if (x0 < 0) { x0 = 0; tx = 0; } else if (x0 > width - 2) { x0 = width - 2; tx = 1; }
    if (y0 < 0) { y0 = 0; ty = 0; } else if (y0 > height - 2) { y0 = height - 2; ty = 1; }
    const i = (y0 * width + x0) * 4, j = i + width * 4;
    const a = (1 - tx) * (1 - ty), b = tx * (1 - ty), c = (1 - tx) * ty, d = tx * ty;
    for (let ch = 0; ch < 3; ch++) {
      out[at + ch] = a * data[i + ch] + b * data[i + 4 + ch] + c * data[j + ch] + d * data[j + 4 + ch];
    }
  }

  /*
   * The brightest of the three channels: only black stays dark in it, so the frame stands out
   * from the colored cells whatever they are.
   */
  function brightness(img) {
    const out = new Uint8Array(img.width * img.height);
    const { data } = img;
    for (let i = 0, p = 0; i < out.length; i++, p += 4) out[i] = Math.max(data[p], data[p + 1], data[p + 2]);
    return out;
  }

  // --- homography ---

  /** The projective map that takes four points to four points. */
  function homography(from, to) {
    const rows = [];
    for (let i = 0; i < 4; i++) {
      const [x, y] = from[i], [X, Y] = to[i];
      rows.push([x, y, 1, 0, 0, 0, -X * x, -X * y, X], [0, 0, 0, x, y, 1, -Y * x, -Y * y, Y]);
    }
    for (let c = 0; c < 8; c++) {
      let best = c;
      for (let r = c + 1; r < 8; r++) if (Math.abs(rows[r][c]) > Math.abs(rows[best][c])) best = r;
      if (Math.abs(rows[best][c]) < 1e-10) return null;
      [rows[c], rows[best]] = [rows[best], rows[c]];
      for (let r = 0; r < 8; r++) {
        if (r === c) continue;
        const f = rows[r][c] / rows[c][c];
        if (f) for (let k = c; k < 9; k++) rows[r][k] -= f * rows[c][k];
      }
    }
    return [...rows.map((row, i) => row[8] / row[i]), 1];
  }

  function project(h, u, v) {
    const w = h[6] * u + h[7] * v + h[8];
    return [(h[0] * u + h[1] * v + h[2]) / w, (h[3] * u + h[4] * v + h[5]) / w];
  }

  /** The outer corners of the frame of a grid, in cells; `width` and `height` need not be whole. */
  const frameCorners = (width, height) => [[-FRAME, -FRAME], [width + FRAME, -FRAME], [width + FRAME, height + FRAME], [-FRAME, height + FRAME]];
  const UNIT = [[0, 0], [1, 0], [1, 1], [0, 1]];

  // --- finding the frame ---

  /*
   * Threshold passes: window (a share of the picture's long side), factor of the mean, gap to
   * close, and what to outline: the dark frame, or the light field around it, which is the
   * cleaner of the two when the screen around the figure is dark.
   */
  const PASSES = [
    { window: 24, factor: 0.85, close: 0 }, { window: 70, factor: 0.92, close: 0 },
    { window: 24, factor: 0.85, close: 0, light: true }, { window: 9, factor: 0.8, close: 0 },
    { window: 40, factor: 0.95, close: 0 }, { window: 70, factor: 0.9, close: 1 },
    { window: 24, factor: 0.85, close: 3 }, { window: 24, factor: 0.9, close: 5 },
  ];

  function threshold(bright, width, height, integral, radius, factor) {
    const out = new Uint8Array(width * height);
    const line = width + 1;
    for (let y = 0; y < height; y++) {
      const y0 = Math.max(0, y - radius), y1 = Math.min(height, y + radius + 1);
      for (let x = 0; x < width; x++) {
        const x0 = Math.max(0, x - radius), x1 = Math.min(width, x + radius + 1);
        const sum = integral[y1 * line + x1] - integral[y0 * line + x1] - integral[y1 * line + x0] + integral[y0 * line + x0];
        const mean = sum / ((x1 - x0) * (y1 - y0));
        out[y * width + x] = bright[y * width + x] < mean * factor - 2 ? 1 : 0;
      }
    }
    return out;
  }

  function integralOf(bright, width, height) {
    const out = new Float64Array((width + 1) * (height + 1));
    for (let y = 0; y < height; y++) {
      let row = 0;
      for (let x = 0; x < width; x++) {
        row += bright[y * width + x];
        out[(y + 1) * (width + 1) + x + 1] = out[y * (width + 1) + x + 1] + row;
      }
    }
    return out;
  }

  /** Dark pixels grown by `radius` (a square), so that small gaps in a frame close. */
  function grow(dark, width, height, radius) {
    const pass = (src, lines, lineStep, count, step) => {
      const out = new Uint8Array(src.length);
      for (let l = 0; l < lines; l++) {
        let last = -Infinity;
        for (let i = 0; i < count + radius; i++) {
          if (i < count && src[l * lineStep + i * step]) last = i;
          const j = i - radius;
          if (j >= 0 && last >= j - radius) out[l * lineStep + j * step] = 1;
        }
      }
      return out;
    };
    return pass(pass(dark, height, width, width, 1), width, 1, height, width);
  }

  /**
   * Dark components large enough to be a frame, the largest first. Each has its outer outline:
   * pixels that touch the light reached from outside, not the ones around holes.
   */
  function components(dark, width, height, minSide) {
    const labels = new Int32Array(width * height);
    const stack = new Int32Array(width * height);
    const found = [];
    let label = 0;
    for (let start = 0; start < dark.length; start++) {
      if (!dark[start] || labels[start]) continue;
      label++;
      let top = 0;
      stack[top++] = start;
      labels[start] = label;
      let x0 = width, x1 = 0, y0 = height, y1 = 0;
      while (top) {
        const p = stack[--top];
        const x = p % width, y = (p - x) / width;
        if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y;
        for (let dy = -1; dy <= 1; dy++) {
          const yy = y + dy;
          if (yy < 0 || yy >= height) continue;
          for (let dx = -1; dx <= 1; dx++) {
            const xx = x + dx, q = yy * width + xx;
            if (xx < 0 || xx >= width || !dark[q] || labels[q]) continue;
            labels[q] = label;
            stack[top++] = q;
          }
        }
      }
      const w = x1 - x0 + 1, h = y1 - y0 + 1;
      if (Math.max(w, h) >= minSide && Math.min(w, h) >= minSide * 0.4) found.push({ label, x0, y0, w, h });
    }
    found.sort((a, b) => b.w * b.h - a.w * a.h);
    return found.slice(0, 24).map((box) => ({ ...box, outline: outlineOf(labels, width, box, stack) }));
  }

  function outlineOf(labels, width, box, stack) {
    // Flood from a one pixel border around the box.
    const w = box.w + 2, h = box.h + 2;
    const seen = new Uint8Array(w * h);
    const outline = [];
    let top = 0;
    stack[top++] = 0;
    seen[0] = 1;
    while (top) {
      const p = stack[--top], x = p % w, y = (p - x) / w;
      for (let k = 0; k < 4; k++) {
        const xx = x + (k === 0) - (k === 1), yy = y + (k === 2) - (k === 3);
        if (xx < 0 || yy < 0 || xx >= w || yy >= h || seen[yy * w + xx]) continue;
        seen[yy * w + xx] = 1;
        const inside = xx > 0 && yy > 0 && xx < w - 1 && yy < h - 1;
        if (inside && labels[(yy - 1 + box.y0) * width + xx - 1 + box.x0] === box.label) outline.push([xx - 1 + box.x0, yy - 1 + box.y0]);
        else stack[top++] = yy * w + xx;
      }
    }
    return outline;
  }

  function convexHull(points) {
    const sorted = points.slice().sort((a, b) => a[0] - b[0] || a[1] - b[1]);
    const cross = (o, a, b) => (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0]);
    const half = (list) => {
      const out = [];
      for (const p of list) {
        while (out.length > 1 && cross(out[out.length - 2], out[out.length - 1], p) <= 0) out.pop();
        out.push(p);
      }
      out.pop();
      return out;
    };
    return half(sorted).concat(half(sorted.reverse()));
  }

  function intersect(p, d, q, e) {
    const det = d[0] * e[1] - d[1] * e[0];
    if (Math.abs(det) < 1e-9) return null;
    const t = ((q[0] - p[0]) * e[1] - (q[1] - p[1]) * e[0]) / det;
    return [p[0] + t * d[0], p[1] + t * d[1]];
  }

  /**
   * The hull reduced to four corners: again and again drop the side whose removal, with its
   * neighbours prolonged until they meet, adds the least area. A corner hidden by a finger is
   * a short extra side, so it grows back.
   */
  function hullToQuad(hull) {
    const poly = hull.slice();
    while (poly.length > 4) {
      const n = poly.length;
      let best = -1, bestArea = Infinity, bestPoint = null;
      for (let i = 0; i < n; i++) {
        const a = poly[(i + n - 1) % n], b = poly[i], c = poly[(i + 1) % n], d = poly[(i + 2) % n];
        const u = [b[0] - a[0], b[1] - a[1]], w = [d[0] - c[0], d[1] - c[1]];
        if (u[0] * w[1] - u[1] * w[0] <= 1e-9) continue;
        const p = intersect(b, u, c, w);
        const area = Math.abs((p[0] - b[0]) * (c[1] - b[1]) - (p[1] - b[1]) * (c[0] - b[0])) / 2;
        if (area < bestArea) { bestArea = area; best = i; bestPoint = p; }
      }
      if (best < 0) return null;
      poly[best] = bestPoint;
      poly.splice((best + 1) % n, 1);
    }
    return poly.length === 4 ? poly : null;
  }

  /**
   * Quads from the strongest straight runs of an outline, for frames with something stuck to them.
   * Every outline pixel votes with the direction its light side faces, so a side of the frame
   * never pairs with the inside of another, and four sides must face outwards all around.
   */
  function quadsFromLines(outline, integral, width, height, sign) {
    const turns = 120, step = (2 * Math.PI) / turns, unit = 1.5;
    const stride = width + 1, r = 3;
    const box = (x0, y0, x1, y1) => {
      const a = Math.max(0, x0), b = Math.max(0, y0), c = Math.min(width, x1), d = Math.min(height, y1);
      return c > a && d > b ? (integral[d * stride + c] - integral[b * stride + c] - integral[d * stride + a] + integral[b * stride + a]) / ((c - a) * (d - b)) : 0;
    };
    let ox = 0, oy = 0;
    for (const [x, y] of outline) { ox += x; oy += y; }
    ox /= outline.length; oy /= outline.length;
    let reach = 0;
    for (const [x, y] of outline) reach = Math.max(reach, Math.hypot(x - ox, y - oy));
    const bins = Math.ceil((2 * reach) / unit) + 3;
    const votes = new Float32Array(turns * bins);
    for (const [x, y] of outline) {
      const gx = box(x + 1, y - r, x + 1 + r, y + r + 1) - box(x - r, y - r, x, y + r + 1);
      const gy = box(x - r, y + 1, x + r + 1, y + 1 + r) - box(x - r, y - r, x + r + 1, y);
      if (Math.abs(gx) + Math.abs(gy) < 4) continue;
      const facing = Math.round(Math.atan2(sign * gy, sign * gx) / step) + turns;
      for (let k = -3; k <= 3; k++) {
        const a = (facing + k) % turns;
        const rho = (x - ox) * Math.cos(a * step) + (y - oy) * Math.sin(a * step);
        votes[a * bins + Math.round((rho + reach) / unit)] += 1;
      }
    }
    const lines = [];
    for (let k = 0; k < 11; k++) {
      let top = 0;
      for (let i = 1; i < votes.length; i++) if (votes[i] > votes[top]) top = i;
      if (votes[top] < 9) break;
      const a = Math.floor(top / bins), b = top % bins;
      lines.push({ a, angle: a * step, at: b * unit - reach, votes: votes[top] });
      for (let da = -4; da <= 4; da++) for (let db = -3; db <= 3; db++) {
        if (b + db >= 0 && b + db < bins) votes[((a + da + turns) % turns) * bins + b + db] = 0;
      }
    }
    lines.sort((p, q) => p.a - q.a);
    const meet = (l, m) => {
      const det = Math.sin(m.angle - l.angle);
      return [
        ox + (l.at * Math.sin(m.angle) - m.at * Math.sin(l.angle)) / det,
        oy + (m.at * Math.cos(l.angle) - l.at * Math.cos(m.angle)) / det,
      ];
    };
    const quads = [];
    const least = turns / 9, most = turns / 2 - turns / 9; // 40 to 140 degrees between neighbours
    const apart = (l, m) => { const d = (m.a - l.a + turns) % turns; return d >= least && d <= most; };
    const count = lines.length;
    for (let i = 0; i < count; i++) for (let j = i + 1; j < count; j++) {
      if (!apart(lines[i], lines[j])) continue;
      for (let k = j + 1; k < count; k++) {
        if (!apart(lines[j], lines[k])) continue;
        for (let l = k + 1; l < count; l++) {
          if (!apart(lines[k], lines[l]) || !apart(lines[l], lines[i])) continue;
          const four = [lines[i], lines[j], lines[k], lines[l]];
          const quad = four.map((line, q) => meet(four[(q + 3) % 4], line));
          if (signedArea(quad) <= 0 || !plausible(quad, 24)) continue;
          // Votes against the length of the outline they should cover.
          const around = sideLengths(quad).reduce((x, y) => x + y, 0);
          const sum = four.reduce((x, line) => x + line.votes, 0);
          quads.push({ quad, score: sum * Math.min(1, sum / around) });
        }
      }
    }
    return quads.sort((p, q) => q.score - p.score).slice(0, 14).map((q) => q.quad);
  }

  function signedArea(quad) {
    let s = 0;
    for (let i = 0; i < 4; i++) { const a = quad[i], b = quad[(i + 1) % 4]; s += a[0] * b[1] - a[1] * b[0]; }
    return s / 2;
  }
  const clockwise = (quad) => (signedArea(quad) < 0 ? quad.slice().reverse() : quad);
  const sideLengths = (quad) => quad.map((p, i) => Math.hypot(quad[(i + 1) % 4][0] - p[0], quad[(i + 1) % 4][1] - p[1]));

  /** Convex and not too stretched for a figure seen at a slant. */
  function plausible(quad, minSide) {
    for (let i = 0; i < 4; i++) {
      const a = quad[i], b = quad[(i + 1) % 4], c = quad[(i + 2) % 4];
      const cross = (b[0] - a[0]) * (c[1] - b[1]) - (b[1] - a[1]) * (c[0] - b[0]);
      const sine = cross / (Math.hypot(b[0] - a[0], b[1] - a[1]) * Math.hypot(c[0] - b[0], c[1] - b[1]) + 1e-9);
      if (sine < 0.25) return false;
    }
    const s = sideLengths(quad);
    return Math.min(...s) >= minSide && Math.max(...s) / Math.min(...s) < 8;
  }

  /** A width and height in cells for a frame whose long side has `count` cells, going by its looks. */
  function guessSize(quad, count) {
    const s = sideLengths(quad), across = s[0] + s[2], along = s[1] + s[3];
    return across > along ? [count, Math.max(5, (count * along) / across)] : [Math.max(5, (count * across) / along), count];
  }

  /** The share of points along the four sides where the inside is darker than the outside. */
  function frameSupport(img, quad, width, height) {
    const h = homography(frameCorners(width, height), quad);
    if (!h) return 0;
    const px = new Float32Array(3);
    const at = (u, v) => { const [x, y] = project(h, u, v); sampleRGB(img, x, y, px, 0); return Math.max(px[0], px[1], px[2]); };
    let good = 0, total = 0, weakest = 1;
    for (let side = 0; side < 4; side++) {
      let here = 0;
      for (let i = 0; i < 18; i++) {
        const t = (i + 0.5) / 18;
        const inside = at(...besideFrame(side, t, FRAME / 2, width, height)), outside = at(...besideFrame(side, t, FRAME + FIELD * 0.45, width, height));
        if (outside - inside > 8 && inside < outside * 0.9) here++;
      }
      good += here; total += 18;
      weakest = Math.min(weakest, here / 18);
    }
    return good / total - (weakest < 0.12 ? 0.25 : 0);
  }

  /** The point at the share `t` of a side of the grid, `off` cells outside of it. */
  function besideFrame(side, t, off, width, height) {
    if (side === 0) return [t * width, -off];
    if (side === 1) return [width + off, t * height];
    if (side === 2) return [t * width, height + off];
    return [-off, t * height];
  }

  const DEPTHS = 56;
  /**
   * The frame's corners when the outline is the outer edge of the field around it: from every side
   * inwards to the strongest fall from light to dark, and the median of 24 such depths.
   */
  function frameInside(img, field) {
    const h = homography(UNIT, field);
    if (!h) return null;
    const px = new Float32Array(3), values = new Float32Array(DEPTHS), shift = [];
    for (let side = 0; side < 4; side++) {
      const found = [];
      for (let i = 0; i < 24; i++) {
        const t = 0.12 + (0.76 * (i + 0.5)) / 24;
        for (let k = 0; k < DEPTHS; k++) {
          const d = (0.12 * k) / (DEPTHS - 1);
          const [x, y] = project(h, ...(side === 0 ? [t, d] : side === 1 ? [1 - d, t] : side === 2 ? [t, 1 - d] : [d, t]));
          sampleRGB(img, x, y, px, 0);
          values[k] = Math.max(px[0], px[1], px[2]);
        }
        let at = -1, fall = 8;
        for (let k = 6; k < DEPTHS - 2; k++) if (values[k - 2] - values[k + 2] > fall) { fall = values[k - 2] - values[k + 2]; at = k; }
        if (at > 0) found.push((0.12 * at) / (DEPTHS - 1));
      }
      if (found.length < 10) return null;
      shift.push(median(found));
    }
    const [top, right, bottom, left] = shift;
    return [[left, top], [1 - right, top], [1 - right, 1 - bottom], [left, 1 - bottom]].map(([u, v]) => project(h, u, v));
  }

  // --- how many cells ---

  const ACROSS = 288, LINES = 28;
  /*
   * The outlines of the cells stand at regular places: (FRAME + i) / (count + 2 * FRAME) of the
   * frame's width. For every count from MIN_SIDE to MAX_SIDE: how far the picture's changes at those
   * places rise above the usual, in standard errors. `down`: along the columns, for the height.
   */
  function countScores(img, h, down) {
    const change = new Float32Array(ACROSS), before = new Float32Array(3), after = new Float32Array(3), px = new Float32Array(3);
    for (let l = 0; l < LINES; l++) {
      const t = 0.05 + (0.9 * (l + 0.5)) / LINES;
      for (let i = 0; i < ACROSS; i++) {
        const s = (i + 0.5) / ACROSS;
        const [x, y] = down ? project(h, t, s) : project(h, s, t);
        sampleRGB(img, x, y, px, 0);
        // The change over two samples belongs to the one between them.
        if (i > 1) change[i - 1] += Math.min(90, Math.abs(px[0] - before[0]) + Math.abs(px[1] - before[1]) + Math.abs(px[2] - before[2]));
        before.set(after); after.set(px);
      }
    }
    let mean = 0, square = 0;
    const from = 6, to = ACROSS - 6;
    for (let i = from; i < to; i++) { mean += change[i]; square += change[i] * change[i]; }
    mean /= to - from;
    const spread = Math.sqrt(square / (to - from) - mean * mean) + 1e-6;
    const scores = [];
    for (let count = MIN_SIDE; count <= MAX_SIDE; count++) {
      let sum = 0;
      for (let i = 1; i < count; i++) {
        const at = ((FRAME + i) / (count + 2 * FRAME)) * ACROSS - 0.5, k = Math.floor(at);
        sum += change[k] + (at - k) * (change[k + 1] - change[k]);
      }
      scores.push({ count, score: ((sum / (count - 1) - mean) / spread) * Math.sqrt(count - 1) });
    }
    return scores.sort((a, b) => b.score - a.score);
  }

  // --- corners to a fraction of a pixel ---

  function fitLine(points) {
    let use = points;
    let line = null;
    // Start from the pair of points most others agree with, then least squares on those.
    let best = -1;
    for (let i = 0; i < points.length; i++) for (let j = i + 4; j < points.length; j += 3) {
      const dx = points[j][0] - points[i][0], dy = points[j][1] - points[i][1], len = Math.hypot(dx, dy);
      if (len < 1e-6) continue;
      let near = 0;
      for (const p of points) if (Math.abs((p[0] - points[i][0]) * dy - (p[1] - points[i][1]) * dx) / len < 0.75 * points.unit) near++;
      if (near > best) { best = near; line = { p: points[i], d: [dx / len, dy / len] }; }
    }
    if (!line || best < 6) return null;
    for (let round = 0; round < 2; round++) {
      const { p, d } = line;
      use = points.filter((q) => Math.abs((q[0] - p[0]) * d[1] - (q[1] - p[1]) * d[0]) < 0.75 * points.unit);
      if (use.length < 5) return line;
      let mx = 0, my = 0;
      for (const q of use) { mx += q[0]; my += q[1]; }
      mx /= use.length; my /= use.length;
      let xx = 0, xy = 0, yy = 0;
      for (const q of use) { const a = q[0] - mx, b = q[1] - my; xx += a * a; xy += a * b; yy += b * b; }
      const angle = 0.5 * Math.atan2(2 * xy, xx - yy);
      line = { p: [mx, my], d: [Math.cos(angle), Math.sin(angle)] };
    }
    return line;
  }

  /** Moves the sides of a frame of about width x height cells to its edge, looking `reach` cells to both sides. */
  function refine(img, quad, width, height, reach) {
    const h = homography(frameCorners(width, height), quad);
    if (!h) return quad;
    const cell = cellSize(quad, width, height);
    const steps = Math.max(9, Math.min(33, Math.round((2 * reach * cell) / img.scale) * 2 + 1));
    const px = new Float32Array(3), values = new Float32Array(steps);
    const lines = [];
    for (let side = 0; side < 4; side++) {
      const points = [];
      points.unit = Math.max(1, cell * 0.06);
      for (let i = 0; i < 36; i++) {
        const point = (off) => besideFrame(side, (i + 0.5) / 36, off, width, height);
        for (let k = 0; k < steps; k++) {
          const [x, y] = project(h, ...point(FRAME + ((k / (steps - 1)) * 2 - 1) * reach));
          sampleRGB(img, x, y, px, 0);
          values[k] = Math.max(px[0], px[1], px[2]);
        }
        // The strongest rise from dark (inside) to light (outside).
        let at = -1, rise = 7;
        for (let k = 1; k < steps - 1; k++) if (values[k + 1] - values[k - 1] > rise) { rise = values[k + 1] - values[k - 1]; at = k; }
        if (at < 0) continue;
        const slope = (k) => (k < 1 || k > steps - 2 ? 0 : values[k + 1] - values[k - 1]);
        const a = slope(at - 1), b = slope(at), c = slope(at + 1), bend = a - 2 * b + c;
        const shift = bend < 0 ? Math.max(-0.5, Math.min(0.5, (0.5 * (a - c)) / bend)) : 0;
        points.push(project(h, ...point(FRAME + (((at + shift) / (steps - 1)) * 2 - 1) * reach)));
      }
      const line = points.length >= 8 ? fitLine(points) : null;
      const a = quad[side], b = quad[(side + 1) % 4];
      lines.push(line || { p: a, d: [b[0] - a[0], b[1] - a[1]] });
    }
    const next = lines.map((line, i) => { const before = lines[(i + 3) % 4]; return intersect(before.p, before.d, line.p, line.d); });
    if (next.some((p) => !p) || !plausible(next, 20)) return quad;
    // A corner may not run away further than the search did.
    if (next.some((p, i) => Math.hypot(p[0] - quad[i][0], p[1] - quad[i][1]) > cell * reach * 4)) return quad;
    return next;
  }

  // --- templates: what a cell looks like at several sharpnesses ---

  const GRID = 9; // sample points across a cell
  const POINTS = GRID * GRID;
  const at = (i) => 0.1 + (0.8 * i) / (GRID - 1);
  const BLURS = [0.03, 0.055, 0.09, 0.16, 0.25];

  /** For shape and flip: at each sample point the shares of ink and of black line; the rest is ground. */
  const TEMPLATES = (() => {
    const fine = 40, pad = 20, wide = fine + 2 * pad;
    const all = [];
    for (const sigma of BLURS) {
      const kernel = [];
      const radius = Math.min(pad - 1, Math.ceil(sigma * fine * 2.5));
      let sum = 0;
      // A sample point lies between two fine pixels, half a pixel from both.
      for (let k = 1 - radius; k <= radius; k++) { const g = Math.exp(-((k - 0.5) ** 2) / (2 * (sigma * fine) ** 2)); kernel.push(g); sum += g; }
      const bank = [];
      for (let flip = 0; flip < 2; flip++) for (let shape = 0; shape < 4; shape++) {
        const ink = new Float32Array(wide * wide), line = new Float32Array(wide * wide);
        for (let y = 0; y < wide; y++) for (let x = 0; x < wide; x++) {
          // Outside of the cell the neighbour is unknown: take the cell's own edge.
          const cx = Math.min(fine - 1, Math.max(0, x - pad)), cy = Math.min(fine - 1, Math.max(0, y - pad));
          const inside = x >= pad - 1 && x <= pad + fine && y >= pad - 1 && y <= pad + fine;
          let part = partAt(shape, 0, flip, (cx + 0.5) / fine, (cy + 0.5) / fine);
          if (part === 'line' && !inside) part = partAt(shape, 0, flip, Math.min(0.97, Math.max(0.03, (cx + 0.5) / fine)), Math.min(0.97, Math.max(0.03, (cy + 0.5) / fine)));
          ink[y * wide + x] = part === 'ink' ? 1 : 0;
          line[y * wide + x] = part === 'line' ? 1 : 0;
        }
        const blurred = (src) => {
          const out = new Float32Array(POINTS);
          for (let j = 0; j < GRID; j++) for (let i = 0; i < GRID; i++) {
            const cx = Math.floor(pad + at(i) * fine - 0.5 + 1e-6), cy = Math.floor(pad + at(j) * fine - 0.5 + 1e-6);
            let v = 0;
            for (let dy = 1 - radius; dy <= radius; dy++) {
              const yy = Math.min(wide - 1, Math.max(0, cy + dy)) * wide;
              for (let dx = 1 - radius; dx <= radius; dx++) v += kernel[dy + radius - 1] * kernel[dx + radius - 1] * src[yy + Math.min(wide - 1, Math.max(0, cx + dx))];
            }
            out[j * GRID + i] = v / (sum * sum);
          }
          return out;
        };
        bank.push({ ink: blurred(ink), line: blurred(line) });
      }
      // Points near the edge see the neighbours; the blurrier, the less they count.
      const weight = new Float32Array(POINTS);
      let total = 0;
      for (let i = 0; i < POINTS; i++) {
        const x = at(i % GRID), y = at(Math.floor(i / GRID)), edge = Math.min(x, y, 1 - x, 1 - y);
        weight[i] = 1 - Math.exp(-(((edge + 0.02) / (sigma + 0.05)) ** 2));
        total += weight[i];
      }
      for (let i = 0; i < POINTS; i++) weight[i] /= total;
      all.push({ bank, weight, sigma });
    }
    return all;
  })();

  // --- reading the grid ---

  // The mean misfit of the reference cells: the worst before the frame is refined and after, and
  // one so good that no other size is looked at.
  const LOOK_COST = 0.3, REF_COST = 0.24, SURE_COST = 0.06;
  // How many counts of cells are considered each way and how many pairs of them; what the scores of
  // a pair must come to (cells have 4 even when badly blurred, usually over 10), and how far a pair
  // may be behind the best.
  const COUNTS = 3, PAIRS = 5, LEAST_SCORE = 2.5, SCORE_GAP = 4;

  const NOMINAL = PALETTE.map((c) => c.map((v, ch) => v / PALETTE[4][ch]));
  const median = (list) => { const s = list.slice().sort((a, b) => a - b); return s[s.length >> 1]; };
  const distance = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]);

  /**
   * How bright cream is at each place: a plane per channel through the cream field around the
   * frame, without the points that something covers.
   */
  function creamField(img, h, width, height) {
    const spots = [];
    const px = new Float32Array(3);
    for (let i = 0; i < 20; i++) {
      for (let side = 0; side < 4; side++) {
        const [u, v] = besideFrame(side, ((i + 0.5) / 20) * 1.1 - 0.05, 0.62, width, height);
        const [x, y] = project(h, u, v);
        if (x < 0 || y < 0 || x > (img.width - 1) * img.scale || y > (img.height - 1) * img.scale) continue;
        sampleRGB(img, x, y, px, 0);
        spots.push({ u: u / width - 0.5, v: v / height - 0.5, rgb: [px[0], px[1], px[2]] });
      }
    }
    if (spots.length < 12) return null;
    let keep = spots;
    let planes = null;
    const start = [0, 1, 2].map((ch) => median(spots.map((s) => s.rgb[ch])));
    keep = spots.filter((s) => s.rgb.every((v, ch) => Math.abs(v - start[ch]) < 0.45 * start[ch] + 6));
    for (let round = 0; round < 4; round++) {
      if (keep.length < 10) break;
      planes = [0, 1, 2].map((ch) => plane(keep, ch));
      const off = spots.map((s) => Math.max(...s.rgb.map((v, ch) => Math.abs(v - valueOf(planes[ch], s.u, s.v)))));
      const limit = Math.max(5, 2.5 * median(off));
      keep = spots.filter((_, i) => off[i] < limit);
    }
    if (!planes) planes = start.map((v) => [v, 0, 0]);
    return (u, v) => planes.map((p) => Math.max(8, valueOf(p, u / width - 0.5, v / height - 0.5)));
  }
  const valueOf = (p, u, v) => p[0] + p[1] * u + p[2] * v;

  function plane(spots, ch) {
    // Normal equations with a slight pull of the slopes to zero.
    let s1 = 0, su = 0, sv = 0, suu = 0.3, suv = 0, svv = 0.3, b0 = 0, b1 = 0, b2 = 0;
    for (const { u, v, rgb } of spots) {
      const z = rgb[ch];
      s1++; su += u; sv += v; suu += u * u; suv += u * v; svv += v * v; b0 += z; b1 += z * u; b2 += z * v;
    }
    const det = s1 * (suu * svv - suv * suv) - su * (su * svv - suv * sv) + sv * (su * suv - suu * sv);
    return [
      (b0 * (suu * svv - suv * suv) - su * (b1 * svv - suv * b2) + sv * (b1 * suv - suu * b2)) / det,
      (s1 * (b1 * svv - suv * b2) - b0 * (su * svv - suv * sv) + sv * (su * b2 - b1 * sv)) / det,
      (s1 * (suu * b2 - b1 * suv) - su * (su * b2 - b1 * sv) + b0 * (su * suv - suu * sv)) / det,
    ];
  }

  /** The samples of one cell divided by cream at that place: 1 is cream, near 0 is black. */
  function sampleCell(img, h, width, cream, cell, out) {
    const r = Math.floor(cell / width), c = cell % width;
    const white = cream(c + 0.5, r + 0.5);
    let o = cell * POINTS * 3;
    for (let j = 0; j < GRID; j++) for (let i = 0; i < GRID; i++, o += 3) {
      const [x, y] = project(h, c + at(i), r + at(j));
      sampleRGB(img, x, y, out, o);
      out[o] /= white[0]; out[o + 1] /= white[1]; out[o + 2] /= white[2];
    }
  }

  /** The sample points of a full square, without its middle dot and its edges. */
  const PLAIN_POINTS = Array.from({ length: POINTS }, (_, i) => i).filter((i) => {
    const x = at(i % GRID), y = at(Math.floor(i / GRID));
    return Math.min(x, y, 1 - x, 1 - y) >= 0.15 && Math.hypot(x - 0.5, y - 0.5) >= 0.22;
  });
  const SORTED = new Float32Array(PLAIN_POINTS.length);

  /** Median color of a full square. */
  function squareColor(patches, cell) {
    return [0, 1, 2].map((ch) => {
      for (let i = 0; i < PLAIN_POINTS.length; i++) SORTED[i] = patches[(cell * POINTS + PLAIN_POINTS[i]) * 3 + ch];
      SORTED.sort();
      return SORTED[SORTED.length >> 1];
    });
  }

  /** What each color should look like here, given how dark black is. */
  function expected(black) {
    return NOMINAL.map((c) => c.map((v, ch) => black[ch] + ((v - NOMINAL[0][ch]) / (1 - NOMINAL[0][ch])) * (1 - black[ch])));
  }

  /** Distance between colors where a common grey offset counts for less than half. */
  function hazeless(rgb, want) {
    const o = Math.max(0, Math.min(0.35, 0.6 * (rgb[0] + rgb[1] + rgb[2] - want[0] - want[1] - want[2]) / 3));
    return Math.hypot(rgb[0] - want[0] - o, rgb[1] - want[1] - o, rgb[2] - want[2] - o);
  }

  /** How badly the reference cells fit, 0 is best, and the colors they show; null when nothing is black. */
  function fitRefs(patches, refs) {
    const seen = refs.map((ref) => ({ color: ref.color, rgb: squareColor(patches, ref.cell) }));
    let best = null;
    for (const { color, rgb: black } of seen) {
      if (color !== 0 || Math.max(...black) > 0.93) continue;
      const want = expected(black);
      let cost = 0;
      for (const s of seen) cost += Math.min(0.35, hazeless(s.rgb, want[s.color]));
      if (!best || cost < best.cost) best = { cost, want };
    }
    if (!best) return null;
    const colors = best.want.map((want, color) => {
      const mine = seen.filter((s) => s.color === color && distance(s.rgb, want) < 0.33).map((s) => s.rgb);
      if (!mine.length) return want;
      // Of several, those near the one that looks most like it should.
      mine.sort((a, b) => distance(a, want) - distance(b, want));
      const good = mine.filter((rgb) => distance(rgb, mine[0]) <= 0.15);
      return [0, 1, 2].map((ch) => good.reduce((sum, m) => sum + m[ch], 0) / good.length);
    });
    return { cost: best.cost / refs.length, colors };
  }

  // The middle of a cell and its four corners: the places a haze must cover to be one.
  const ZONES = 5;
  const ZONE = Uint8Array.from({ length: POINTS }, (_, i) => {
    const x = at(i % GRID) - 0.5, y = at(Math.floor(i / GRID)) - 0.5;
    return Math.hypot(x, y) < 0.22 ? 0 : 1 + (x > 0 ? 1 : 0) + (y > 0 ? 2 : 0);
  });
  const ZONE_SIZE = Array.from({ length: ZONES }, (_, z) => ZONE.filter((v) => v === z).length);
  const OFFSET = new Float32Array(16 * ZONES);
  const PLAIN = new Float32Array(16); // the misfit before haze is forgiven
  const HAZE = 0.7;
  const NEIGHBOURS = 0.5;

  /** Squared difference of a cell from each of the 16 symbols; `out` gets them. */
  function compare(patches, cell, templates, flip, colors, out) {
    const { bank, weight } = templates;
    const [black, , , , cream] = colors;
    let p = cell * POINTS * 3;
    out.fill(0);
    OFFSET.fill(0);
    for (let i = 0; i < POINTS; i++, p += 3) {
      const w = weight[i];
      for (let shape = 0; shape < 4; shape++) {
        const t = bank[flip * 4 + shape];
        const ink = t.ink[i], line = t.line[i], ground = 1 - ink - line;
        const r = patches[p] - ground * cream[0] - line * black[0];
        const g = patches[p + 1] - ground * cream[1] - line * black[1];
        const b = patches[p + 2] - ground * cream[2] - line * black[2];
        for (let color = 0; color < 4; color++) {
          const c = colors[color];
          const dr = r - ink * c[0], dg = g - ink * c[1], db = b - ink * c[2];
          const d = dr * dr + dg * dg + db * db;
          out[color * 4 + shape] += w * (d < 0.25 ? d : 0.25);
          OFFSET[ZONE[i] * 16 + color * 4 + shape] += (dr + dg + db) / 3;
        }
      }
    }
    // Haze from a reflection adds grey everywhere in a cell: what all its parts share costs less.
    for (let s = 0; s < 16; s++) {
      let o = 0.2;
      for (let z = 0; z < ZONES; z++) o = Math.min(o, OFFSET[z * 16 + s] / ZONE_SIZE[z]);
      o = Math.max(0, o);
      PLAIN[s] = out[s];
      out[s] = Math.max((1 - HAZE) * out[s], out[s] - HAZE * 3 * o * o);
    }
  }

  /** Reads every `every`-th cell; the cost is of those. */
  function classify(patches, format, colors, templates, every) {
    const { width, height } = format, count = width * height;
    const symbols = new Uint8Array(count), confidence = new Float32Array(count), residual = new Float32Array(count);
    const costs = new Float32Array(16);
    const isRef = new Uint8Array(count), refColor = new Uint8Array(count), lead = new Float32Array(count);
    for (const ref of format.refs) { isRef[ref.cell] = 1; refColor[ref.cell] = ref.color; }
    let sum = 0;
    for (let cell = 0; cell < count; cell += every) {
      if (isRef[cell]) {
        // A reference cell that does not look like itself says that something covers this place.
        const off = distance(squareColor(patches, cell), colors[refColor[cell]]);
        lead[cell] = Math.log(0.02 / (off * off + 0.004));
        continue;
      }
      compare(patches, cell, templates, (Math.floor(cell / width) + (cell % width)) % 2, colors, costs);
      let best = 0, second = -1;
      for (let s = 1; s < 16; s++) {
        if (costs[s] < costs[best]) { second = best; best = s; } else if (second < 0 || costs[s] < costs[second]) second = s;
      }
      symbols[cell] = best;
      residual[cell] = PLAIN[best];
      // The lead over the runner-up against the misfit that is left.
      lead[cell] = Math.log((costs[second] - costs[best] + 1e-5) / (PLAIN[best] + 0.004));
      sum += Math.min(0.05, costs[best]);
    }
    if (every > 1) return { symbols, confidence, residual, cost: sum };
    // What hides one cell usually hides its neighbours: they have a say.
    for (let r = 0; r < height; r++) for (let c = 0; c < width; c++) {
      let around = 0, near = 0;
      for (const [dr, dc] of [[0, 1], [1, 0], [0, -1], [-1, 0]]) {
        const rr = r + dr, cc = c + dc;
        if (rr < 0 || cc < 0 || rr >= height || cc >= width) continue;
        around += Math.min(2, lead[rr * width + cc]); near++;
      }
      confidence[r * width + c] = Math.exp(lead[r * width + c] + (NEIGHBOURS * around) / near);
    }
    return { symbols, confidence, residual, cost: sum };
  }

  /** Colors measured again on the cells that are surely read: follows tints the references miss. */
  function relearn(patches, format, colors, read, templates) {
    const { width, height } = format;
    const sums = Array.from({ length: 5 }, () => [0, 0, 0, 0]);
    const isRef = new Set(format.refs.map((r) => r.cell));
    for (let cell = 0; cell < width * height; cell++) {
      if (isRef.has(cell) || read.confidence[cell] < 1.5 || read.residual[cell] > 0.03) continue;
      const color = read.symbols[cell] >> 2, shape = read.symbols[cell] & 3;
      const flip = (Math.floor(cell / width) + (cell % width)) % 2;
      const t = templates.bank[flip * 4 + shape];
      const base = cell * POINTS;
      for (let i = 0; i < POINTS; i++) {
        const which = t.ink[i] > 0.93 ? color : 1 - t.ink[i] - t.line[i] > 0.93 ? 4 : -1;
        if (which < 0) continue;
        const s = sums[which];
        s[3]++;
        for (let ch = 0; ch < 3; ch++) s[ch] += patches[(base + i) * 3 + ch];
      }
    }
    return colors.map((c, i) => (sums[i][3] < 60 ? c : c.map((v, ch) => 0.25 * v + (0.75 * sums[i][ch]) / sums[i][3])));
  }

  const cellSize = (quad, width, height) => Math.sqrt(Math.abs(signedArea(quad)) / ((width + 2 * FRAME) * (height + 2 * FRAME)));

  /** The smallest of the halved pictures in which something of `size` pixels still has `least`. */
  function levelFor(levels, size, least) {
    let img = levels[0];
    for (const level of levels) if (size / level.scale >= least) img = level;
    return img;
  }

  /** `corners`, the figure's top left one first, as a frame of one size: only the reference cells are looked at. */
  function lookAtRefs(img, corners, format) {
    const { width, height, refs } = format;
    const h = homography(frameCorners(width, height), corners);
    const cream = h && creamField(img, h, width, height);
    if (!cream) return null;
    const patches = new Float32Array(width * height * POINTS * 3);
    for (const { cell } of refs) sampleCell(img, h, width, cream, cell, patches);
    const fit = fitRefs(patches, refs);
    return fit && { ...fit, h, cream, patches, corners, format };
  }

  /**
   * The sizes and turns a frame may have, the likeliest first in `list`, and in `size` the likeliest
   * numbers of cells along its top and its side. The counts of cells come from their
   * outlines, the reference cells decide. A figure on its side has its height along the frame's top.
   */
  function guesses(levels, quad) {
    const h = homography(UNIT, quad);
    if (!h) return { list: [], size: null };
    const img = levelFor(levels, Math.min(...sideLengths(quad)), 170);
    const across = countScores(img, h, false), along = countScores(img, h, true);
    const pairs = [];
    for (const a of across.slice(0, COUNTS)) for (const b of along.slice(0, COUNTS)) pairs.push({ a: a.count, b: b.count, score: a.score + b.score });
    pairs.sort((p, q) => q.score - p.score);
    const list = [];
    for (const { a, b, score } of pairs.slice(0, PAIRS)) {
      if (score < LEAST_SCORE || score < pairs[0].score - SCORE_GAP) break;
      const level = levelFor(levels, cellSize(quad, a, b), 14);
      for (let turn = 0; turn < 4; turn++) {
        const format = turn % 2 ? codec.formatOf(b, a) : codec.formatOf(a, b);
        const looked = format && lookAtRefs(level, quad.slice(turn).concat(quad.slice(0, turn)), format);
        if (looked && looked.cost < LOOK_COST) list.push(looked);
      }
      if (list.some((l) => l.cost < SURE_COST)) break;
    }
    list.sort((p, q) => p.cost - q.cost);
    // The right one fits far better than the others; those are only tried when it is a close call.
    return {
      list: list.filter((l) => l.cost <= 1.5 * list[0].cost + 0.02).slice(0, 3),
      size: pairs[0].score < LEAST_SCORE ? null : [pairs[0].a, pairs[0].b],
    };
  }

  /** Reads the grid of one guess. Returns { result, ... }: what is worth showing, or null. */
  function readGrid(levels, guess, attempt) {
    const { format } = guess, { width, height } = format;
    const cell = cellSize(guess.corners, width, height), img = levelFor(levels, cell, 14);
    let corners = refine(img, guess.corners, width, height, 0.3);
    corners = refine(img, corners, width, height, 0.14);
    const looked = lookAtRefs(img, corners, format);
    if (!looked || looked.cost > REF_COST) return null;
    const { h, cream, patches } = looked;
    for (let i = 0; i < width * height; i++) sampleCell(img, h, width, cream, i, patches);
    let { colors } = looked;
    // A fifth of the cells is enough to judge the sharpness of a large figure.
    const every = width * height > 100 ? (width % 5 ? 5 : 7) : 1;
    let templates = TEMPLATES[0], least = Infinity;
    for (const t of TEMPLATES) {
      const { cost } = classify(patches, format, colors, t, every);
      if (cost < least) { least = cost; templates = t; }
    }
    let read = classify(patches, format, colors, templates, 1);
    let best = null;
    for (let round = 0; ; round++) {
      attempt.decodes++;
      const result = content.decode(read.symbols, read.confidence, format);
      const view = { result, format, corners, homography: h, colors, read, sharpness: templates.sigma, cellPixels: cell, refCost: looked.cost };
      if (result) return view;
      if (!best || read.cost < best.read.cost) best = view;
      if (round === 2) return best;
      colors = relearn(patches, format, colors, read, templates);
      read = classify(patches, format, colors, templates, 1);
    }
  }

  /**
   * image: { width, height, data: RGBA bytes }. options: { budget: ms after which to give up }.
   * Returns { ok, kind, text, mark, ..., view, quads, time, decodes }; view is what was seen, for
   * showing: its corners start at the figure's top left one, view.format has the size.
   */
  function recognize(image, options = {}) {
    const started = clock();
    const budget = options.budget || Infinity;
    const levels = [{ width: image.width, height: image.height, data: image.data, scale: 1 }];
    while (Math.max(levels[levels.length - 1].width, levels[levels.length - 1].height) > 200) levels.push(halve(levels[levels.length - 1]));
    const side = (l) => Math.max(l.width, l.height);
    // Look for the frame in a picture of up to 800 px first, then in larger ones.
    const search = levels.filter((l) => side(l) <= 800).slice(0, 1);
    for (let i = levels.length - 1; i >= 0; i--) if (side(levels[i]) > 800 && side(levels[i]) <= 2600) search.push(levels[i]);
    if (!search.length) search.push(levels[levels.length - 1]);

    const attempt = { decodes: 0 };
    const tried = [];
    let best = null;
    /** One outline as the frame's outer edge, or as the outer edge of the field around it. */
    const tryQuad = (outline, light) => {
      let quad = light ? frameInside(levels[0], outline) : outline;
      if (!quad) return false;
      const near = 0.03 * Math.sqrt(Math.abs(signedArea(quad)));
      if (tried.some((t) => t.every((p) => quad.some((q) => Math.hypot(p[0] - q[0], p[1] - q[1]) < near)))) return false;
      // The frame's thickness is not known yet: a few numbers of cells stand for all.
      let support = 0, size = null;
      for (const count of [10, 15, 21]) {
        const guess = guessSize(quad, count), s = frameSupport(levels[0], quad, ...guess);
        if (s > support) { support = s; size = guess; }
      }
      if (support < 0.35) return false;
      if (support < 0.6) {
        // Perhaps the right frame, only not quite in place.
        quad = refine(levels[0], quad, ...size, 0.35);
        support = frameSupport(levels[0], quad, ...size);
        if (support < 0.6) return false;
      }
      tried.push(quad);
      for (let pass = 0; ; pass++) {
        const { list, size: seen } = guesses(levels, quad);
        for (const guess of list) {
          const view = readGrid(levels, guess, attempt);
          if (view && (view.result || !best || view.refCost < best.refCost)) best = view;
          if (view && view.result) return true;
        }
        if (pass || !seen) return false;
        // A corner that was half a cell off spoils the count of a long side: move the sides, count again.
        const level = levelFor(levels, cellSize(quad, ...seen), 14), moved = refine(level, quad, ...seen, 0.35);
        const most = Math.max(...moved.map((p, i) => Math.hypot(p[0] - quad[i][0], p[1] - quad[i][1])));
        if (most < 0.15 * cellSize(quad, ...seen)) return false;
        quad = moved;
      }
    };
    // An outline may be the frame's or the field's, whatever was being looked for.
    const tryOutline = (quad, light) => tryQuad(quad, light) || tryQuad(quad, !light);
    const finish = () => {
      const time = clock() - started;
      const result = best && best.result;
      return { ok: Boolean(result), ...(result || {}), view: best, quads: tried, time, decodes: attempt.decodes };
    };

    for (const level of search) {
      const { width, height, scale } = level;
      const bright = brightness(level);
      const integral = integralOf(bright, width, height);
      const long = Math.max(width, height);
      const up = (p) => [(p[0] + 0.5) * scale - 0.5, (p[1] + 0.5) * scale - 0.5];
      const leftovers = [];
      for (const { window, factor, close, light } of PASSES) {
        let marked = threshold(bright, width, height, integral, Math.round(long / window), factor);
        if (light) marked = marked.map((v) => 1 - v);
        if (close) {
          const invert = (v) => 1 - v;
          marked = grow(grow(marked, width, height, close).map(invert), width, height, close).map(invert);
        }
        for (const part of components(marked, width, height, 40)) {
          if (clock() - started > budget) return finish();
          if (part.w >= width - 2 && part.h >= height - 2) continue;
          part.light = light;
          const hull = convexHull(part.outline);
          const quad = hull.length >= 4 ? hullToQuad(hull) : null;
          if (quad && plausible(quad, 24)) {
            if (tryOutline(clockwise(quad).map(up), light)) return finish();
          }
          leftovers.push(part);
        }
      }
      for (const part of leftovers) {
        for (const quad of quadsFromLines(part.outline, integral, width, height, part.light ? -1 : 1)) {
          if (tryOutline(quad.map(up), part.light)) return finish();
          if (clock() - started > budget) return finish();
        }
      }
    }
    return finish();
  }

  return { recognize, homography, project, frameCorners, halve, countScores };
});
