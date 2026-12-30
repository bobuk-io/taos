'use strict';
// What every port must agree with: shared/. The pictures need ImageMagick to be opened here.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const codec = require('../src/codec.js');
const { encode, decode, pack, serverMark } = require('../src/content.js');
const { recognize } = require('../src/recognize.js');

const SHARED = path.join(__dirname, '..', 'shared');
const vectors = JSON.parse(fs.readFileSync(path.join(SHARED, 'baukode_vectors.json')));
const symbols = (rows) => Uint8Array.from(rows.join(''), (sign) => parseInt(sign, 16) || 0);
const isRef = (sign) => 'KBYRW'.includes(sign);

test('sizes and layouts', () => {
  const known = new Map(vectors.sizes.map((s) => [`${s[0]}x${s[1]}`, s]));
  for (let w = 0; w < 40; w++) for (let h = 0; h < 40; h++) {
    const f = codec.formatOf(w, h);
    assert.deepEqual(f && [w, h, f.refs.length, f.total, ...f.parities], known.get(`${w}x${h}`) || null);
  }
  for (const { width, height, rows, byte_cells } of vectors.layouts) {
    const f = codec.formatOf(width, height), signs = rows.join('');
    assert.deepEqual(f.bytes, byte_cells);
    assert.deepEqual(f.refs.map((r) => 'KBYRW'[r.color]), [...signs].filter(isRef));
    assert.equal(f.spare, signs.indexOf('o'));
  }
});

test('figures', () => {
  for (const v of vectors.figures) {
    const f = encode(v.text, v.options), { kind, bytes } = pack(v.text, v.options.mark || 0);
    assert.deepEqual([f.width, f.height, f.parity, f.kind, kind], [v.width, v.height, v.parity, v.kind, v.kind_number], v.text);
    assert.equal(Buffer.from(bytes).toString('hex'), v.content);
    assert.equal(Buffer.from(f.word).toString('hex'), v.codeword);
    assert.equal(f.cells.map((c) => (c.ref ? 'KBYRW'[c.color] : (c.color * 4 + c.shape).toString(16))).join(''), v.rows.join(''));
    const got = decode(symbols(v.rows), null, codec.formatOf(v.width, v.height));
    assert.deepEqual([got.text, got.kind, got.mark], [v.text, v.kind, v.kind === 'contact' ? v.options.mark || 0 : null]);
  }
});

test('refused texts, damaged grids, server marks', () => {
  for (const { text, options, code, needs } of vectors.refused) {
    assert.throws(() => encode(text, options), (e) => e.code === code && JSON.stringify(e.needs) === JSON.stringify(needs));
  }
  for (const { name, width, height, rows, confidence, expect } of vectors.damaged) {
    const got = decode(symbols(rows), confidence && Array.from(confidence.join(''), Number), codec.formatOf(width, height));
    assert.deepEqual(got && { kind: got.kind, text: got.text, mark: got.mark, parity: got.parity, corrected_bytes: got.wrongBytes.length }, expect, name);
  }
  for (const { origin, mark } of vectors.marks) assert.equal(serverMark(origin), mark);
});

let magick = true;
try { execFileSync('magick', ['-version']); } catch { magick = false; }

test('pictures', { skip: !magick && 'magick is not installed' }, () => {
  const folder = path.join(SHARED, 'baukode_pictures');
  for (const { file, text, kind, mark, width, height } of JSON.parse(fs.readFileSync(path.join(folder, 'expected.json')))) {
    const [w, h] = execFileSync('magick', ['identify', '-format', '%w %h', path.join(folder, file)]).toString().split(' ').map(Number);
    const data = new Uint8ClampedArray(execFileSync('magick', [path.join(folder, file), '-depth', '8', 'rgba:-'], { maxBuffer: 1 << 28 }));
    const got = recognize({ width: w, height: h, data });
    assert.equal(got.ok ? got.text : null, text, file);
    if (text !== null) assert.deepEqual([got.kind, got.mark, got.view.format.width, got.view.format.height], [kind, mark, width, height], file);
  }
});
