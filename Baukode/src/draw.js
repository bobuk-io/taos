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
