'use strict';
// node --test test/*.test.js
const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const codec = require('../src/codec.js');
const { encode, decode, pack, serverMark } = require('../src/content.js');
const { rng } = require('../bench/scene.js');
const { randomText, pick, base64, account, BASE62 } = require('../bench/texts.js');

const SIZES = [];
for (let w = codec.MIN_SIDE; w <= codec.MAX_SIDE; w++) for (let h = codec.MIN_SIDE; h <= codec.MAX_SIDE; h++) if (codec.formatOf(w, h)) SIZES.push(codec.formatOf(w, h));
const SOME = [[9, 9], [12, 12], [20, 20], [23, 23], [16, 10], [10, 16], [20, 8], [24, 7], [7, 7], [7, 24]].map((s) => codec.formatOf(...s));

const bytes = (r, n) => Uint8Array.from({ length: n }, () => r.int(256));
const symbolsOf = (cells) => Uint8Array.from(cells, (c) => (c.ref ? 0 : c.color * 4 + c.shape));
const read = (figure, confidence = null) => decode(symbolsOf(figure.cells), confidence, codec.formatOf(figure.width, figure.height));
const choose = (r, n, count) => {
  const list = Array.from({ length: n }, (_, i) => i);
  for (let i = 0; i < count; i++) { const j = i + r.int(n - i); [list[i], list[j]] = [list[j], list[i]]; }
  return list.slice(0, count);
};
/** Changes one or both cells of a codeword byte to something else. */
function damage(r, symbols, [high, low]) {
  const which = r.int(3);
  if (which !== 1) symbols[high] = (symbols[high] + 1 + r.int(15)) % 16;
  if (which !== 0) symbols[low] = (symbols[low] + 1 + r.int(15)) % 16;
}
/** Text that fills a size at its least parity. */
const fill = (r, format, level) => pick(r, 'ABCDEFGH', codec.capacity(format, level));

test('every size: reference cells, pairs and the spare cell cover the grid once', () => {
  assert.equal(SIZES.length, 321);
  for (const { width, height, refs, bytes: pairs, spare, total, parities } of SIZES) {
    const all = [...refs.map((r) => r.cell), ...pairs.flat(), ...(spare < 0 ? [] : [spare])].sort((a, b) => a - b);
    assert.deepEqual(all, Array.from({ length: width * height }, (_, i) => i));
    assert.ok(total <= 255);
    for (let color = 0; color < 4; color++) assert.ok(refs.filter((r) => r.color === color).length >= 2);
    for (const [a, b] of pairs) {
      const rows = Math.abs(Math.floor(a / width) - Math.floor(b / width)), cols = Math.abs((a % width) - (b % width));
      assert.ok(rows <= 1 && cols <= 2, `${width} x ${height}`);
    }
    for (const p of parities) assert.ok(p % 2 === 0 && p < total - codec.HEAD_BYTES);
  }
});

test('SHA-256 agrees with node', () => {
  const r = rng(1);
  for (let i = 0; i < 200; i++) {
    const data = bytes(r, i);
    assert.equal(Buffer.from(codec.sha256(data)).toString('hex'), crypto.createHash('sha256').update(data).digest('hex'));
  }
});

test('round trip of every kind in every size that holds it', () => {
  const r = rng(2);
  for (const kind of ['contact', 'invite', 'transfer', 'safety', 'web', 'note']) {
    for (const { width, height } of SIZES) {
      const text = randomText(r, kind), mark = r.int(256);
      let figure;
      try { figure = encode(text, { width, height, mark }); } catch (error) { assert.equal(error.code, 'too-small'); continue; }
      const got = read(figure);
      assert.equal(got.text, text);
      assert.equal(got.mark, kind === 'contact' ? mark : null);
      assert.equal(got.kind, { web: 'text', note: 'text' }[kind] || kind);
      assert.equal(got.wrongBytes.length, 0);
    }
  }
});

test('the sizes chosen for the usual contents', () => {
  const r = rng(3);
  const size = (kind, options) => { const f = encode(randomText(r, kind), options); return `${f.width}x${f.height}/${f.parity}`; };
  assert.equal(size('contact'), '9x9/16');
  assert.equal(size('invite'), '12x12/30');
  assert.equal(size('transfer'), '20x20/86');
  assert.equal(size('safety'), '19x19/78');
  assert.equal(size('invite', { aspect: 16 / 10 }), '16x10/34');
  assert.equal(size('invite', { aspect: 10 / 16 }), '10x16/34');
});

