"""The bot sounds of docs/notification-sounds.json, muyu figures: the CC0 knock (jonopodmore, Freesound 607215, resonance 1840 Hz) resampled
to C-pentatonic pitches, like a set of wooden fish of different sizes. Family and Friends are the masters
tao-muyu.wav (figure 6) and tao-muyu-desktop.wav (figure 5), made by hand earlier.

Run: python bot-figures.py 607215.wav sounds  (607215.wav: Freesound's preview decoded by ffmpeg)"""
import sys, json, subprocess, numpy as np
SR = 48000
SRC, OUT = sys.argv[1], sys.argv[2]
KNOCK_HZ = 1840.0

def load(p):
    raw = subprocess.run(['ffmpeg', '-loglevel', 'error', '-i', p, '-ac', '1', '-ar', str(SR), '-f', 'f32le', '-'],
                         capture_output=True, check=True).stdout
    return np.frombuffer(raw, '<f4').astype(np.float64)

def save(path, x):
    pcm = (np.clip(x, -1, 1) * 32767).astype('<i2').tobytes()
    hdr = b'RIFF' + (36 + len(pcm)).to_bytes(4, 'little') + b'WAVEfmt ' + (16).to_bytes(4, 'little')
    hdr += (1).to_bytes(2, 'little') + (1).to_bytes(2, 'little') + SR.to_bytes(4, 'little')
    hdr += (SR * 2).to_bytes(4, 'little') + (2).to_bytes(2, 'little') + (16).to_bytes(2, 'little')
    hdr += b'data' + len(pcm).to_bytes(4, 'little')
    open(path, 'wb').write(hdr + pcm)

src = load(SRC)
start = max(0, int(np.argmax(np.abs(src) > 0.05 * np.abs(src).max())) - int(0.001 * SR))
knock = src[start:start + int(1.2 * SR)].copy()
tail = int(0.4 * SR); knock[-tail:] *= np.linspace(1, 0, tail) ** 2

def at(hz):
    r = hz / KNOCK_HZ
    t = np.arange(0, len(knock) - 1, r)
    return np.interp(t, np.arange(len(knock)), knock)

N = {'G5': 783.99, 'A5': 880.0, 'C6': 1046.5, 'D6': 1174.66, 'E6': 1318.51, 'G6': 1567.98,
     'A6': 1760.0, 'C7': 2093.0, 'D7': 2349.32, 'E7': 2637.02}

def figure(notes):
    """notes: [(time s, note, gain)]"""
    parts = [(t, at(N[n]), g) for t, n, g in notes]
    length = max(t + len(x) / SR for t, x, _ in parts)
    out = np.zeros(int(length * SR) + 1)
    for t, x, g in parts:
        s = int(t * SR); out[s:s + len(x)] += g * x
    out = out / np.abs(out).max() * 10 ** (-1 / 20)
    end = len(out) - int(np.argmax(np.abs(out[::-1]) > 10 ** (-60 / 20)))
    return out[:end]

G = 0.42  # grace
FIGS = {
  'rise': ('Подъём', 'C – G', [(0, 'C6', .8), (0.12, 'G6', 1)]),
  'ladder': ('Лесенка', 'C – E – G', [(0, 'C6', .75), (0.09, 'E6', .85), (0.18, 'G6', 1)]),
  'high-ladder': ('Высокая лесенка', 'G – A – C', [(0, 'G6', .75), (0.09, 'A6', .85), (0.18, 'C7', 1)]),
  'repeat-step': ('Повтор и шаг', 'E – E – G', [(0, 'E6', .8), (0.1, 'E6', .8), (0.2, 'G6', 1)]),
  'question': ('Вопрос', 'A – E', [(0, 'A6', .85), (0.13, 'E6', 1)]),
  'swing': ('Качели', 'G – C – G', [(0, 'G6', .8), (0.1, 'C7', 1), (0.2, 'G6', .85)]),
  'long-short': ('Долгий — короткие', 'C … E G', [(0, 'C6', .9), (0.22, 'E6', .8), (0.31, 'G6', 1)]),
  'short-long': ('Короткие — долгий', 'E G … C', [(0, 'E6', .8), (0.08, 'G6', .8), (0.3, 'C7', 1)]),
  'low-fish': ('Низкая рыба', 'G₅ – C', [(0, 'G5', .9), (0.14, 'C6', 1)]),
  'run': ('Пробежка', 'C D E G', [(0, 'C6', .7), (0.07, 'D6', .75), (0.14, 'E6', .85), (0.21, 'G6', 1)]),
  'down-to-d': ('Спуск к ре', 'A G E D', [(0, 'A6', .8), (0.07, 'G6', .8), (0.14, 'E6', .85), (0.21, 'D6', 1)]),
  'fifth-up': ('Квинта вверх', 'D – A', [(0, 'D6', .8), (0.12, 'A6', 1)]),
  'woodpecker': ('Дятел', 'C⁷ ×3', [(0, 'C7', .8), (0.08, 'C7', .8), (0.16, 'C7', 1)]),
  'grace-up': ('Форшлаг вверх', '(G)C⁷', [(0, 'G6', G), (0.034, 'C7', 1)]),
  'two-tones': ('Два тона', 'E – E⁷', [(0, 'E6', .85), (0.14, 'E7', 1)]),
  'e-g-e': ('Ми-соль-ми', 'E – G – E', [(0, 'E6', .85), (0.1, 'G6', .85), (0.2, 'E6', 1)]),
}
meta = []
for key, (name, notes_label, notes) in FIGS.items():
    x = figure(notes); save(f'{OUT}/{key}.wav', x)
    meta.append({'id': key, 'name': name, 'notes': notes_label, 'seconds': round(len(x) / SR, 2)})
print(json.dumps(meta, ensure_ascii=False))
