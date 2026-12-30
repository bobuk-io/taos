/* The page: makes a figure, reads one from the camera or a picture, shows what was seen. */
(function () {
  'use strict';
  const codec = self.BaukodeCodec, content = self.Baukode, draw = self.BaukodeDraw, reader = self.BaukodeRecognize, scene = self.BaukodeScene;
  const $ = (id) => document.getElementById(id);
  const KIND_NAMES = { contact: 'Контакт', invite: 'Приглашение', transfer: 'Перенос на другое устройство', safety: 'Код безопасности', text: 'Текст' };
  const COLOR_NAMES = ['чёрный', 'синий', 'жёлтый', 'красный', 'кремовый'];
  const SHAPE_NAMES = ['квадрат', 'круг', 'треугольник', 'треугольник'];
  const CORNER_NAMES = ['слева сверху', 'справа сверху', 'справа снизу', 'слева снизу'];

  // --- making ---

  let figure = null;

  const random = (count) => crypto.getRandomValues(new Uint8Array(count));
  const base64 = (bytes) => btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  const letters = (alphabet, count) => Array.from(random(count), (v) => alphabet[v % alphabet.length]).join('');

  /** A made-up example of a kind. */
  function example(kind) {
    const server = encodeURIComponent($('server').value.trim());
    const account = () => content.unpackNumber(random(32), content.BASE62);
    if (kind === 'contact') return `taos://contact-bundle/${base64(random(12))}`;
    if (kind === 'invite') return `taos://invite?server=${server}&code=${letters(content.BASE62, 20)}`;
    if (kind === 'transfer') return `taos://link-device?v=2&server=${server}&t=${base64(random(16))}&s=${base64(random(32))}&k=${base64(random(32))}`;
    if (kind === 'safety') return `taos://safety-code/${account()}/${account()}/${letters('0123456789', 60)}`;
    const texts = ['https://example.org/hello', 'Форма следует за функцией', 'Less is more.', 'Встреча в пятницу в 19:00, вход со двора'];
    return texts[random(1)[0] % texts.length];
  }

  function wantedSize() {
    const shape = $('shape').value;
    return shape === 'own' ? { width: Number($('cols').value), height: Number($('rows').value) } : { aspect: Number(shape) };
  }

  function problem(error) {
    const would = error.needs ? ` Подойдёт ${error.needs.width} × ${error.needs.height}.` : '';
    if (error.code === 'empty') return 'Введите ссылку или текст.';
    if (error.code === 'too-small') return `В такой размер это не помещается.${would}`;
    if (error.code === 'too-long') return `Слишком длинно для этой формы.${would}`;
    if (error.code === 'bad-size') return `Стороны: от ${codec.MIN_SIDE} до ${codec.MAX_SIDE} клеток, вместе не больше ${codec.MAX_BYTES} байтов.`;
    return 'Этот текст нельзя закодировать.';
  }

  function redraw() {
    const pixels = Number($('size').value);
    $('size-value').textContent = `${pixels} px`;
    $('own').hidden = $('shape').value !== 'own';
    const failed = $('text-error');
    failed.hidden = true;
    try {
      figure = content.encode($('text').value, { ...wantedSize(), mark: content.serverMark($('server').value) });
    } catch (error) {
      if (!(error instanceof codec.BaukodeError)) throw error;
      figure = null;
      failed.textContent = problem(error);
      failed.hidden = false;
      $('stage').replaceChildren();
      $('made').textContent = '';
      return;
    }
    $('stage').innerHTML = draw.toSVG(figure, pixels);
    const svg = $('stage').firstChild;
    svg.setAttribute('role', 'img');
    svg.setAttribute('aria-label', 'Baukode');
    $('made').textContent = `${KIND_NAMES[figure.kind]}: ${figure.width} × ${figure.height} клеток, ${figure.word.length} байтов, из них ${figure.parity} на исправление`;
  }

  function save(blob, name) {
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = name;
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  }

  function rasterize(pixels) {
    return new Promise((resolve, reject) => {
      const img = new Image();
      img.onload = () => {
        const canvas = document.createElement('canvas');
        canvas.width = img.naturalWidth;
        canvas.height = img.naturalHeight;
        canvas.getContext('2d').drawImage(img, 0, 0, canvas.width, canvas.height);
        resolve(canvas);
      };
      img.onerror = reject;
      img.src = 'data:image/svg+xml,' + encodeURIComponent(draw.toSVG(figure, pixels));
    });
  }

  function refill() { $('text').value = example($('kind').value); redraw(); }
  $('random').addEventListener('click', refill);
  $('kind').addEventListener('change', refill);
  for (const id of ['text', 'server', 'shape', 'cols', 'rows', 'size']) $(id).addEventListener('input', redraw);
  $('save-svg').addEventListener('click', () => { if (figure) save(new Blob([draw.toSVG(figure, Number($('size').value))], { type: 'image/svg+xml' }), 'baukode.svg'); });
  $('save-png').addEventListener('click', async () => {
    if (figure) (await rasterize(Number($('size').value) * 2)).toBlob((blob) => save(blob, 'baukode.png'), 'image/png');
  });

  // --- reading ---

  const picture = $('picture'), pen = picture.getContext('2d', { willReadFrequently: true });

  /** Reads what is on the picture canvas and shows it. Returns whether a code was read. */
  function readPicture(options) {
    const image = pen.getImageData(0, 0, picture.width, picture.height);
    const got = reader.recognize(image, options);
    show(got, image);
    return got;
  }

  function outline(points, color, width) {
    pen.beginPath();
    points.forEach(([x, y], i) => (i ? pen.lineTo(x + 0.5, y + 0.5) : pen.moveTo(x + 0.5, y + 0.5)));
    pen.closePath();
    pen.lineWidth = width;
    pen.strokeStyle = color;
    pen.stroke();
  }

  function show(got, image) {
    const { view } = got;
    const thick = Math.max(2, picture.width / 220);
    for (const quad of got.quads) outline(quad, 'rgba(255,255,255,.6)', thick / 2);
    if (view) {
      outline(view.corners, got.ok ? '#0fdc6a' : '#ff2bd6', thick);
      // The corner the figure calls its top left one.
      const [x, y] = view.corners[0];
      pen.beginPath(); pen.arc(x, y, thick * 2.5, 0, 7); pen.fillStyle = got.ok ? '#0fdc6a' : '#ff2bd6'; pen.fill();
    }
    const verdict = $('verdict');
    verdict.textContent = '';
    if (got.ok) {
      const other = got.kind === 'contact' && got.mark !== content.serverMark($('server').value);
      verdict.dataset.state = 'ok';
      verdict.append(`${KIND_NAMES[got.kind]}${other ? ' с другого сервера' : ''}`);
      const small = document.createElement('small');
      small.textContent = got.text;
      verdict.append(small);
    } else {
      verdict.dataset.state = 'no';
      verdict.append(view ? 'Фигура найдена, но слишком повреждена' : 'Фигура не найдена');
    }
    const facts = [['Время', `${got.time.toFixed(0)} мс, попыток исправить: ${got.decodes}`]];
    if (view) {
      facts.push(['Клетки', `${view.format.width} × ${view.format.height}, по ${view.cellPixels.toFixed(1)} px, размытие ${view.sharpness} клетки`]);
      facts.push(['Поворот', `${turnOf(view)}°`]);
    }
    if (got.ok) facts.push(['Исправлено', `${got.wrongBytes.length} из ${view.format.total} байтов (отложено как ненадёжные: ${got.erased})`]);
    if (got.ok && got.mark !== null) facts.push(['Метка сервера', `0x${got.mark.toString(16).padStart(2, '0')}`]);
    $('facts').replaceChildren(...facts.flatMap(([k, v]) => {
      const dt = document.createElement('dt'), dd = document.createElement('dd');
      dt.textContent = k; dd.textContent = v; return [dt, dd];
    }));
    straighten(view, image);
    showCells(got);
  }

  /** The way the figure's top side runs in the picture, clockwise from level. */
  function turnOf({ corners: [a, b] }) {
    return Math.round((Math.atan2(b[1] - a[1], b[0] - a[0]) * 180) / Math.PI + 360) % 360;
  }

  function straighten(view, image) {
    const canvas = $('straight'), ctx = canvas.getContext('2d');
    ctx.clearRect(0, 0, canvas.width, canvas.height);
    if (!view) return;
    const wide = view.format.width + 2 * draw.MARGIN, high = view.format.height + 2 * draw.MARGIN;
    canvas.height = Math.round((canvas.width * high) / wide);
    const out = ctx.createImageData(canvas.width, canvas.height);
    for (let y = 0; y < canvas.height; y++) for (let x = 0; x < canvas.width; x++) {
      const u = ((x + 0.5) / canvas.width) * wide - draw.MARGIN, v = ((y + 0.5) / canvas.height) * high - draw.MARGIN;
      const [px, py] = reader.project(view.homography, u, v).map(Math.round);
      const o = (y * canvas.width + x) * 4;
      out.data[o + 3] = 255;
      if (px < 0 || py < 0 || px >= image.width || py >= image.height) continue;
      const i = (py * image.width + px) * 4;
      for (let ch = 0; ch < 3; ch++) out.data[o + ch] = image.data[i + ch];
    }
    ctx.putImageData(out, 0, 0);
  }

  function showCells(got) {
    const box = $('seen');
    box.innerHTML = '';
    if (!got.view) return;
    const { read, format } = got.view, { width, height } = format;
    const refs = new Map(format.refs.map((r) => [r.cell, r.color]));
    const seen = Array.from({ length: width * height }, (_, i) => (refs.has(i)
      ? { ref: true, color: refs.get(i), shape: null }
      : { ref: false, color: read.symbols[i] >> 2, shape: read.symbols[i] & 3 }));
    box.innerHTML = draw.toSVG({ width, height, cells: seen }, 330);
    const svg = box.firstChild;
    const fixed = new Set(), erased = new Set();
    if (got.ok) {
      for (const b of got.wrongBytes) for (const c of format.bytes[b]) {
        const right = got.cells[c];
        if (right.color !== seen[c].color || right.shape !== seen[c].shape) fixed.add(c);
      }
      for (const b of got.erasedBytes) for (const c of format.bytes[b]) erased.add(c);
    }
    seen.forEach((cell, i) => {
      const r = Math.floor(i / width), c = i % width;
      const rect = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
      const mark = fixed.has(i) ? ['#0a9c4a', ''] : erased.has(i) ? ['#b000b0', '.12 .12'] : ['transparent', ''];
      const attributes = { x: c + 0.07, y: r + 0.07, width: 0.86, height: 0.86, fill: 'transparent', stroke: mark[0], 'stroke-width': 0.14, 'stroke-dasharray': mark[1] };
      for (const [k, v] of Object.entries(attributes)) rect.setAttribute(k, v);
      rect.addEventListener('pointerenter', () => { $('cell-info').textContent = describe(got, cell, i, fixed.has(i), erased.has(i)); });
      svg.append(rect);
    });
  }

  function name(cell, row, col) {
    const corner = cell.shape > 1 ? `, прямой угол ${CORNER_NAMES[draw.triangleCorner(cell.shape, row, col)]}` : '';
    return `${COLOR_NAMES[cell.color]} ${SHAPE_NAMES[cell.shape]}${corner}`;
  }

  function describe(got, cell, i, fixed, erased) {
    const { width } = got.view.format, row = Math.floor(i / width), col = i % width;
    const where = `Ряд ${row + 1}, столбец ${col + 1}: `;
    if (cell.ref) return `${where}опорная клетка, ${COLOR_NAMES[cell.color]} цвет.`;
    const sure = got.view.read.confidence[i];
    return `${where}${name(cell, row, col)}, уверенность ${sure.toFixed(sure < 10 ? 1 : 0)}${fixed ? `; исправлено на: ${name(got.cells[i], row, col)}` : ''}${erased ? '; отложено как ненадёжное' : ''}.`;
  }

  // --- pictures ---

  async function readFile(file) {
    if (!file) return;
    stopCamera();
    let bitmap;
    try { bitmap = await createImageBitmap(file); } catch { fail('Браузер не может открыть этот файл как картинку.'); return; }
    const k = Math.min(1, 2600 / Math.max(bitmap.width, bitmap.height));
    picture.width = Math.round(bitmap.width * k);
    picture.height = Math.round(bitmap.height * k);
    pen.drawImage(bitmap, 0, 0, picture.width, picture.height);
    readPicture();
  }

  function fail(text) { $('verdict').dataset.state = 'no'; $('verdict').textContent = text; }

  $('pick').addEventListener('click', () => $('file').click());
  $('file').addEventListener('change', () => { readFile($('file').files[0]); $('file').value = ''; });
  addEventListener('dragover', (e) => { e.preventDefault(); document.body.classList.add('dropping'); });
  addEventListener('dragleave', (e) => { if (!e.relatedTarget) document.body.classList.remove('dropping'); });
  addEventListener('drop', (e) => { e.preventDefault(); document.body.classList.remove('dropping'); readFile(e.dataTransfer.files[0]); });
  addEventListener('paste', (e) => { const file = [...e.clipboardData.files][0]; if (file) readFile(file); });

  $('distort').addEventListener('click', () => {
    if (!figure) return;
    stopCamera();
    const pick = (list) => list[Math.floor(Math.random() * list.length)];
    const between = (a, b) => a + Math.random() * (b - a);
    const image = scene.render(scene.paintFigure(figure), figure, {
      size: between(0.8, 1.5) * Math.max(200, 14 * Math.max(figure.width, figure.height)), tilt: between(0, 45), blur: between(0.6, 2), noise: between(3, 14), jpeg: Math.round(between(30, 90)),
      light: pick([[1, 1, 1], [1, 0.72, 0.42], [1, 0.55, 0.2], [0.7, 0.88, 1]]), gradient: between(1, 3),
      ...pick([{}, { glare: between(0.03, 0.1) }, { finger: between(0.05, 0.2) }, { finger: between(0.05, 0.12), fingerAt: 'corner' }]),
    }, Math.floor(Math.random() * 1e9));
    picture.width = image.width;
    picture.height = image.height;
    pen.putImageData(new ImageData(image.data, image.width, image.height), 0, 0);
    readPicture();
  });

  // --- camera ---

  let stream = null;

  function stopCamera() {
    if (stream) for (const track of stream.getTracks()) track.stop();
    stream = null;
    $('camera').textContent = 'Включить камеру';
  }

  async function startCamera() {
    if (!navigator.mediaDevices) { fail('Камера работает только через https или на localhost.'); return; }
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: false, video: { facingMode: 'environment', width: { ideal: 1280 }, height: { ideal: 720 } } });
    } catch (error) { fail(`Камера не включилась: ${error.message}`); return; }
    $('camera').textContent = 'Выключить камеру';
    const video = $('video');
    video.srcObject = stream;
    await video.play();
    const mine = stream;
    let frames = 0;
    const started = performance.now();
    const step = () => {
      if (stream !== mine) return;
      if (video.videoWidth) {
        picture.width = video.videoWidth;
        picture.height = video.videoHeight;
        pen.drawImage(video, 0, 0);
        frames++;
        const got = readPicture({ budget: 150 });
        if (got.ok) {
          stopCamera();
          const dt = document.createElement('dt'), dd = document.createElement('dd');
          dt.textContent = 'Камера'; dd.textContent = `${frames} кадров, ${((performance.now() - started) / 1000).toFixed(1)} с до чтения`;
          $('facts').append(dt, dd);
          return;
        }
        $('verdict').textContent = got.view ? 'Фигура найдена, не двигайтесь…' : 'Ищу фигуру…';
      }
      requestAnimationFrame(step);
    };
    step();
  }
  $('camera').addEventListener('click', () => (stream ? stopCamera() : startCamera()));

  refill();
})();