test('any origin and any code of an invitation come back letter for letter', () => {
  const r = rng(4);
  const origins = ['https://a.b', 'https://chat.example.org', 'https://chat.example.org:8443', 'http://localhost:8080', 'http://127.0.0.1', 'http://[::1]:80', 'https://under_score.example.org', `https://${'x'.repeat(63)}`];
  for (const origin of origins) for (let length = 1; length <= 64; length++) {
    const text = `taos://invite?server=${encodeURIComponent(origin)}&code=${pick(r, `${BASE62}-_`, length)}`;
    const figure = encode(text);
    assert.equal(figure.kind, 'invite', text);
    assert.equal(read(figure).text, text);
    const move = `taos://link-device?v=2&server=${encodeURIComponent(origin)}&t=${pick(r, `${BASE62}-_`, length)}&s=${base64(r, 32)}&k=${base64(r, 32)}`;
    if (length < 30) { assert.equal(encode(move).kind, 'transfer'); assert.equal(read(encode(move)).text, move); }
  }
  // https and no port: six bits a letter of the host, and one byte.
  assert.equal(pack('taos://invite?server=https%3A%2F%2Fchat.example.org&code=0123456789abcdefghij', 0).bytes.length, 1 + 12 + 1 + 15);
});

test('account ids with zeros in front', () => {
  const r = rng(5);
  const { unpackNumber } = require('../src/content.js');
  const ids = [0, 1, 7, 31, 32].map((zeros) => unpackNumber(Uint8Array.from({ length: 32 }, (_, i) => (i < zeros ? 0 : 1 + r.int(255))), BASE62));
  for (const a of ids) for (const b of ids) {
    const text = `taos://safety-code/${a}/${b}/${'0'.repeat(58)}42`;
    assert.equal(encode(text).kind, 'safety');
    assert.equal(read(encode(text)).text, text);
  }
});

test('links written in another way are text, and come back as they were', () => {
  const r = rng(6);
  const s = base64(r, 32), k = base64(r, 32), id = account(r);
  for (const text of [
    'taos://invite?server=https://chat.example.org&code=abc', 'taos://invite?code=abc&server=https%3A%2F%2Fchat.example.org',
    'taos://invite?server=https%3a%2f%2fchat.example.org&code=abc', 'taos://invite?server=https%3A%2F%2Fchat.example.org%2F&code=abc',
    'taos://contact-bundle/short', 'taos://contact-bundle/AbCdEfGhIjKlMnOp?server=https%3A%2F%2Fchat.example.org',
    `taos://link-device?v=1&server=https%3A%2F%2Fchat.example.org&t=ab&s=${s}&k=${k}`,
    // 43 characters whose last bits are not zeros, an account id with a zero in front, one above 32 bytes
    `taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=ab&s=${s.slice(0, 42)}B&k=${k}`,
    `taos://safety-code/0${id.slice(1)}/${id}/${'1'.repeat(60)}`, `taos://safety-code/${'z'.repeat(43)}/${id}/${'1'.repeat(60)}`,
  ]) {
    const figure = encode(text);
    assert.equal(figure.kind, 'text', text);
    assert.equal(read(figure).text, text);
  }
});

test('any text', () => {
  const r = rng(7);
  for (const text of ['a', ' ', '\n', 'A', 'https://', 'HTTPS://EXAMPLE.ORG', 'https://example.org/a?b=c&d=%20#e', 'Straße', 'Привет, мир!', '数据', '🙂🙂', '\ufeffx', 'https://https://x', 'tab\there', 'x'.repeat(180)]) {
    assert.equal(read(encode(text)).text, text);
  }
  for (let i = 0; i < 3000; i++) {
    const text = pick(r, i % 2 ? 'abcXYZ019 .,-_/:?&=%#+@!\'"();*~$\n|' : 'aЯ€🙂\u0001Z'.match(/./gsu), 1 + r.int(40));
    assert.equal(read(encode(text)).text, text);
  }
});

test('what has no figure says why', () => {
  const fails = (text, options, code, needs = null) => assert.throws(() => encode(text, options), (e) => e.code === code && JSON.stringify(e.needs) === JSON.stringify(needs), `${code}`);
  fails('', {}, 'empty');
  fails('a\0', {}, 'bad-text');
  fails('\ud800', {}, 'bad-text');
  fails('a', { width: 6, height: 9 }, 'bad-size');
  fails('a', { width: 25, height: 9 }, 'bad-size');
  fails('a', { width: 24, height: 24 }, 'bad-size');
  fails('a', { width: 9 }, 'bad-size');
  fails('a', { aspect: 5 }, 'bad-size');
  fails('a', { aspect: 0 }, 'bad-size');
  fails('Ж'.repeat(20), { width: 9, height: 9 }, 'too-small', { width: 14, height: 14 });
  fails('Ж'.repeat(20), { width: 16, height: 8 }, 'too-small', { width: 20, height: 10 });
  fails('Ж'.repeat(80), { width: 20, height: 8 }, 'too-small', { width: 23, height: 23 });
  fails('Ж'.repeat(80), { aspect: 2.5 }, 'too-long', { width: 23, height: 23 });
  fails('Ж'.repeat(120), {}, 'too-long');
});

