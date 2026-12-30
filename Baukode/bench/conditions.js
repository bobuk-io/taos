/*
 * What the benchmark varies: three sets of rows. Unless a row says otherwise: an 800 x 600 picture, the whole figure
 * with its cream field 260 px wide (about 23.6 px a cell), any turn, blur 0.7 px, noise 3.
 * Written before the recognizer was tuned; do not soften it to make a number look better.
 */
'use strict';
const WARM = [1, 0.72, 0.42], NIGHT = [1, 0.55, 0.2], DEEP_NIGHT = [1, 0.38, 0.07], COLD = [0.7, 0.88, 1];

const row = (kind, level, options) => ({ kind, level, options });

/* Nothing here may be accepted. `decoy`: what is painted instead of a figure. */
const traps = [
  row('trap', 'no figure', { figure: false }),
  row('trap', 'right references, random cells', { decoy: 'cells' }),
  row('trap', 'black and white modules in a frame', { decoy: 'modules' }),
  row('trap', 'a figure with half of its bytes replaced', { decoy: 'half' }),
];

/*
 * Other sizes, as they stand on a screen 20-40 cm away: 900 x 700 pictures, the longer side 400 px.
 */
const sized = (text, width, height) => {
  const name = `${width} x ${height}`, grid = { width, height };
  const big = (level, options) => row(name, level, { text, grid, width: 900, height: 700, size: 400, tilt: 15, ...options });
  return [
    big('300 px', { size: 300 }), big('400 px', {}), big('600 px', { size: 600 }), big('200 px', { size: 200 }), big('150 px', { size: 150 }),
    big('tilt 35', { tilt: 35 }), big('tilt 50', { tilt: 50 }),
    big('blur 1.5 px, 300 px', { size: 300, blur: 1.5 }), big('blur 2.5 px, 300 px', { size: 300, blur: 2.5 }), big('blur 4 px', { blur: 4 }),
    big('motion 6 px', { motion: 6 }), big('noise 25', { noise: 25 }),
    big('night mode', { light: NIGHT }), big('deep night, noise 12', { light: DEEP_NIGHT, noise: 12, exposure: 0.5 }),
    big('light falls off 6:1', { gradient: 6 }), big('hard shadow -50%', { shadow: 0.5 }), big('screen waves 15%', { moire: 0.15 }),
    big('JPEG q15', { jpeg: 15 }),
    big('glare 3%', { glare: 0.03 }), big('glare 6%', { glare: 0.06 }), big('glare 10%', { glare: 0.1 }),
    big('finger, side 10%', { finger: 0.1 }), big('finger, side 20%', { finger: 0.2 }),
    big('finger, corner 10%', { finger: 0.1, fingerAt: 'corner' }),
    big('lens bend 1%', { size: 600, lens: 0.01 }),
    big('everyday, 300 px', { size: 300, tilt: 20, blur: 1.2, noise: 6, light: WARM, jpeg: 70, gradient: 1.5 }),
    big('evening, 350 px', { size: 350, tilt: 25, blur: 1.5, noise: 12, light: NIGHT, exposure: 0.5, jpeg: 60, gradient: 2 }),
    big('careless, 400 px', { tilt: 30, blur: 1.8, motion: 4, noise: 10, light: WARM, jpeg: 50, glare: 0.04, gradient: 2 }),
    row('trap', `${name}: right references, random cells`, { text, grid, width: 900, height: 700, size: 400, decoy: 'cells' }),
    row('trap', `${name}: modules in a frame`, { text, grid, width: 900, height: 700, size: 400, decoy: 'modules' }),
    row('trap', `${name}: half of the bytes replaced`, { text, grid, width: 900, height: 700, size: 400, decoy: 'half' }),
  ];
};

