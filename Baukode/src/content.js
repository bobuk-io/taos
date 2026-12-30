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