test('every number of errors up to the limit is corrected', () => {
  const r = rng(8);
  for (const format of SOME) for (const level of codec.LEVELS) {
    if (codec.capacity(format, level) < 1) continue;
    const { width, height } = format, text = fill(r, format, level), figure = encode(text, { width, height });
    for (let i = 0; i < 40; i++) {
      const symbols = symbolsOf(figure.cells), count = i < 8 ? figure.parity / 2 : r.int(figure.parity / 2 + 1);
      for (const b of choose(r, format.total, count)) damage(r, symbols, format.bytes[b]);
      const got = decode(symbols, null, format);
      assert.ok(got, `${width} x ${height}, ${count} errors of ${figure.parity} parity`);
      assert.equal(got.text, text);
      assert.equal(got.wrongBytes.length, count);
    }
  }
});

test('Reed-Solomon: every mix of errors and erasures up to the limit', () => {
  const r = rng(9);
  for (const [total, parity] of [[36, 16], [67, 30], [255, 64]]) for (let erased = 0; erased <= parity; erased += total > 100 ? 7 : 1) {
    for (let errors = 0; 2 * errors + erased <= parity; errors += total > 100 ? 5 : 1) for (let i = 0; i < 10; i++) {
      const word = codec.rsEncode(bytes(r, total - parity), parity);
      const places = choose(r, total, erased + errors), received = Uint8Array.from(word);
      for (const p of places) received[p] ^= 1 + r.int(255);
      const got = codec.rsDecode(received, parity, places.slice(0, erased));
      assert.ok(got, `${erased} erasures, ${errors} errors`);
      assert.deepEqual(got.word, word);
    }
  }
});

test('low confidence marks damage: parity - 2 bytes come back', () => {
  const r = rng(10);
  for (const format of SOME) for (let i = 0; i < 60; i++) {
    const { width, height } = format, text = fill(r, format, codec.LEVELS[0]);
    const figure = encode(text, { width, height }), symbols = symbolsOf(figure.cells);
    const confidence = Float32Array.from(symbols, () => 5 + r());
    for (const b of choose(r, format.total, figure.parity - codec.RESERVED_PARITY)) {
      damage(r, symbols, format.bytes[b]);
      for (const cell of format.bytes[b]) confidence[cell] = r();
    }
    assert.equal(decode(symbols, confidence, format).text, text);
  }
});

test('random grids are never accepted', () => {
  const r = rng(11);
  for (let i = 0; i < 6000; i++) {
    const format = SOME[i % SOME.length];
    const symbols = Uint8Array.from({ length: format.width * format.height }, () => r.int(16));
    assert.equal(decode(symbols, Float32Array.from(symbols, () => r()), format), null);
  }
});

test('too much damage gives nothing or the right text, never another one', () => {
  const r = rng(12);
  let refused = 0;
  for (let i = 0; i < 6000; i++) {
    const format = SOME[i % SOME.length], { width, height } = format;
    const text = fill(r, format, codec.LEVELS[0]), symbols = symbolsOf(encode(text, { width, height }).cells);
    for (const b of choose(r, format.total, 5 + r.int(format.total - 5))) damage(r, symbols, format.bytes[b]);
    const got = decode(symbols, Float32Array.from(symbols, () => r()), format);
    if (got) assert.equal(got.text, text); else refused++;
  }
  assert.ok(refused > 3000);
});

test('another version, an unknown kind and content spelled in another way are refused with a right check', () => {
  const accept = (kind, content) => ({ kind, content });
  const raw = (kind, content) => {
    const f = codec.encodeBytes(kind, Uint8Array.from(content));
    const format = codec.formatOf(f.width, f.height);
    if (kind < 16) assert.ok(codec.decodeBytes(symbolsOf(f.cells), null, format, accept), 'the figure itself is sound');
    return decode(symbolsOf(f.cells), null, format);
  };
  assert.equal(raw(4, [0x61]).text, 'a');
  for (const kind of [6, 7, 15]) assert.equal(raw(kind, [0x61]), null);
  assert.equal(raw(0x24, [0x61]), null); // the version comes out as 3
  assert.equal(raw(4, []), null);
  assert.equal(raw(4, [0xff]), null);
  assert.equal(raw(4, [0x61, 0, 0x62]), null);
  assert.equal(raw(4, [...Buffer.from('hello')]), null); // shorter in six bits
  assert.equal(raw(5, [0xfc, 0x10, 0]), null);
  assert.equal(raw(1, [0, 0x81, 0]), null);
});

test('the server mark ignores case, spaces around and the last slash', () => {
  assert.equal(serverMark(' https://Chat.Example.org/ '), serverMark('https://chat.example.org'));
  assert.equal(serverMark('https://chat.example.org'), codec.sha256(Buffer.from('https://chat.example.org'))[0]);
});
