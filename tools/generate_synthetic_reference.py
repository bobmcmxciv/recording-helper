"""Generate public, deterministic test vectors. No human recordings or voiceprints.

Requires NumPy only for regeneration; the generated JSON is checked in for JVM tests.
"""
from pathlib import Path
import json
import numpy as np

rng = np.random.default_rng(20261011)
window = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 399)) ** .85
mel = lambda f: 1127 * np.log(1 + f / 700)
edges = np.linspace(mel(20), mel(8000), 82)
bins = mel(np.arange(256) * 16000 / 512)
weights = np.array([np.maximum(0, np.minimum((bins-edges[i])/(edges[i+1]-edges[i]),
                       (edges[i+2]-bins)/(edges[i+2]-edges[i+1]))) for i in range(80)])
clips = []
for frequency in (220, 530):
    t = np.arange(8000) / 16000
    pcm = np.round(1200 * np.sin(2*np.pi*(frequency*t+80*t*t)) + rng.normal(0, 60, len(t))).astype(np.int16)
    rows = []
    for offset in range(0, len(pcm)-399, 160):
        x = pcm[offset:offset+400].astype(np.float64)
        x -= x.mean()
        x = (x - .97*np.concatenate((x[:1], x[:-1]))) * window
        power = abs(np.fft.rfft(x, 512)) ** 2
        rows.append(np.log(np.maximum(weights @ power[:256], np.finfo(np.float32).eps)).astype(np.float32))
    rows = np.array(rows)
    mean = np.zeros(80, dtype=np.float32)
    for row in rows:
        mean += row / np.float32(len(rows))
    clips.append(dict(pcm16=pcm.astype(int).tolist(), frames=len(rows),
                      rows=(rows[[0, len(rows)//2, len(rows)-1]]-mean).tolist()))
points, groups = [], []
for group in range(3):
    for _ in range(10):
        point = rng.normal(0, .015, 16)
        point[group] += 1
        points.append((point / np.linalg.norm(point)).tolist())
        groups.append(group+1)
target = Path(__file__).resolve().parents[1] / 'app-android/app/src/test/resources/spk_ref.json'
target.write_text(json.dumps(dict(clips=clips, points=points, groups=groups), separators=(',', ':')), encoding='utf-8')
print('Wrote synthetic-only test reference:', target.name)