const contact = [
  row('size, px', '200', { size: 200 }), row('size, px', '160', { size: 160 }), row('size, px', '130', { size: 130 }),
  row('size, px', '110', { size: 110 }), row('size, px', '90', { size: 90 }), row('size, px', '75', { size: 75 }),
  row('size, px', '520', { size: 520 }),
  row('tilt, deg', '0', {}), row('tilt, deg', '30', { tilt: 30 }), row('tilt, deg', '45', { tilt: 45 }),
  row('tilt, deg', '55', { tilt: 55 }), row('tilt, deg', '65', { tilt: 65 }),
  row('blur, sigma px', '2', { blur: 2 }), row('blur, sigma px', '3', { blur: 3 }), row('blur, sigma px', '4', { blur: 4 }),
  row('blur, sigma px', '5', { blur: 5 }), row('blur, sigma px', '6.5', { blur: 6.5 }),
  row('motion, px', '6', { motion: 6 }), row('motion, px', '10', { motion: 10 }), row('motion, px', '15', { motion: 15 }),
  row('noise, sigma', '12', { noise: 12 }), row('noise, sigma', '25', { noise: 25 }), row('noise, sigma', '40', { noise: 40 }),
  row('light', 'warm', { light: WARM }), row('light', 'cold', { light: COLD }), row('light', 'night mode', { light: NIGHT }),
  row('light', 'deep night', { light: DEEP_NIGHT }), row('light', 'night + noise 12', { light: NIGHT, noise: 12, exposure: 0.5 }),
  row('exposure', 'x0.25', { exposure: 0.22 }), row('exposure', 'x0.08', { exposure: 0.07 }), row('exposure', 'x1.6', { exposure: 1.4 }),
  row('exposure', 'x2.5', { exposure: 2.1 }),
  row('contrast', '50%', { veil: 0.5 }), row('contrast', '30%', { veil: 0.7 }), row('contrast', '15%', { veil: 0.85 }),
  row('light falls off', '3:1', { gradient: 3 }), row('light falls off', '8:1', { gradient: 8 }),
  row('hard shadow', '-50%', { shadow: 0.5 }), row('hard shadow', '-75%', { shadow: 0.75 }),
  row('JPEG', 'q40', { jpeg: 40 }), row('JPEG', 'q20', { jpeg: 20 }), row('JPEG', 'q10', { jpeg: 10 }), row('JPEG', 'q20, 130 px', { jpeg: 20, size: 130 }),
  row('screen waves', '10%', { moire: 0.1 }), row('screen waves', '25%', { moire: 0.25 }),
  row('glare', '5%', { glare: 0.05 }), row('glare', '10%', { glare: 0.1 }), row('glare', '20%', { glare: 0.2 }), row('glare', '30%', { glare: 0.3 }),
  row('finger, side', '10%', { finger: 0.1 }), row('finger, side', '20%', { finger: 0.2 }), row('finger, side', '30%', { finger: 0.3 }),
  row('finger, corner', '5%', { finger: 0.05, fingerAt: 'corner' }), row('finger, corner', '12%', { finger: 0.12, fingerAt: 'corner' }),
  row('finger, corner', '20%', { finger: 0.2, fingerAt: 'corner' }),
  row('mixed', 'everyday', { size: 200, tilt: 20, blur: 1.2, noise: 6, light: WARM, jpeg: 70, gradient: 1.5 }),
  row('mixed', 'evening', { size: 180, tilt: 25, blur: 1.5, noise: 12, light: NIGHT, exposure: 0.5, jpeg: 60, gradient: 2 }),
  row('mixed', 'careless', { size: 170, tilt: 35, blur: 1.6, motion: 4, noise: 10, light: WARM, jpeg: 50, glare: 0.05, gradient: 2 }),
  row('mixed', 'hard', { size: 160, tilt: 45, blur: 2, noise: 14, light: NIGHT, jpeg: 40, finger: 0.1, gradient: 2 }),
];

const sizes = [
  ...sized('invite', 12, 12), ...sized('transfer', 20, 20), ...sized('note', 23, 23),
  ...sized('invite', 16, 10), ...sized('invite', 10, 16), ...sized('web', 20, 8), ...sized('web', 24, 7),
];

module.exports = {
  contact, sizes: sizes.filter((r) => r.kind !== 'trap'), traps: [...traps, ...sizes.filter((r) => r.kind === 'trap')],
};
