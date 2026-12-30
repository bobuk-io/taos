/* Figures that must be refused. */
'use strict';
const codec = require('../src/codec.js');
const { colorAt } = require('../src/draw.js');
const { paintFigure } = require('./scene.js');

/** What to paint instead of a figure: 'modules', 'cells' (random data) or 'half' (every other byte replaced). */
function decoyPaint(kind, r, figure) {
  const { width, height, cells } = figure;
  if (kind === 'modules') {
    // A bit code with about as many modules as a QR has against this figure's cells.
    const across = Math.round(width * 2.2), along = Math.round(height * 2.2), modules = Array.from({ length: across * along }, () => r.int(2));
    return (u, v) => (u >= 0 && v >= 0 && u < width && v < height ? (modules[Math.floor((v / height) * along) * across + Math.floor((u / width) * across)] ? 0 : 4) : colorAt(figure, u, v));
  }
  const format = codec.formatOf(width, height);
  const random = codec.cellsFromWord(Uint8Array.from({ length: format.total }, () => r.int(256)), format);
  if (kind === 'cells') return paintFigure({ width, height, cells: random });
  const mixed = cells.slice();
  format.bytes.forEach((pair, i) => { if (i % 2) for (const cell of pair) mixed[cell] = random[cell]; });
  return paintFigure({ width, height, cells: mixed });
}

module.exports = { decoyPaint };
