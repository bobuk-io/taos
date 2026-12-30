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
/*
 * Baukode: what the bytes of a figure mean. Any text, and a few links written shorter; the format
 * of the figure itself (codec.js) knows only a kind and bytes.
 * Runs in a browser (global Baukode) and in node (require). README.md has the format.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./codec.js'));
  else root.Baukode = factory(root.BaukodeCodec);
})(typeof self !== 'undefined' ? self : this, function (codec) {
  'use strict';

  const { BaukodeError } = codec;
  const CONTACT = 0, INVITE = 1, TRANSFER = 2, SAFETY = 3, TEXT = 4, SHORT = 5;
  const NAMES = ['contact', 'invite', 'transfer', 'safety', 'text', 'text'];

  const ascii = (text) => Uint8Array.from(text, (ch) => ch.charCodeAt(0));

  // --- groups of six bits, and large numbers ---

  const URL64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  const BASE62 = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  const DIGITS = '0123456789';

  /** Values 0..63, the first in the highest bits; the last byte is filled with zeros. */
  function packSix(values) {
    const out = new Uint8Array(Math.ceil((values.length * 6) / 8));
    values.forEach((v, i) => {
      const at = (i * 6) >> 3, shifted = v << (10 - ((i * 6) & 7));
      out[at] |= shifted >> 8;
      if (shifted & 255) out[at + 1] |= shifted & 255;
    });
    return out;
  }

  /** Bits behind the end of `bytes` are zeros. */
  function unpackSix(bytes, count) {
    return Array.from({ length: count }, (_, i) => {
      const at = (i * 6) >> 3, pair = ((bytes[at] || 0) << 8) | (bytes[at + 1] || 0);
      return (pair >> (10 - ((i * 6) & 7))) & 63;
    });
  }

  const pack64 = (text) => packSix(Array.from(text, (ch) => URL64.indexOf(ch)));
  const unpack64 = (bytes, length) => unpackSix(bytes, length).map((v) => URL64[v]).join('');

  /** A whole number written in the digits of `alphabet`, as `size` bytes, highest first; null if larger. */
  function packNumber(text, alphabet, size) {
    const out = new Uint8Array(size);
    for (const ch of text) {
      let carry = alphabet.indexOf(ch);
      for (let i = size - 1; i >= 0; i--) { carry += out[i] * alphabet.length; out[i] = carry & 255; carry >>= 8; }
      if (carry) return null;
    }
    return out;
  }

  function unpackNumber(bytes, alphabet) {
    const number = Uint8Array.from(bytes);
    let out = '';
    while (number.some((v) => v)) {
      let rest = 0;
      for (let i = 0; i < number.length; i++) { rest = rest * 256 + number[i]; number[i] = Math.floor(rest / alphabet.length); rest %= alphabet.length; }
      out = alphabet[rest] + out;
    }
    return out || alphabet[0];
  }

  // --- parts of links ---

  /*
   * 1 to 64 base64url characters: a length byte and six bits a character. Bit 7 of the length says
   * that the bits behind the last whole byte are zeros and are left out.
   */
  function packToken(text) {
    const packed = pack64(text), whole = (text.length * 6) >> 3;
    if (whole === packed.length || packed[whole] === 0) return [0x80 | text.length, ...packed.subarray(0, whole)];
    return [text.length, ...packed];
  }

  /*
   * An origin: form * 64 + length, then the name. Form 0: https, host; 1: https, host, port; 2: http,
   * host, port (0: none); 3: the whole origin in ASCII. In forms 0-2 the host's characters take six
   * bits each, `_` standing for `.`; the port two bytes.
   */
  const ORIGIN = /^(https?):\/\/(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(?::([1-9][0-9]{0,4}))?$/;
  /** Bytes, or null when the origin has no short form. */
  function packOrigin(origin) {
    const parts = ORIGIN.exec(origin);
    const port = parts ? Number(parts[3] || 0) : 0;
    if (!parts || port > 65535) return null;
    const [, scheme, host] = parts;
    const plain = /^[A-Za-z0-9.-]+$/.test(host), name = plain ? host : origin;
    if (name.length > 63) return null;
    if (!plain) return [192 | name.length, ...ascii(name)];
    const form = scheme === 'http' ? 2 : port ? 1 : 0;
    return [(form << 6) | name.length, ...pack64(host.replace(/\./g, '_')), ...(form ? [port >> 8, port & 255] : [])];
  }

  const percent = (text) => text.replace(/[^A-Za-z0-9._~-]/g, (ch) => '%' + ch.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0'));
  const unpercent = (text) => text.replace(/%([0-9A-Fa-f]{2})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));

  const CONTACT_LINK = /^taos:\/\/contact-bundle\/([A-Za-z0-9_-]{16})$/;
  const INVITE_LINK = /^taos:\/\/invite\?server=([^&]*)&code=([A-Za-z0-9_-]{1,64})$/;
  const TRANSFER_LINK = /^taos:\/\/link-device\?v=2&server=([^&]*)&t=([A-Za-z0-9_-]{1,64})&s=([A-Za-z0-9_-]{43})&k=([A-Za-z0-9_-]{43})$/;
  const SAFETY_LINK = /^taos:\/\/safety-code\/([A-Za-z0-9]{1,43})\/([A-Za-z0-9]{1,43})\/([0-9]{60})$/;

  /** The short form of a TaoS link, or null when the text is not one or would come back changed. */
  function packLink(text, mark) {
    let kind, parts, m;
    if ((m = CONTACT_LINK.exec(text))) { kind = CONTACT; parts = [[mark], pack64(m[1])]; }
    else if ((m = INVITE_LINK.exec(text))) { kind = INVITE; parts = [packOrigin(unpercent(m[1])), packToken(m[2])]; }
    else if ((m = TRANSFER_LINK.exec(text))) {
      kind = TRANSFER;
      parts = [packOrigin(unpercent(m[1])), packToken(m[2]), pack64(m[3]).subarray(0, 32), pack64(m[4]).subarray(0, 32)];
    } else if ((m = SAFETY_LINK.exec(text))) {
      kind = SAFETY;
      parts = [packNumber(m[1], BASE62, 32), packNumber(m[2], BASE62, 32), packNumber(m[3], DIGITS, 25)];
    }
    if (!m || parts.some((part) => !part)) return null;
    const bytes = Uint8Array.from(parts.flatMap((part) => [...part]));
    const back = unpackLink(kind, bytes);
    return back && back.text === text ? { kind, bytes } : null;
  }

  function unpackLink(kind, bytes) {
    let at = 0;
    const take = (count) => { at += count; return bytes.subarray(at - count, at); };
    const token = () => {
      const [head = 0] = take(1), length = head & 127;
      return unpack64(take(head & 128 ? (length * 6) >> 3 : Math.ceil((length * 6) / 8)), length);
    };
    const origin = () => {
      const [head = 0] = take(1), form = head >> 6, length = head & 63;
      if (form === 3) return String.fromCharCode(...take(length));
      const host = unpack64(take(Math.ceil((length * 6) / 8)), length).replace(/_/g, '.');
      const [high = 0, low = 0] = form ? take(2) : [];
      return `${form === 2 ? 'http' : 'https'}://${host}${high || low ? `:${high * 256 + low}` : ''}`;
    };
    let text, mark = null;
    if (kind === CONTACT) {
      [mark = 0] = take(1);
      text = `taos://contact-bundle/${unpack64(take(12), 16)}`;
    } else if (kind === INVITE) {
      const server = origin(), code = token();
      text = `taos://invite?server=${percent(server)}&code=${code}`;
    } else if (kind === TRANSFER) {
      const server = origin(), id = token(), secret = unpack64(take(32), 43), key = unpack64(take(32), 43);
      text = `taos://link-device?v=2&server=${percent(server)}&t=${id}&s=${secret}&k=${key}`;
    } else {
      const first = unpackNumber(take(32), BASE62), second = unpackNumber(take(32), BASE62);
      text = `taos://safety-code/${first}/${second}/${unpackNumber(take(25), DIGITS).padStart(60, '0')}`;
    }
    return at <= bytes.length ? { text, mark } : null;
  }

  // --- any text ---

  /*
   * Short text: six bits a character. 0 ends the text, 1-61 are the characters below, 62 is
   * "https://", 63 makes the next letter a capital.
   */
  const COMMON = '\0abcdefghijklmnopqrstuvwxyz0123456789 .,-_/:?&=%#+@!\'"();*~$\n|';
  const HTTPS = 62, CAPITAL = 63;

  function packShort(text) {
    const values = [];
    for (let i = 0; i < text.length; i++) {
      const ch = text[i], small = ch >= 'A' && ch <= 'Z' ? ch.toLowerCase() : ch;
      if (text.startsWith('https://', i)) { values.push(HTTPS); i += 7; continue; }
      if (small !== ch) values.push(CAPITAL);
      const v = COMMON.indexOf(small);
      if (v < 1) return null;
      values.push(v);
    }
    return packSix(values);
  }

  function unpackShort(bytes) {
    let out = '', capital = false;
    for (const v of unpackSix(bytes, Math.floor((bytes.length * 8) / 6))) {
      if (v === 0) break;
      if (v === CAPITAL) { capital = true; continue; }
      out += v === HTTPS ? 'https://' : capital ? COMMON[v].toUpperCase() : COMMON[v];
      capital = false;
    }
    return out;
  }

  function packText(text) {
    if (!text) throw new BaukodeError('empty', 'there is nothing to write');
    // Zero bytes fill the figure behind the text; half of a surrogate pair has no UTF-8.
    if (/\0/.test(text) || !text.isWellFormed()) throw new BaukodeError('bad-text', 'the text has a zero character or half of a surrogate pair');
    const long = new TextEncoder().encode(text), short = packShort(text);
    return short && short.length < long.length ? { kind: SHORT, bytes: short } : { kind: TEXT, bytes: long };
  }

  const pack = (text, mark) => packLink(text, mark) || packText(text);

  /** What a figure's bytes say: { kind, text, mark }, or null. `bytes` may have zeros behind the content. */
  function unpack(kind, bytes) {
    let text, mark = null;
    if (kind === TEXT) {
      let end = bytes.length;
      while (end && !bytes[end - 1]) end--;
      try { text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes.subarray(0, end)); } catch { return null; }
    } else if (kind === SHORT) text = unpackShort(bytes);
    else if (kind <= SAFETY) {
      const link = unpackLink(kind, bytes);
      if (!link) return null;
      ({ text, mark } = link);
    } else return null;
    // One text has one spelling: the bytes must be those the encoder writes, and zeros behind them.
    let same;
    try { same = pack(text, mark || 0); } catch { return null; }
    if (same.kind !== kind || same.bytes.length > bytes.length) return null;
    for (let i = 0; i < bytes.length; i++) if (bytes[i] !== (same.bytes[i] || 0)) return null;
    return { kind: NAMES[kind], text, mark };
  }

  /** One byte that says which server a contact code belongs to: a hint for the message, not a secret. */
  function serverMark(origin) {
    return codec.sha256(new TextEncoder().encode(origin.trim().toLowerCase().replace(/\/+$/, '')))[0];
  }

  /**
   * text: any text or link. options: { width, height } or { aspect } or nothing (see encodeBytes),
   * and { mark: 0..255 }, which only a contact code keeps. Returns what encodeBytes does, `kind`
   * being its name. Throws BaukodeError.
   */
  function encode(text, options = {}) {
    const { kind, bytes } = pack(text, options.mark || 0);
    return { ...codec.encodeBytes(kind, bytes, options), kind: NAMES[kind] };
  }

  /** Symbols of a grid to { kind, text, mark, ... } or null; see decodeBytes. */
  function decode(symbols, confidence, format) {
    const got = codec.decodeBytes(symbols, confidence, format, unpack);
    if (!got) return null;
    const { content, ...rest } = got;
    return { ...content, ...rest };
  }

  return { encode, decode, pack, unpack, serverMark, packNumber, unpackNumber, URL64, BASE62 };
});
/*
 * Baukode: the figure's geometry and its drawing as SVG. The unit is one cell; the grid's
 * top left corner is (0, 0), a black frame lies around the grid, a cream field around the frame.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.BaukodeDraw = factory();
})(typeof self !== 'undefined' ? self : this, function () {
  'use strict';

  // In the codec's color order: black, blue, yellow, red, cream.
  const PALETTE = [[0x0d, 0x0d, 0x0d], [0x1a, 0x4b, 0xb8], [0xe8, 0xb5, 0x16], [0xe0, 0x3a, 0x1e], [0xf0, 0xec, 0xe6]];
  const FRAME = 0.25;
  const FIELD = 0.75;
  const MARGIN = FRAME + FIELD;
  const LINE = 1 / 27;
  const CIRCLE = 0.36;
  const DOT = 0.14; // the dot in the middle of every reference cell

  const hex = (index) => '#' + PALETTE[index].map((v) => v.toString(16).padStart(2, '0')).join('');

  /** Corner of a triangle's right angle: 0 top left, 1 top right, 2 bottom right, 3 bottom left. */
  function triangleCorner(shape, row, col) {
    return ((row + col) % 2 ? 1 : 0) + (shape === 3 ? 2 : 0);
  }
  const TRIANGLES = [
    [[0, 0], [1, 0], [0, 1]], [[0, 0], [1, 0], [1, 1]], [[1, 0], [1, 1], [0, 1]], [[0, 0], [1, 1], [0, 1]],
  ];

  const num = (v) => String(Math.round(v * 1000) / 1000);

  /** figure: { width, height, cells }, what encode returned. pixels: the longer side of the whole figure. */
  function toSVG({ width, height, cells }, pixels = 440) {
    const wide = width + 2 * MARGIN, high = height + 2 * MARGIN, unit = pixels / Math.max(wide, high);
    const black = hex(0);
    const cream = hex(4);
    const half = FRAME / 2;
    const parts = [
      `<svg xmlns="http://www.w3.org/2000/svg" width="${num(unit * wide)}" height="${num(unit * high)}" viewBox="${-MARGIN} ${-MARGIN} ${wide} ${high}">`,
      `<rect x="${-MARGIN}" y="${-MARGIN}" width="${wide}" height="${high}" fill="${cream}"/>`,
      `<g stroke="${black}" stroke-width="${num(LINE)}" stroke-linejoin="bevel">`,
    ];
    cells.forEach((cell, i) => {
      const r = Math.floor(i / width);
      const c = i % width;
      const full = cell.ref || cell.shape === 0;
      const fill = hex(cell.color);
      parts.push(`<rect x="${c}" y="${r}" width="1" height="1" fill="${full ? fill : cream}"/>`);
      if (cell.ref) {
        parts.push(`<circle cx="${c + 0.5}" cy="${r + 0.5}" r="${DOT}" fill="${cell.color === 4 ? black : cream}" stroke="none"/>`);
      } else if (cell.shape === 1) {
        parts.push(`<circle cx="${c + 0.5}" cy="${r + 0.5}" r="${CIRCLE}" fill="${fill}"/>`);
      } else if (cell.shape > 1) {
        const points = TRIANGLES[triangleCorner(cell.shape, r, c)].map(([x, y]) => `${c + x},${r + y}`).join(' ');
        parts.push(`<polygon points="${points}" fill="${fill}"/>`);
      }
    });
    parts.push('</g>');
    parts.push(`<rect x="${-half}" y="${-half}" width="${width + FRAME}" height="${height + FRAME}" fill="none" stroke="${black}" stroke-width="${FRAME}"/>`);
    parts.push('</svg>');
    return parts.join('');
  }

  /** Signed distance from the triangle's long side, positive inside. */
  function triangleDepth(corner, x, y) {
    const d = corner === 0 ? 1 - x - y : corner === 1 ? x - y : corner === 2 ? x + y - 1 : y - x;
    return d * Math.SQRT1_2;
  }

  /** What a cell shows at (x, y) in 0..1: 'ink', 'line' or 'ground'. shape null: a reference cell. */
  function partAt(shape, row, col, x, y) {
    const edge = Math.min(x, y, 1 - x, 1 - y);
    if (edge < LINE / 2) return 'line';
    if (shape === null) return Math.hypot(x - 0.5, y - 0.5) < DOT ? 'ground' : 'ink';
    if (shape === 0) return 'ink';
    const depth = shape === 1
      ? CIRCLE - Math.hypot(x - 0.5, y - 0.5)
      : triangleDepth(triangleCorner(shape, row, col), x, y);
    if (Math.abs(depth) < LINE / 2) return 'line';
    return depth > 0 ? 'ink' : 'ground';
  }

  /** Palette index at a point of the figure, or -1 outside of it. */
  function colorAt({ width, height, cells }, u, v) {
    if (u < -MARGIN || v < -MARGIN || u >= width + MARGIN || v >= height + MARGIN) return -1;
    if (u < -FRAME || v < -FRAME || u >= width + FRAME || v >= height + FRAME) return 4;
    if (u < 0 || v < 0 || u >= width || v >= height) return 0;
    const c = Math.floor(u);
    const r = Math.floor(v);
    const cell = cells[r * width + c];
    const part = partAt(cell.ref ? null : cell.shape, r, c, u - c, v - r);
    if (part === 'line') return 0;
    if (part === 'ink') return cell.color;
    return cell.color === 4 ? 0 : 4;
  }

  return { PALETTE, FRAME, FIELD, MARGIN, LINE, CIRCLE, DOT, hex, triangleCorner, partAt, colorAt, toSVG };
});
