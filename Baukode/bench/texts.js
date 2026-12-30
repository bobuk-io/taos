/* Random links and texts of every kind, for the tests and the benchmark. */
'use strict';
const { unpackNumber, URL64, BASE62 } = require('../src/content.js');

const pick = (r, alphabet, length) => Array.from({ length }, () => alphabet[r.int(alphabet.length)]).join('');
const base64 = (r, count) => Buffer.from(Array.from({ length: count }, () => r.int(256))).toString('base64url');
const account = (r) => unpackNumber(Uint8Array.from({ length: 32 }, () => r.int(256)), BASE62);

/** kind: 'contact', 'invite', 'transfer', 'safety', 'web' for an address of 30 letters, 'note' for 60 Russian ones. */
function randomText(r, kind, host = 'chat.example.org') {
  if (kind === 'contact') return `taos://contact-bundle/${base64(r, 12)}`;
  if (kind === 'invite') return `taos://invite?server=https%3A%2F%2F${host}&code=${pick(r, BASE62, 20)}`;
  if (kind === 'safety') return `taos://safety-code/${account(r)}/${account(r)}/${pick(r, '0123456789', 60)}`;
  if (kind === 'web') return `https://example.org/${pick(r, 'abcdefghijklmnopqrstuvwxyz0123456789-', 10)}`;
  if (kind === 'note') return pick(r, 'абвгдежзиклмнопрстуфхцчшэюя ', 60);
  return `taos://link-device?v=2&server=https%3A%2F%2F${host}&t=${base64(r, 16)}&s=${base64(r, 32)}&k=${base64(r, 32)}`;
}

module.exports = { randomText, account, pick, base64, URL64, BASE62 };
