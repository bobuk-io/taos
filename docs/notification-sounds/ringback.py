"""Ringback trials: a guqin phrase of ~1.6 s in a 4.5 s cycle, C pentatonic like the notification."""
import sys, numpy as np
SR = 48000
WORK, OUT = sys.argv[1], sys.argv[2]

def load(p):
    data = open(p, 'rb').read(); i = 12; fmt = raw = None
    while i < len(data):
        cid = data[i:i+4]; size = int.from_bytes(data[i+4:i+8], 'little'); body = data[i+8:i+8+size]
        if cid == b'fmt ': fmt = body
        if cid == b'data': raw = body
        i += 8 + size + (size & 1)
    return np.frombuffer(raw, dtype='<f4').astype(np.float64)

def save(path, x):
    x = np.clip(x, -1, 1); pcm = (x * 32767).astype('<i2').tobytes()
    hdr = b'RIFF' + (36 + len(pcm)).to_bytes(4, 'little') + b'WAVEfmt ' + (16).to_bytes(4, 'little')
    hdr += (1).to_bytes(2, 'little') + (1).to_bytes(2, 'little') + SR.to_bytes(4, 'little')
    hdr += (SR * 2).to_bytes(4, 'little') + (2).to_bytes(2, 'little') + (16).to_bytes(2, 'little')
    hdr += b'data' + len(pcm).to_bytes(4, 'little')
    open(path, 'wb').write(hdr + pcm)

def bandpass_partials(seg, f0, partials, width):
    n = 1 << int(np.ceil(np.log2(len(seg) * 2)))
    S = np.fft.rfft(seg, n); f = np.fft.rfftfreq(n, 1 / SR); mask = np.zeros_like(f)
    for k, g in partials:
        c = f0 * k; w = width * k
        mask += g * np.clip(1 - np.abs(f - c) / w, 0, 1) ** 0.5
    return np.fft.irfft(S * mask, n)[:len(seg)]

def fade(x, fin=0.002, fout=0.25):
    a = int(fin * SR); b = int(fout * SR); y = x.copy()
    y[:a] *= np.linspace(0, 1, a); y[-b:] *= np.linspace(1, 0, b) ** 2; return y

def shift(x, ratio):
    t = np.arange(0, len(x) - 1, ratio); return np.interp(t, np.arange(len(x)), x)

def normalize(x, db=-3.0):
    return x / np.max(np.abs(x)) * 10 ** (db / 20)

def place(notes, length):
    out = np.zeros(int(length * SR))
    for t, x, g in notes:
        s = int(t * SR); e = min(len(out), s + len(x)); out[s:e] += g * x[:e - s]
    return out

def cycle_and_preview(name, phrase, cycle=4.5, repeats=3):
    phrase = normalize(phrase)
    one = np.zeros(int(cycle * SR)); one[:min(len(phrase), len(one))] = phrase[:len(one)]
    save(f'{OUT}/{name}.wav', one)
    save(f'{OUT}/{name}-preview.wav', np.tile(one, repeats))

C6, G5, A5, D6, C5, G4 = 1046.5, 783.99, 880.0, 1174.66, 523.25, 392.0

# --- A: a harmonic (泛音) cut from xserra's Guqin-1 (CC BY 4.0), 1042 Hz at 51.76 s ---------------
src = load(f'{WORK}/161908.wav')
t0 = 51.76 - 0.02; seg = src[int(t0 * SR):int((t0 + 2.6) * SR)]
tone = bandpass_partials(seg, 1042.0, [(1, 1.0), (2, 0.5), (3, 0.25)], 28)
attack = seg * np.r_[np.ones(int(0.012 * SR)), np.linspace(1, 0, int(0.02 * SR)), np.zeros(len(seg))][:len(seg)]
harm = fade(tone + 0.35 * attack)
a_g = shift(harm, G5 / 1042.0); a_c = shift(harm, C6 / 1042.0)
cycle_and_preview('A-harmonic-G-C', place([(0.0, a_g, 0.8), (0.38, a_c, 1.0)], 3.6))

# --- B: an open string (散音), the full plucked sound: RafaelCaro's last string (CC BY 4.0), a steady
# D4 (293.9 Hz) at 5.64 s that rings to the end of the file. Down to G3 → C4: deep, like the instrument.
src_b = load(f'{WORK}/176266.wav')
t0 = 5.64 - 0.02; seg = src_b[int(t0 * SR):]
pluck = fade(seg, fout=0.35)
b_g = shift(pluck, 196.0 / 293.9); b_c = shift(pluck, 261.63 / 293.9)
cycle_and_preview('B-open-string-G-C', place([(0.0, b_g, 0.8), (0.42, b_c, 1.0)], 2.9))

# --- C: synthesised harmonics, no licence: G5–A5–C6 with a gentle 吟 (slow vibrato) on the last ----
def synth(f, dur=1.8, vib=0.0):
    t = np.arange(int(dur * SR)) / SR
    cents = vib * np.sin(2 * np.pi * 5.0 * t) * np.clip((t - 0.25) / 0.3, 0, 1)
    ph = 2 * np.pi * np.cumsum(f * 2 ** (cents / 1200)) / SR
    x = (np.sin(ph) * np.exp(-t / 0.75) + 0.22 * np.sin(2 * ph) * np.exp(-t / 0.35)
         + 0.07 * np.sin(3 * ph) * np.exp(-t / 0.2))
    rng = np.random.default_rng(7); click = rng.normal(0, 1, len(t)) * np.exp(-t / 0.004) * 0.15
    return fade(x + click, fin=0.003, fout=0.3)
cycle_and_preview('C-synth-G-A-C', place([(0.0, synth(G5), 0.7), (0.22, synth(A5), 0.75), (0.5, synth(C6, 2.0, 9), 1.0)], 2.6))
print('ok')
