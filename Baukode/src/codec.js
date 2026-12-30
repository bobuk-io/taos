/*
 * Baukode: the codec. A kind and some bytes to the cells of a figure and back: sizes, layout, check
 * and error correction. What the bytes mean is content.js; pixels are recognize.js.
 * Runs in a browser (global BaukodeCodec) and in node (require). README.md has the format.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.BaukodeCodec = factory();
})(typeof self !== 'undefined' ? self : this, function () {
  'use strict';

  const COLORS = ['black', 'blue', 'yellow', 'red'];
  const SHAPES = ['square', 'circle', 'triangleA', 'triangleB'];
  const CREAM = 4; // color index of the cream reference cell; never a data color

  const VERSION = 1;
  const MIN_SIDE = 7, MAX_SIDE = 24, MAX_BYTES = 255;
  const CHECK_BYTES = 6;
  const HEAD_BYTES = 1 + CHECK_BYTES; // version and kind, and the check
  // Parity bytes that erasures may never use up: with none left every input is a codeword.
  const RESERVED_PARITY = 2;
  const CHECK_PREFIX = 'baukode/1:';
  const MASK_PREFIX = 'baukode/mask';
  /*
   * How much of the codeword may be parity, in 48ths: a quarter, a third, 7/16, 9/16. The encoder
   * takes the most that leaves room for the content, the reader tries them all. A size chosen by
   * the encoder has at least 7/16 unless the content is too long for that.
   */
  const LEVELS = [12, 16, 21, 27];
  const AUTO_LEVEL = 21;
  const FILLER = 13; // the symbol of a cell that is left over: a red circle

  /**
   * Why there is no figure. code: 'empty', 'bad-text', 'bad-size', 'too-small', 'too-long';
   * needs: { width, height } that would do, or null.
   */
  class BaukodeError extends Error {
    constructor(code, message, needs = null) { super(message); this.name = 'BaukodeError'; this.code = code; this.needs = needs; }
  }

  // --- sizes and layout ---

  /**
   * Reference cells: the corners, the middle, and one for each of `down` x `across` blocks of about
   * six cells: the block's middle moved one step towards the figure's middle, along the row where
   * block row + block column is even, along the column otherwise.
   */
  function referenceCells(width, height) {
    const refs = [];
    const add = (row, col, color) => refs.push({ cell: row * width + col, color });
    add(0, 0, 0); add(0, width - 1, 3); add(height - 1, width - 1, 1); add(height - 1, 0, 2);
    const midRow = height >> 1, midCol = width >> 1;
    add(midRow, midCol, CREAM);
    const blocks = (side) => Math.max(2, Math.floor((side + 3) / 6));
    const down = blocks(height), across = blocks(width);
    let color = 1;
    for (let i = 0; i < down; i++) for (let j = 0; j < across; j++) {
      let row = Math.floor(((2 * i + 1) * height) / (2 * down)), col = Math.floor(((2 * j + 1) * width) / (2 * across));
      if ((i + j) % 2) row += Math.sign(down - 1 - 2 * i); else col += Math.sign(across - 1 - 2 * j);
      if (Math.abs(row - midRow) <= 1 && Math.abs(col - midCol) <= 1) continue; // too near the middle cell
      add(row, col, color);
      color = (color + 1) % 4;
    }
    return refs.sort((a, b) => a.cell - b.cell);
  }

  /**
   * The data cells in the order of a walk along the rows, the first from left to right, the next
   * from right to left. Every two of them are a byte, high four bits first; one may be left over.
   */
  function dataCells(width, height, refs) {
    const taken = new Uint8Array(width * height);
    for (const { cell } of refs) taken[cell] = 1;
    const path = [];
    for (let row = 0; row < height; row++) for (let i = 0; i < width; i++) {
      const cell = row * width + (row % 2 ? width - 1 - i : i);
      if (!taken[cell]) path.push(cell);
    }
    return path;
  }

  const formats = new Map();
  /** { width, height, refs, bytes, total, spare, parities } of a size, or null when there is no such size. */
  function formatOf(width, height) {
    const key = width * 256 + height;
    if (formats.has(key)) return formats.get(key);
    const whole = (v) => Number.isInteger(v) && v >= MIN_SIDE && v <= MAX_SIDE;
    if (!whole(width) || !whole(height)) return null;
    const refs = referenceCells(width, height), path = dataCells(width, height, refs);
    const total = path.length >> 1, bytes = [];
    for (let i = 0; i < total; i++) bytes.push([path[2 * i], path[2 * i + 1]]);
    // Even numbers, rounded up.
    const parities = LEVELS.map((share) => 2 * Math.ceil((total * share) / 96));
    const format = total > MAX_BYTES ? null : { width, height, refs, bytes, total, spare: path.length % 2 ? path[path.length - 1] : -1, parities };
    formats.set(key, format);
    return format;
  }

  /** How many content bytes a size holds with at least `level` 48ths of parity. */
  function capacity(format, level = LEVELS[0]) {
    return format.total - format.parities[LEVELS.indexOf(level)] - HEAD_BYTES;
  }

  /** The sizes of about one proportion (width / height), from the smallest. */
  function sizesOf(aspect) {
    const list = [];
    for (let side = MIN_SIDE; side <= MAX_SIDE; side++) {
      const other = Math.floor(side * (aspect >= 1 ? aspect : 1 / aspect) + 0.5);
      const format = aspect >= 1 ? formatOf(other, side) : formatOf(side, other);
      if (format) list.push(format);
    }
    return list;
  }

  /** The smallest size of a proportion that holds so many bytes with enough parity, or the largest if it holds them at all. */
  function smallest(count, aspect) {
    const list = sizesOf(aspect), last = list[list.length - 1];
    return list.find((f) => capacity(f, AUTO_LEVEL) >= count) || (last && capacity(last) >= count ? last : null);
  }

  // --- GF(256), polynomial 0x11d, generator 2 ---

  const EXP = new Uint8Array(512);
  const LOG = new Uint8Array(256);
  for (let i = 0, x = 1; i < 255; i++) {
    EXP[i] = EXP[i + 255] = x;
    LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  const mul = (a, b) => (a && b ? EXP[LOG[a] + LOG[b]] : 0);
  const inv = (a) => EXP[255 - LOG[a]];

  /** Systematic Reed-Solomon: returns message followed by `parity` bytes. */
  function rsEncode(message, parity) {
    // Generator with the roots 2^0 .. 2^(parity-1), highest power first.
    let gen = [1];
    for (let i = 0; i < parity; i++) {
      const next = new Array(gen.length + 1).fill(0);
      for (let j = 0; j < gen.length; j++) {
        next[j] ^= gen[j];
        next[j + 1] ^= mul(gen[j], EXP[i]);
      }
      gen = next;
    }
    const out = new Uint8Array(message.length + parity);
    out.set(message);
    for (let i = 0; i < message.length; i++) {
      const factor = out[i];
      if (factor) for (let j = 1; j < gen.length; j++) out[i + j] ^= mul(gen[j], factor);
    }
    out.set(message);
    return out;
  }

  function syndromes(word, parity) {
    const out = new Uint8Array(parity);
    for (let i = 0; i < parity; i++) {
      let s = 0;
      for (let j = 0; j < word.length; j++) s = mul(s, EXP[i]) ^ word[j];
      out[i] = s;
    }
    return out;
  }

  /**
   * Corrects errors and erasures; 2 * errors + erasures <= parity.
   * Returns { word, errors, erasures } or null. `errors` counts wrong bytes outside the
   * erased positions, `erasures` the erased bytes that really were wrong.
   */
  function rsDecode(received, parity, erased, synd = syndromes(received, parity)) {
    const n = received.length;
    if (erased.length > parity) return null;
    if (synd.every((s) => !s)) return { word: Uint8Array.from(received), errors: 0, erasures: 0 };

    // Polynomials below have the lowest power first. The locator starts with the erasures.
    let locator = new Uint8Array(parity + 1);
    locator[0] = 1;
    erased.forEach((pos, k) => {
      const x = EXP[(n - 1 - pos) % 255];
      for (let j = k + 1; j > 0; j--) locator[j] ^= mul(locator[j - 1], x);
    });
    // Berlekamp-Massey continued from the erasure locator.
    let prev = Uint8Array.from(locator);
    let length = erased.length;
    for (let step = erased.length; step < parity; step++) {
      let delta = 0;
      for (let j = 0; j <= step; j++) delta ^= mul(locator[j], synd[step - j]);
      for (let j = parity; j > 0; j--) prev[j] = prev[j - 1];
      prev[0] = 0;
      if (!delta) continue;
      const next = new Uint8Array(parity + 1);
      for (let j = 0; j <= parity; j++) next[j] = locator[j] ^ mul(delta, prev[j]);
      if (2 * length <= step + erased.length) {
        length = step + 1 + erased.length - length;
        const scale = inv(delta);
        for (let j = 0; j <= parity; j++) prev[j] = mul(locator[j], scale);
      }
      locator = next;
    }
    let degree = parity;
    while (degree > 0 && !locator[degree]) degree--;
    if (degree !== length || 2 * (degree - erased.length) + erased.length > parity) return null;

    // Roots, then Forney with first root 2^0.
    const omega = new Uint8Array(parity);
    for (let i = 0; i < parity; i++) {
      for (let j = 0; j <= Math.min(i, degree); j++) omega[i] ^= mul(locator[j], synd[i - j]);
    }
    const word = Uint8Array.from(received);
    const isErased = new Uint8Array(n);
    for (const pos of erased) isErased[pos] = 1;
    let roots = 0;
    let errors = 0;
    let erasures = 0;
    for (let pos = 0; pos < n; pos++) {
      const power = (n - 1 - pos) % 255;
      const xi = EXP[(255 - power) % 255];
      let value = 0;
      for (let j = degree; j >= 0; j--) value = mul(value, xi) ^ locator[j];
      if (value) continue;
      roots++;
      let num = 0;
      for (let j = parity - 1; j >= 0; j--) num = mul(num, xi) ^ omega[j];
      let den = 0, step = 1;
      const xi2 = mul(xi, xi);
      for (let j = 1; j <= degree; j += 2) {
        den ^= mul(locator[j], step);
        step = mul(step, xi2);
      }
      if (!den) return null;
      const magnitude = mul(mul(num, inv(den)), EXP[power]);
      word[pos] ^= magnitude;
      if (isErased[pos]) erasures += magnitude ? 1 : 0;
      else errors++;
    }
    if (roots !== degree) return null;
    return syndromes(word, parity).some((s) => s) ? null : { word, errors, erasures };
  }

  // --- SHA-256: the check bytes and the mask ---

  const SHA_K = new Uint32Array(64);
  const SHA_H = new Uint32Array(8);
  for (let candidate = 2, count = 0; count < 64; candidate++) {
    let prime = true;
    for (let d = 2; d * d <= candidate; d++) if (candidate % d === 0) { prime = false; break; }
    if (!prime) continue;
    const frac = (v) => ((v - Math.floor(v)) * 0x100000000) >>> 0;
    if (count < 8) SHA_H[count] = frac(Math.sqrt(candidate));
    SHA_K[count++] = frac(Math.cbrt(candidate));
  }

  function sha256(bytes) {
    const size = ((bytes.length + 9 + 63) >> 6) << 6;
    const block = new Uint8Array(size);
    block.set(bytes);
    block[bytes.length] = 0x80;
    const view = new DataView(block.buffer);
    view.setUint32(size - 4, bytes.length * 8);
    const h = Uint32Array.from(SHA_H);
    const w = new Uint32Array(64);
    const rot = (x, k) => (x >>> k) | (x << (32 - k));
    for (let at = 0; at < size; at += 64) {
      for (let i = 0; i < 16; i++) w[i] = view.getUint32(at + i * 4);
      for (let i = 16; i < 64; i++) {
        const a = w[i - 15], b = w[i - 2];
        w[i] = w[i - 16] + w[i - 7] + (rot(a, 7) ^ rot(a, 18) ^ (a >>> 3)) + (rot(b, 17) ^ rot(b, 19) ^ (b >>> 10));
      }
      let [a, b, c, d, e, f, g, k] = h;
      for (let i = 0; i < 64; i++) {
        const t1 = (k + (rot(e, 6) ^ rot(e, 11) ^ rot(e, 25)) + ((e & f) ^ (~e & g)) + SHA_K[i] + w[i]) | 0;
        const t2 = ((rot(a, 2) ^ rot(a, 13) ^ rot(a, 22)) + ((a & b) ^ (a & c) ^ (b & c))) | 0;
        k = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2) | 0;
      }
      [a, b, c, d, e, f, g, k].forEach((v, i) => { h[i] += v; });
    }
    const out = new Uint8Array(32);
    h.forEach((v, i) => new DataView(out.buffer).setUint32(i * 4, v));
    return out;
  }

  const ascii = (text) => Uint8Array.from(text, (ch) => ch.charCodeAt(0));

  /** The first 6 bytes of SHA-256 of the prefix and everything before the check. */
  function checkBytes(head) {
    const prefix = ascii(CHECK_PREFIX), input = new Uint8Array(prefix.length + head.length);
    input.set(prefix);
    input.set(head, prefix.length);
    return sha256(input).subarray(0, CHECK_BYTES);
  }

  // Fixed whitening: SHA-256 of "baukode/mask" + block number, so no content looks empty.
  const MASK = new Uint8Array(256);
  for (let i = 0; i < 8; i++) MASK.set(sha256(ascii(MASK_PREFIX + i)), i * 32);

  // --- figures ---

  function chooseFormat(count, { width, height, aspect }) {
    if (width === undefined && height === undefined) {
      const wanted = aspect === undefined ? 1 : aspect;
      if (!(wanted > 0) || !sizesOf(wanted).length) throw new BaukodeError('bad-size', `no size has the proportion ${wanted}`);
      const format = smallest(count, wanted);
      if (format) return format;
      const square = smallest(count, 1);
      throw new BaukodeError('too-long', `${count} bytes do not fit into any figure of this proportion`, square && { width: square.width, height: square.height });
    }
    const format = formatOf(width, height);
    if (!format) throw new BaukodeError('bad-size', `the sides must be ${MIN_SIDE} to ${MAX_SIDE} cells, with at most ${MAX_BYTES} bytes in all`);
    if (capacity(format) >= count) return format;
    const next = smallest(count, width / height) || smallest(count, 1);
    if (!next) throw new BaukodeError('too-long', `${count} bytes do not fit into any figure`);
    throw new BaukodeError('too-small', `${width} x ${height} is too small, ${next.width} x ${next.height} would do`, { width: next.width, height: next.height });
  }

  /**
   * size: { width, height } exactly, { aspect } for the smallest of about that proportion, or
   * nothing for the smallest square. Returns { width, height, kind, parity, word, cells }; cells in
   * reading order: { color, shape, ref }, shape is null on reference cells. Throws BaukodeError.
   */
  function encodeBytes(kind, bytes, size = {}) {
    const format = chooseFormat(bytes.length, size);
    const parity = format.parities.findLast((p) => format.total - p - HEAD_BYTES >= bytes.length);
    const message = new Uint8Array(format.total - parity), end = message.length - CHECK_BYTES;
    message[0] = (VERSION << 4) | kind;
    message.set(bytes, 1);
    message.set(checkBytes(message.subarray(0, end)), end);
    const word = rsEncode(message, parity);
    return { width: format.width, height: format.height, kind, parity, word, cells: cellsFromWord(word, format) };
  }

  function cellsFromWord(word, format) {
    const cells = new Array(format.width * format.height);
    const data = (symbol) => ({ color: symbol >> 2, shape: symbol & 3, ref: false });
    for (const { cell, color } of format.refs) cells[cell] = { color, shape: null, ref: true };
    format.bytes.forEach(([high, low], i) => {
      const value = word[i] ^ MASK[i];
      cells[high] = data(value >> 4);
      cells[low] = data(value & 15);
    });
    if (format.spare >= 0) cells[format.spare] = data(FILLER);
    return cells;
  }

  /**
   * symbols: Uint8Array per cell, color * 4 + shape (reference cells and the spare one ignored).
   * confidence: per cell, any scale, higher is surer; without it only errors are corrected.
   * accept(kind, bytes): what the content (with the zeros after it) means, or null to refuse.
   * Tries growing numbers of erasures up to all parity but RESERVED_PARITY, least sure bytes first,
   * with every share of parity; takes only what passes the check. Returns null when nothing does.
   */
  function decodeBytes(symbols, confidence, format, accept) {
    const { total } = format;
    const word = new Uint8Array(total);
    format.bytes.forEach(([high, low], i) => { word[i] = ((symbols[high] << 4) | symbols[low]) ^ MASK[i]; });
    let order = [];
    if (confidence) {
      const sure = format.bytes.map(([high, low]) => Math.min(confidence[high], confidence[low]));
      order = sure.map((_, i) => i).sort((a, b) => sure[a] - sure[b] || a - b);
    }
    // All roots of a smaller parity are roots of a larger one, so one row of syndromes serves all.
    const all = syndromes(word, format.parities[LEVELS.length - 1]);
    const plans = format.parities.map((parity) => ({
      parity, step: Math.max(2, 2 * (parity >> 4)), most: confidence ? parity - RESERVED_PARITY : 0, synd: all.subarray(0, parity),
    }));
    for (let round = 0; ; round++) {
      let more = false;
      for (const { parity, step, most, synd } of plans) {
        if ((round - 1) * step >= most && round > 0) continue;
        more = true;
        const count = Math.min(most, round * step);
        const erased = order.slice(0, count);
        const fixed = rsDecode(word, parity, erased, synd);
        const content = fixed && open(fixed.word.subarray(0, total - parity), accept);
        if (!content) continue;
        const wrong = [];
        for (let i = 0; i < total; i++) if (fixed.word[i] !== word[i]) wrong.push(i);
        return {
          content, parity, errors: fixed.errors, erased: count, wrongBytes: wrong, erasedBytes: erased,
          cells: cellsFromWord(fixed.word, format),
        };
      }
      if (!more) return null;
    }
  }

  function open(message, accept) {
    const end = message.length - CHECK_BYTES;
    const check = checkBytes(message.subarray(0, end));
    for (let i = 0; i < CHECK_BYTES; i++) if (check[i] !== message[end + i]) return null;
    return message[0] >> 4 === VERSION ? accept(message[0] & 15, message.subarray(1, end)) : null;
  }

  return {
    COLORS, SHAPES, CREAM, VERSION, MIN_SIDE, MAX_SIDE, MAX_BYTES, CHECK_BYTES, HEAD_BYTES, RESERVED_PARITY, LEVELS, AUTO_LEVEL, FILLER,
    BaukodeError, formatOf, capacity, sizesOf, encodeBytes, decodeBytes, cellsFromWord, rsEncode, rsDecode, sha256, MASK,
  };
});
