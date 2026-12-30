/*
 * Writes shared/: baukode_vectors.json and baukode_pictures/, which every port must agree with.
 * node bench/make-shared.js; needs ImageMagick (magick) for JPEG and the drawn PNG, rsvg-convert too.
 */
'use strict';
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const codec = require('../src/codec.js');
const { encode, decode, pack, serverMark } = require('../src/content.js');
const { recognize } = require('../src/recognize.js');
const draw = require('../src/draw.js');
const { render, paintFigure, rng } = require('./scene.js');
const { randomText, pick, base64, account } = require('./texts.js');
const { decoyPaint } = require('./decoys.js');

const SHARED = path.join(__dirname, '..', 'shared'), PICTURES = path.join(SHARED, 'baukode_pictures');
const hex = (bytes) => Buffer.from(bytes).toString('hex');
const REF_SIGNS = 'KBYRW';
const rowsOf = (width, signs) => Array.from({ length: signs.length / width }, (_, r) => signs.slice(r * width, (r + 1) * width).join(''));
const symbolRows = ({ width, cells }) => rowsOf(width, cells.map((c) => (c.ref ? REF_SIGNS[c.color] : (c.color * 4 + c.shape).toString(16))));

// --- vectors ---

function vectors() {
  const r = rng(20261230);
  const figure = (text, options = {}) => {
    const f = encode(text, options), { kind, bytes } = pack(text, options.mark || 0);
    return {
      text, options, kind: f.kind, kind_number: kind, content: hex(bytes), width: f.width, height: f.height, parity: f.parity,
      codeword: hex(f.word), rows: symbolRows(f),
    };
  };
  const contact = 'taos://contact-bundle/AAECAwQFBgcICQoL', invite = 'taos://invite?server=https%3A%2F%2Fchat.example.org&code=7Gx2kQ9mPz4LwT1vRb8N';
  const s = base64(r, 32), k = base64(r, 32), a = account(r), b = account(r), digits = pick(r, '0123456789', 60);
  const move = (server, id) => `taos://link-device?v=2&server=${encodeURIComponent(server)}&t=${id}&s=${s}&k=${k}`;
  const wide = { width: 16, height: 10 }, tall = { width: 10, height: 16 }, strip = { width: 20, height: 8 };
  const figures = [
    figure(contact, { mark: serverMark('https://chat.example.org') }), figure(randomText(r, 'contact'), { mark: 0 }), figure(randomText(r, 'contact'), { mark: 255 }),
    figure(contact, { ...wide, mark: 1 }), figure(contact, { aspect: 1.6, mark: 1 }), figure(contact, { width: 7, height: 11, mark: 1 }),
    figure(invite), figure(invite, { aspect: 1.6 }), figure(invite, { aspect: 0.625 }), figure(invite, strip), figure(invite, { width: 24, height: 7 }),
    figure('taos://invite?server=https%3A%2F%2Fchat.example.org%3A8443&code=a'), figure('taos://invite?server=http%3A%2F%2Flocalhost%3A8080&code=abc-_'),
    figure('taos://invite?server=http%3A%2F%2F127.0.0.1&code=ab'), figure('taos://invite?server=http%3A%2F%2F%5B%3A%3A1%5D%3A80&code=abcd'), figure('taos://invite?server=https%3A%2F%2Funder_score.example.org&code=abcdefg'),
    figure(`taos://invite?server=https%3A%2F%2F${'host-name.'.repeat(6)}org&code=${pick(r, 'abcXYZ019', 64)}`),
    figure(move('https://chat.example.org', base64(r, 16))), figure(move('https://chat.example.org', 'transfer-id-01')), figure(move('https://chat.example.org:444', base64(r, 16)), { aspect: 1.6 }), figure(move('https://chat.example.org', base64(r, 16)), { width: 18, height: 18 }),
    figure(`taos://safety-code/${a}/${b}/${digits}`), figure(`taos://safety-code/${b}/${a}/${'0'.repeat(59)}1`), figure(`taos://safety-code/0/1/${'9'.repeat(60)}`), figure(`taos://safety-code/${a}/${b}/${digits}`, { aspect: 0.625 }),
    figure('https://example.org/path?q=1#part'), figure('https://Example.org/A', wide), figure('Less is more.'), figure('LESS IS MORE'), figure('a', { width: 7, height: 7 }), figure('a', { width: 24, height: 22 }),
    figure('Форма следует за функцией'), figure('Форма следует за функцией', wide), figure('\ufeffx\n🙂'), figure('Ж'.repeat(90)), figure('x'.repeat(200)),
    // Links not written the usual way are plain text.
    figure('taos://invite?server=https://chat.example.org&code=abc'), figure(`${contact}?server=https%3A%2F%2Fchat.example.org`), figure('taos://contact-bundle/short'),
    figure(`taos://safety-code/${a}/${b}/123`),
  ];
  const refused = [
    ['', {}], ['a\0b', {}], ['a', { width: 6, height: 9 }], ['a', { width: 25, height: 9 }], ['a', { width: 24, height: 24 }], ['a', { aspect: 5 }],
    ['Ж'.repeat(20), { width: 9, height: 9 }], ['Ж'.repeat(20), { width: 16, height: 8 }], ['Ж'.repeat(80), { width: 20, height: 8 }], ['Ж'.repeat(80), { aspect: 2.5 }], ['Ж'.repeat(120), {}],
    [move('https://chat.example.org', base64(r, 16)), { width: 9, height: 9 }],
  ].map(([text, options]) => {
    try { encode(text, options); } catch ({ code, needs }) { return { text, options, code, needs }; }
    throw new Error(`not refused: ${text}`);
  });

  // Damaged grids, with the confidence (0-9) a camera would give each cell.
  const damaged = [];
  const damage = (name, readable, text, options, count, sure) => {
    const f = encode(text, options), format = codec.formatOf(f.width, f.height);
    const symbols = Uint8Array.from(f.cells, (c) => (c.ref ? 0 : c.color * 4 + c.shape)), confidence = Array.from(symbols, () => 5 + r.int(5));
    const order = Array.from({ length: format.total }, (_, i) => i).sort(() => r() - 0.5).slice(0, count(f.parity));
    for (const i of order) for (const cell of format.bytes[i]) { symbols[cell] = (symbols[cell] + 1 + r.int(15)) % 16; if (sure !== null) confidence[cell] = r.int(sure); }
    const got = decode(symbols, sure === null ? null : confidence, format);
    if (Boolean(got) !== readable) throw new Error(`${name}: ${f.width} x ${f.height}`);
    const signs = f.cells.map((c, i) => (c.ref ? REF_SIGNS[c.color] : symbols[i].toString(16)));
    damaged.push({
      name, width: f.width, height: f.height, rows: rowsOf(f.width, signs), confidence: sure === null ? null : rowsOf(f.width, confidence.map(String)),
      expect: got && { kind: got.kind, text: got.text, mark: got.mark, parity: got.parity, corrected_bytes: got.wrongBytes.length },
    });
  };
  for (const [text, options] of [[contact, { mark: 7 }], [invite, {}], [invite, wide], [invite, tall], ['https://example.org/abc', strip], [move('https://chat.example.org', base64(r, 16)), {}]]) {
    damage('errors at the limit', true, text, options, (p) => p / 2, null);
    damage('more errors than the limit', false, text, options, (p) => p / 2 + 3, null);
    damage('all parity but two bytes, known as unsure', true, text, options, (p) => p - 2, 5);
    damage('more unsure bytes than the parity', false, text, options, (p) => p + 2, 5);
  }
  // Sound codewords whose content must still be refused.
  const raw = (name, kind, content) => {
    const f = codec.encodeBytes(kind, Uint8Array.from(content));
    damaged.push({ name, width: f.width, height: f.height, rows: symbolRows(f), confidence: null, expect: null });
  };
  raw('version 3', 0x24, [0x61]);
  raw('unknown kind 6', 6, [0x61]);
  raw('no text', 4, []);
  raw('broken UTF-8', 4, [0xff]);
  raw('a zero inside the text', 4, [0x61, 0, 0x62]);
  raw('text that has a shorter form', 4, Buffer.from('hello'));
  raw('an invitation without a server', 1, [0, 0x81, 0]);

  const sizes = [], layouts = [];
  for (let width = codec.MIN_SIDE; width <= codec.MAX_SIDE; width++) for (let height = codec.MIN_SIDE; height <= codec.MAX_SIDE; height++) {
    const f = codec.formatOf(width, height);
    if (!f) continue;
    sizes.push([width, height, f.refs.length, f.total, ...f.parities]);
    if (['7x7', '9x9', '12x12', '18x18', '23x23', '16x10', '10x16', '20x8', '24x7', '7x15'].includes(`${width}x${height}`)) {
      const signs = new Array(width * height).fill('.');
      for (const { cell, color } of f.refs) signs[cell] = REF_SIGNS[color];
      if (f.spare >= 0) signs[f.spare] = 'o';
      layouts.push({ width, height, rows: rowsOf(width, signs), byte_cells: f.bytes });
    }
  }
  return {
    about: 'Baukode, version 1. Made by bench/make-shared.js; README.md explains the format. In rows every cell is a sign: a hex digit color * 4 + shape, or K B Y R W for a reference cell that is black, blue, yellow, red, cream; in layouts . is a data cell and o the spare one. Cells are numbered from 0 in reading order.',
    mask: hex(codec.MASK.subarray(0, 255)),
    sizes_about: '[width, height, reference cells, bytes, parity at 12, 16, 21 and 27 of 48]; every other size is refused',
    sizes, layouts, figures, refused, damaged,
    marks: ['https://chat.example.org', ' HTTPS://Chat.Example.org/ ', 'https://chat.example.org:8443', 'http://localhost:8080', 'https://example.org'].map((origin) => ({ origin, mark: serverMark(origin) })),
  };
}

