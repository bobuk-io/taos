'use strict';
// node --test Server/web/test/*.test.js
// The pages are single files, so invite.html and server-admin.html carry a small Baukode encoder of
// their own, between <baukode> and </baukode>. It must give the cells of the reference in Baukode/.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { encode } = require('../../../Baukode/src/content.js');
const vectors = require('../../../Baukode/shared/baukode_vectors.json');

const PAGES = ['invite.html', 'server-admin.html'];
const blocks = PAGES.map((name) => {
  const html = fs.readFileSync(path.join(__dirname, '..', name), 'utf8');
  const found = html.match(/^ *\/\/ <baukode>\n[\s\S]*?^ *\/\/ <\/baukode>$/gm);
  assert.equal(found?.length, 1, name);
  return found[0];
});
const inline = new Function(`'use strict';\n${blocks[0]}\nreturn baukode;`)();

const SIGNS = 'KBYRW';
/** A figure of the page's encoder as the vectors write it. */
const rowsOf = ({ width, height, refs, symbols }) => Array.from({ length: height }, (_, y) => Array.from({ length: width }, (_, x) => {
  const cell = y * width + x;
  return refs.has(cell) ? SIGNS[refs.get(cell)] : symbols.get(cell).toString(16);
}).join(''));
const rowsOfReference = ({ width, height, cells }) => rowsOf({
  width, height,
  refs: new Map(cells.flatMap((cell, i) => (cell.ref ? [[i, cell.color]] : []))),
  symbols: new Map(cells.map((cell, i) => [i, cell.color * 4 + cell.shape])),
});
const partsOf = (text) => {
  const [, server, code] = /^taos:\/\/invite\?server=([^&]+)&code=(.+)$/.exec(text);
  return [decodeURIComponent(server), code];
};

test('both pages carry the same encoder', () => assert.equal(blocks[0], blocks[1]));

test('the shared vectors', () => {
  const figures = vectors.figures.filter(({ kind, options }) => kind === 'invite' && options.width === undefined);
  assert.ok(figures.length >= 8);
  for (const { text, options, width, height, rows } of figures) {
    const figure = inline.encode(...partsOf(text), options.aspect);
    assert.deepEqual([figure.width, figure.height, rowsOf(figure)], [width, height, rows], text);
  }
});

test('other servers, codes and proportions, as the reference writes them', () => {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  const servers = ['https://a.example', 'https://chat.example.org:8443', 'http://localhost:8080', 'http://127.0.0.1', 'https://[::1]:80',
    'https://under_score.example', `https://${'long-name.'.repeat(5)}example.org`];
  for (const server of servers) for (let length = 1; length <= 64; length++) {
    const code = Array.from({ length }, (_, i) => alphabet[(i * 37 + length * 11 + server.length) % 64]).join('');
    const text = `taos://invite?server=${encodeURIComponent(server)}&code=${code}`;
    for (const aspect of [1, 1.6, 0.625]) {
      let wanted;
      try { wanted = encode(text, { aspect }); } catch { continue; }
      if (wanted.parity < 2 * Math.ceil((wanted.word.length * 21) / 96)) continue; // the page draws nothing below 7/16
      assert.equal(wanted.kind, 'invite');
      assert.deepEqual(rowsOf(inline.encode(server, code, aspect)), rowsOfReference(wanted), `${text} ${aspect}`);
    }
  }
});

test('what has no short form is refused: the page shows its QR code then', () => {
  for (const [server, code] of [
    ['https://chat.example.org/path', 'abc'], ['https://chat.example.org:99999', 'abc'], ['ftp://chat.example.org', 'abc'], ['', 'abc'],
    [`https://${'x'.repeat(64)}`, 'abc'], ['https://chat.example.org', ''], ['https://chat.example.org', 'a b'], ['https://chat.example.org', 'x'.repeat(65)],
  ]) assert.throws(() => inline.encode(server, code), Error, `${server} ${code}`);
});

test('the landing page has the encoder of Baukode/src', () => {
  const read = (file) => fs.readFileSync(path.join(__dirname, '../../..', file), 'utf8');
  assert.equal(read('Server/web/baukode.js'), ['codec', 'content', 'draw'].map((name) => read(`Baukode/src/${name}.js`)).join(''),
    'cat Baukode/src/{codec,content,draw}.js > Server/web/baukode.js');
});
