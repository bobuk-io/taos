/*
 * The recognition benchmark: node bench/bench.js [--set contact|sizes|traps] [--trials 8, traps 4]
 * [--seed 4242] [--workers 6] [--only text] [--json file]. contact: the 9 x 9 figure; sizes: the
 * others; traps: what must be refused. A misread is a figure accepted with a wrong code, or anything
 * accepted where no figure is; it must stay 0.
 */
'use strict';
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads');
const { recognize } = require('../src/recognize.js');
const { encode } = require('../src/content.js');
const { render, paintFigure, rng } = require('./scene.js');
const { decoyPaint } = require('./decoys.js');
const { randomText } = require('./texts.js');
const sets = require('./conditions.js');

function trial(row, seed) {
  const r = rng(seed * 7919 + 13);
  const { decoy, text: kind = 'contact', grid, ...options } = row.options;
  const text = randomText(r, kind), mark = r.int(256);
  const figure = encode(text, { ...grid, mark });
  const image = render(decoy ? decoyPaint(decoy, r, figure) : paintFigure(figure), figure, options, seed);
  const got = recognize(image);
  const right = got.ok && row.kind !== 'trap' && got.text === text && (kind !== 'contact' || got.mark === mark);
  return { ok: right, misread: got.ok && !right, time: got.time, fixed: got.ok ? got.wrongBytes.length : 0, found: got.quads.length > 0, decodes: got.decodes };
}

if (!isMainThread) {
  const conditions = sets[workerData.set];
  parentPort.on('message', ({ index, seeds }) => {
    parentPort.postMessage({ index, results: seeds.map((seed) => trial(conditions[index], seed)) });
  });
} else {
  const args = Object.fromEntries(process.argv.slice(2).join(' ').split('--').filter(Boolean).map((a) => { const [k, ...v] = a.trim().split(' '); return [k, v.join(' ')]; }));
  const trials = Number(args.trials || (args.set === 'traps' ? 4 : 8)), seed = Number(args.seed || 4242), count = Number(args.workers || 6);
  const set = args.set || 'contact', conditions = sets[set];
  const jobs = conditions.map((row, index) => ({ index, row })).filter(({ row }) => !args.only || `${row.options.text || 'contact'} ${row.kind} ${row.level}`.match(new RegExp(args.only)));
  const rows = new Map(jobs.map((job) => [job.index, []]));
  const queue = [];
  for (const { index } of jobs) {
    for (let from = 0; from < trials; from += 6) {
      queue.push({ index, seeds: Array.from({ length: Math.min(6, trials - from) }, (_, i) => seed * 100000 + index * 1000 + from + i) });
    }
  }
  const started = Date.now();
  let open = 0;
  const workers = Array.from({ length: Math.min(count, queue.length) }, () => new Worker(__filename, { workerData: { set } }));
  const feed = (worker) => { const job = queue.shift(); if (job) { open++; worker.postMessage(job); } else worker.terminate(); };
  const quantile = (list, q) => { const s = list.slice().sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.floor(q * s.length))]; };
  const done = () => {
    let misreads = 0, all = 0, read = 0, attempts = 0;
    const times = [];
    const table = jobs.map(({ index, row }) => {
      const list = rows.get(index);
      const ok = list.filter((x) => x.ok).length;
      const trap = row.kind === 'trap';
      const wrong = list.filter((x) => x.misread).length;
      misreads += wrong;
      attempts += list.reduce((s, x) => s + x.decodes, 0);
      if (!trap) { all += list.length; read += ok; times.push(...list.map((x) => x.time)); }
      return { kind: row.kind, level: row.level, trap, wrong, read: Math.round((100 * ok) / list.length), fixed: list.filter((x) => x.ok).reduce((s, x) => s + x.fixed, 0) / (ok || 1), ms: quantile(list.map((x) => x.time), 0.5) };
    });
    console.log('| condition | level | read | bytes corrected, mean | time, median ms |\n|---|---|---:|---:|---:|');
    for (const t of table) console.log(`| ${t.kind} | ${t.level} | ${t.trap ? `accepted: ${t.wrong}` : `${t.read}%`} | ${t.trap ? '' : t.fixed.toFixed(1)} | ${t.ms.toFixed(0)} |`);
    console.log(`\n${read} of ${all} read, misreads: ${misreads} (${attempts} decoding attempts, traps included). ${times.length ? `Time per picture: median ${quantile(times, 0.5).toFixed(0)} ms, 95% ${quantile(times, 0.95).toFixed(0)} ms. ` : ''}Seed ${seed}, ${trials} pictures a row, ${((Date.now() - started) / 1000).toFixed(0)} s.`);
    if (args.json) require('node:fs').writeFileSync(args.json, JSON.stringify(table));
    process.exitCode = misreads ? 1 : 0;
  };
  for (const worker of workers) {
    worker.on('message', ({ index, results }) => { rows.get(index).push(...results); open--; feed(worker); if (!queue.length && !open) done(); });
    worker.on('error', (error) => { throw error; });
    feed(worker);
  }
}