/** One row of short values a line, so that a change can be read. */
function layOut(value) {
  const { sizes, layouts, figures, refused, damaged, marks, ...rest } = value;
  const list = (items) => `[\n${items.map((v) => `    ${JSON.stringify(v)}`).join(',\n')}\n  ]`;
  const parts = Object.entries(rest).map(([k, v]) => `  ${JSON.stringify(k)}: ${JSON.stringify(v)}`);
  for (const [k, v] of Object.entries({ sizes, layouts, figures, refused, damaged, marks })) parts.push(`  ${JSON.stringify(k)}: ${list(v)}`);
  return `{\n${parts.join(',\n')}\n}\n`;
}

// --- pictures ---

const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'baukode-'));
const magick = (args, options = {}) => execFileSync('magick', args, { maxBuffer: 1 << 28, ...options });
const readPicture = (file, ...change) => {
  const [width, height] = magick([file, ...change, '-format', '%w %h', 'info:']).toString().split(' ').map(Number);
  return { width, height, data: new Uint8ClampedArray(magick([file, ...change, '-depth', '8', 'rgba:-'])) };
};
const toRaw = (image) => ({ args: ['-size', `${image.width}x${image.height}`, '-depth', '8', 'rgba:-'], input: Buffer.from(image.data.buffer) });

/** A figure as an app would export it. */
function exported(figure, pixels, file) {
  const svg = path.join(temp, 'figure.svg');
  fs.writeFileSync(svg, draw.toSVG(figure, pixels));
  execFileSync('rsvg-convert', [svg, '-o', file]);
}

function pictures() {
  fs.rmSync(PICTURES, { recursive: true, force: true });
  fs.mkdirSync(PICTURES, { recursive: true });
  const r = rng(77), expected = [];
  const NIGHT = [1, 0.55, 0.2], WARM = [1, 0.72, 0.42];
  const check = (file, figure, text, mark, about) => {
    // With some margin: the reading must survive small changes, and the traps must stay refused.
    for (const change of [[], ['-resize', '94%'], ['-brightness-contrast', '-12x-15'], ['-quality', '60', '-rotate', '7'], ['-blur', '0x0.8']]) {
      const got = recognize(readPicture(path.join(PICTURES, file), ...change));
      if (text === null ? got.ok : !got.ok || got.text !== text || got.mark !== mark || got.wrongBytes.length > 0.7 * got.parity) throw new Error(`${file} ${change}: ${got.ok ? got.wrongBytes.length : 'not read'}`);
    }
    expected.push({ file, about, text, kind: text === null ? null : figure.kind, mark, width: text === null ? null : figure.width, height: text === null ? null : figure.height });
  };
  const photo = (file, kind, size, options, about, decoy) => {
    const mark = r.int(256), text = kind.includes(' ') ? kind : randomText(r, kind), figure = encode(text, { ...size, mark });
    const seed = r.int(1e6), paint = decoy ? decoyPaint(decoy, r, figure) : paintFigure(figure);
    const { args, input } = toRaw(render(paint, figure, { width: 560, height: 420, size: 300, ...options }, seed));
    magick([...args, '-alpha', 'off', '-quality', String(options.quality || 82), path.join(PICTURES, file)], { input });
    const none = decoy || options.figure === false;
    check(file, figure, none ? null : text, !none && kind === 'contact' ? mark : null, about);
  };
  const clean = (file, kind, size, pixels, change, about) => {
    const mark = r.int(256), text = kind.includes(' ') ? kind : randomText(r, kind), figure = encode(text, { ...size, mark }), plain = path.join(temp, 'figure.png');
    exported(figure, pixels, plain);
    magick([plain, ...change, '-strip', path.join(PICTURES, file)]);
    check(file, figure, text, kind === 'contact' ? mark : null, about);
  };
  const wide = { width: 16, height: 10 }, tall = { width: 10, height: 16 }, strip = { width: 20, height: 8 };
  clean('01-export-contact.png', 'contact', {}, 440, [], 'the saved picture itself');
  clean('02-export-transfer-margin.png', 'transfer', {}, 600, ['-bordercolor', 'white', '-border', '60'], 'saved, on a white page');
  clean('03-export-wide-dark.png', 'invite', wide, 500, ['-bordercolor', '#101012', '-border', '50'], 'saved, in a dark window');
  clean('04-export-text.png', 'Форма следует за функцией', tall, 480, [], 'Russian text');
  photo('05-contact-tilt.jpg', 'contact', {}, { size: 230, tilt: 40 }, 'tilted by 40 degrees');
  photo('06-contact-small.jpg', 'contact', {}, { size: 120, noise: 6 }, 'small');
  photo('07-contact-night.jpg', 'contact', {}, { size: 240, light: NIGHT, exposure: 0.5, noise: 10 }, 'night mode in the dark');
  photo('08-contact-finger.jpg', 'contact', {}, { size: 260, finger: 0.12 }, 'a finger on a side');
  photo('09-contact-glare.jpg', 'contact', {}, { size: 260, glare: 0.04 }, 'a reflection');
  photo('10-invite-warm.jpg', 'invite', {}, { light: WARM, tilt: 25, gradient: 2, blur: 1.2 }, 'warm uneven light');
  photo('11-invite-corner.jpg', 'invite', {}, { finger: 0.08, fingerAt: 'corner' }, 'a finger on a corner');
  photo('12-invite-wide.jpg', 'invite', wide, { size: 380, tilt: 30 }, 'wide, 16 x 10');
  photo('13-invite-wide-glare.jpg', 'invite', wide, { size: 380, glare: 0.04 }, 'wide, a reflection');
  photo('14-invite-tall.jpg', 'invite', tall, { size: 330, tilt: 25, light: NIGHT, noise: 8 }, 'tall, 10 x 16, night mode');
  photo('15-web-strip.jpg', 'web', strip, { size: 400, tilt: 20, blur: 1.2 }, 'a strip, 20 x 8');
  photo('16-web-strip-small.jpg', 'web', { width: 24, height: 7 }, { size: 260, noise: 8 }, 'a strip, 24 x 7, small');
  photo('17-transfer.jpg', 'transfer', {}, { size: 340, tilt: 20 }, '20 x 20');
  photo('18-transfer-glare.jpg', 'transfer', {}, { size: 360, glare: 0.05, tilt: 10 }, '20 x 20, a reflection');
  photo('19-transfer-blur.jpg', 'transfer', {}, { size: 380, blur: 2.2, light: WARM, noise: 6 }, '20 x 20, out of focus');
  photo('20-safety-lens.jpg', 'safety', {}, { size: 380, lens: 0.015, finger: 0.05 }, 'a lens that bends lines, a finger');
  photo('21-note-largest.jpg', 'note', { width: 23, height: 23 }, { size: 390, tilt: 12, quality: 70 }, '23 x 23, the largest square');
  photo('22-transfer-quality-30.jpg', 'transfer', { width: 24, height: 15 }, { size: 420, quality: 30, tilt: 15 }, 'wide, strongly packed JPEG');
  // A phone's screenshot with the figure in a part of it.
  {
    const text = randomText(r, 'transfer'), figure = encode(text), plain = path.join(temp, 'figure.png'), file = '23-screenshot.png';
    exported(figure, 700, plain);
    magick(['-size', '1200x2600', 'xc:#f7f7f8', '-fill', '#222222', '-draw', 'rectangle 60,70 260,100', '-draw', 'rectangle 940,70 1140,100', '-fill', '#1f6feb', '-draw', 'roundrectangle 120,2250 1080,2390 40,40',
      '-fill', '#c8c8cc', '-draw', 'rectangle 180,1500 1020,1530', '-draw', 'rectangle 180,1560 900,1590', plain, '-geometry', '+250+640', '-composite', '-strip', '+dither', '-colors', '64', path.join(PICTURES, file)]);
    check(file, figure, text, null, 'a screenshot of 1200 x 2600');
  }
  photo('30-trap-scene.jpg', 'contact', {}, { figure: false }, 'no figure');
  photo('31-trap-random.jpg', 'contact', {}, {}, 'right reference cells, random data', 'cells');
  photo('32-trap-modules.jpg', 'invite', {}, {}, 'black and white modules in the frame', 'modules');
  photo('33-trap-half.jpg', 'transfer', {}, { size: 360 }, 'half of the bytes replaced', 'half');
  photo('34-trap-wide.jpg', 'invite', wide, { size: 380 }, 'wide, half of the bytes replaced', 'half');
  fs.writeFileSync(path.join(PICTURES, 'expected.json'), `[\n${expected.map((e) => `  ${JSON.stringify(e)}`).join(',\n')}\n]\n`);
  return expected.length;
}

fs.mkdirSync(SHARED, { recursive: true });
fs.writeFileSync(path.join(SHARED, 'baukode_vectors.json'), layOut(vectors()));
console.log(`${pictures()} pictures`);
fs.rmSync(temp, { recursive: true, force: true });
