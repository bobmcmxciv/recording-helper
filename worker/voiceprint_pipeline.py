#!/usr/bin/env python3
"""Full-corpus offline Chinese 3D-Speaker CAM++ voiceprint library & role-based call analysis pipeline.

Zero PyTorch dependency: uses onnxruntime (campplus_cn_common.onnx, 192-dim), PyAV (in-process libav),
and vectorized NumPy Kaldi 80-dim Fbank (verified cos=0.919 parity against PyTorch torchaudio.compliance.kaldi.fbank).

Stages:
  1. enroll      : Build unified voiceprint library from stereo WeChat (physical L/R split) + mono phone calls
                   + voiceprint-verified entity merging -> push to NAS /api/voiceprints/people/batch.
  2. diarize-all : Diarize & attribute speakers across all NAS media_assets (stereo split, mono 1v1,
                   multi-party meeting clustering + open-set recognition + turn text alignment) -> push batches
                   to NAS /api/voiceprints/diarization/batch -> trigger /api/voiceprints/recompute.
  3. analyze-one : Single-asset helper used by vault_gpu_worker.py for live post-ASR speaker attribution.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import io
import json
import math
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

import av
import numpy as np
import onnxruntime as ort

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        try:
            _s.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass

# ---------- Exact Kaldi 80-dim Fbank ----------
def _mel_filterbank(sr: int = 16000, n_fft: int = 512, n_mels: int = 80, low_freq: float = 20.0, high_freq: float = 8000.0) -> np.ndarray:
    def hz2mel(f: float) -> float:
        return 1127.0 * math.log(1.0 + f / 700.0)

    def mel2hz(m: float) -> float:
        return 700.0 * (math.exp(m / 1127.0) - 1.0)

    m_pts = np.linspace(hz2mel(low_freq), hz2mel(high_freq), n_mels + 2)
    f_pts = np.array([mel2hz(float(m)) for m in m_pts], dtype=np.float32)
    fft_freqs = np.linspace(0.0, sr / 2.0, n_fft // 2 + 1, dtype=np.float32)
    fb = np.zeros((n_mels, n_fft // 2 + 1), dtype=np.float32)
    for i in range(n_mels):
        left, center, right = f_pts[i], f_pts[i + 1], f_pts[i + 2]
        up = (fft_freqs - left) / max(center - left, 1e-9)
        down = (right - fft_freqs) / max(right - center, 1e-9)
        fb[i] = np.maximum(0.0, np.minimum(up, down))
    return fb


_FB = _mel_filterbank()
_POVEY = ((0.5 - 0.5 * np.cos(2.0 * np.pi * np.arange(400, dtype=np.float32) / 399.0)) ** 0.85).astype(np.float32)


def kaldi_fbank(pcm_f32: np.ndarray) -> np.ndarray | None:
    x = pcm_f32.astype(np.float32) * 32768.0
    n = len(x)
    if n < 400:
        return None
    n_frames = 1 + (n - 400) // 160
    if n_frames < 10:
        return None
    idx = np.arange(400)[None, :] + np.arange(n_frames)[:, None] * 160
    frames = x[idx].copy()
    frames -= frames.mean(axis=1, keepdims=True)
    frames[:, 1:] -= 0.97 * frames[:, :-1]
    frames[:, 0] *= 0.03
    frames *= _POVEY[None, :]
    spec = np.fft.rfft(frames, n=512, axis=1)
    power = (spec.real ** 2 + spec.imag ** 2).astype(np.float32)
    mel = np.maximum(power @ _FB.T, 1.1920929e-7)
    feat = np.log(mel)
    feat -= feat.mean(axis=0, keepdims=True)
    return feat


def l2_norm(v: np.ndarray) -> np.ndarray:
    n = float(np.linalg.norm(v))
    return (v / (n + 1e-9)).astype(np.float32)


def cos_sim(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.dot(a, b) / (np.linalg.norm(a) * np.linalg.norm(b) + 1e-9))


# ---------- Audio Decoding & VAD ----------
def decode_audio_16k(raw_bytes: bytes, max_sec: float = 1800.0) -> tuple[list[np.ndarray], float, float]:
    """Decode audio bytes to 16kHz float32 channels ([mono] or [L, R]), returning (channels, decoded_dur, true_dur)."""
    container = av.open(io.BytesIO(raw_bytes))
    try:
        if not container.streams.audio:
            return [], 0.0, 0.0
        stream = container.streams.audio[0]
        true_dur = 0.0
        try:
            if stream.duration and stream.time_base:
                true_dur = float(stream.duration * stream.time_base)
            elif container.duration:
                true_dur = float(container.duration) / 1_000_000.0
        except Exception:
            true_dur = 0.0
        n_ch = int(stream.channels or 1)
        layout = "stereo" if n_ch >= 2 else "mono"
        resampler = av.audio.resampler.AudioResampler(format="fltp", layout=layout, rate=16000)
        chunks_l: list[np.ndarray] = []
        chunks_r: list[np.ndarray] = []
        max_samples = int(max_sec * 16000) if max_sec > 0 else 0
        got_samples = 0
        for packet in container.demux(stream):
            if packet.dts is None and packet.size == 0:
                continue
            try:
                for frame in packet.decode():
                    for rf in resampler.resample(frame):
                        arr = rf.to_ndarray()
                        chunks_l.append(arr[0])
                        got_samples += arr.shape[1]
                        if arr.shape[0] >= 2:
                            chunks_r.append(arr[1])
            except Exception:
                continue
            if max_samples and got_samples >= max_samples:
                break
        if not chunks_l:
            return [], 0.0, 0.0
        L = np.concatenate(chunks_l).astype(np.float32, copy=False)
        del chunks_l
        dec_dur = float(len(L)) / 16000.0
        if chunks_r:
            R = np.concatenate(chunks_r).astype(np.float32, copy=False)
            del chunks_r
            m = min(len(L), len(R))
            dec_dur = float(m) / 16000.0
            return [L[:m], R[:m]], dec_dur, max(true_dur, dec_dur)
        return [L], dec_dur, max(true_dur, dec_dur)
    finally:
        container.close()


def is_orthogonal_stereo(L: np.ndarray, R: np.ndarray) -> bool:
    """Detect whether 2-channel audio has genuinely independent L/R channels (e.g. WeChat split call)."""
    n = min(len(L), len(R), 16000 * 60)
    if n < 16000:
        return False
    l_s, r_s = L[:n], R[:n]
    rms_l = float(np.sqrt(np.mean(l_s * l_s)))
    rms_r = float(np.sqrt(np.mean(r_s * r_s)))
    if rms_l < 0.002 and rms_r < 0.002:
        return False
    rms_d = float(np.sqrt(np.mean((l_s - r_s) ** 2)))
    return (rms_d / max(rms_l + rms_r, 1e-6)) > 0.35


def extract_speech_intervals(pcm: np.ndarray, sr: int = 16000, block_sec: float = 0.2, min_dur: float = 0.4, merge_gap: float = 0.8) -> list[tuple[float, float]]:
    """Fast vectorized RMS speech interval detector."""
    bs = int(block_sec * sr)
    n_blocks = len(pcm) // bs
    if n_blocks < 2:
        return []
    blk = pcm[: n_blocks * bs].reshape(n_blocks, bs)
    rms = np.sqrt(np.einsum("ij,ij->i", blk, blk) / bs)
    p90 = float(np.percentile(rms, 90))
    if p90 < 0.005:
        return []
    thr = max(0.007, p90 * 0.16)
    active = rms >= thr
    intervals: list[tuple[float, float]] = []
    start = None
    for i, a in enumerate(active):
        if a and start is None:
            start = i * block_sec
        elif not a and start is not None:
            end = i * block_sec
            if end - start >= min_dur:
                if intervals and start - intervals[-1][1] <= merge_gap:
                    intervals[-1] = (intervals[-1][0], end)
                else:
                    intervals.append((start, end))
            start = None
    if start is not None:
        end = n_blocks * block_sec
        if end - start >= min_dur:
            if intervals and start - intervals[-1][1] <= merge_gap:
                intervals[-1] = (intervals[-1][0], end)
            else:
                intervals.append((start, end))
    return intervals


def extract_active_windows(
    pcm: np.ndarray,
    sr: int = 16000,
    win_sec: float = 1.5,
    hop_sec: float = 1.5,
    max_wins: int = 48,
) -> list[tuple[float, float, np.ndarray]]:
    """Return list of (start_sec, end_sec, pcm_slice) for speech-active windows."""
    W = int(win_sec * sr)
    H = int(hop_sec * sr)
    if len(pcm) < W:
        return []
    bs = 1600  # 0.1s
    n_blocks = len(pcm) // bs
    if n_blocks < 8:
        return []
    blk = pcm[: n_blocks * bs].reshape(n_blocks, bs)
    rms = np.sqrt(np.einsum("ij,ij->i", blk, blk) / bs)
    p85 = float(np.percentile(rms, 85))
    if p85 < 0.005:
        return []
    thr = max(0.007, p85 * 0.17)
    wins: list[tuple[float, float, np.ndarray]] = []
    cur = 0
    while cur + W <= len(pcm):
        b0, b1 = cur // bs, (cur + W) // bs
        if float(np.mean(rms[b0:b1] >= thr)) >= 0.42:
            wins.append((cur / sr, (cur + W) / sr, pcm[cur : cur + W]))
        cur += H
    if len(wins) > max_wins:
        idx = np.linspace(0, len(wins) - 1, max_wins).astype(int)
        wins = [wins[i] for i in idx]
    return wins


# ---------- Filename Contact Parsing & Normalization ----------
RE_MIUI_CALL = re.compile(r"^(.+?)[（(]([0-9+\-\s]{5,})[)）]_\d{8,}")
RE_WX_NAMED = re.compile(r"^微信录音\s+(.+?)_\d{8,}")
RE_OPPO_CALL = re.compile(r"^(.+?)[-_](\d{10,14})\.")
BAD_CONTACT_NAMES = {"语音通话", "微信录音", "腾讯会议录音", "微信", "标准录音", "现场录音", "通话录音", "录音"}
FAMILY_HINTS = ("妈妈", "爸爸", "老妈", "老爸", "老婆", "媳妇", "老公", "爷爷", "奶奶", "姥姥", "姥爷", "姐姐", "哥哥", "弟弟", "妹妹", "舅", "姨", "姑", "叔", "伯", "岳父", "岳母", "丈母娘")
EMOJI_RE = re.compile(r"[\U00010000-\U0010ffff\u2600-\u27bf\ufe0f]+")


def normalize_phone(raw: str) -> str:
    digits = re.sub(r"\D+", "", raw or "")
    if digits.startswith("86") and len(digits) == 13:
        digits = digits[2:]
    return digits


def normalize_name(raw: str) -> str:
    s = EMOJI_RE.sub("", (raw or "")).strip()
    s = re.sub(r"\s+", " ", s).strip(" -_·•")
    return s


def classify_asset_filename(filename: str) -> dict[str, Any]:
    """Classify recording category and extract labeled contact name / phone if present."""
    fn = (filename or "").strip()
    if fn.startswith("腾讯会议录音"):
        return {"category": "tencent_meeting", "is_multiparty": True, "contact_name": "", "phone": "", "raw_label": ""}
    if fn.startswith("微信录音 语音通话") or fn.startswith("微信录音_"):
        return {"category": "wechat_unnamed", "is_multiparty": True, "contact_name": "", "phone": "", "raw_label": ""}
    if fn.startswith("标准录音") or fn.startswith("现场录音") or fn.startswith("mic-") or fn.startswith("Record"):
        return {"category": "field_or_standard", "is_multiparty": True, "contact_name": "", "phone": "", "raw_label": ""}

    m_wx = RE_WX_NAMED.match(fn)
    if m_wx:
        raw = m_wx.group(1).strip()
        norm = normalize_name(raw)
        if norm and norm not in BAD_CONTACT_NAMES:
            return {"category": "wechat_named", "is_multiparty": False, "contact_name": norm, "phone": "", "raw_label": raw}
        return {"category": "wechat_unnamed", "is_multiparty": True, "contact_name": "", "phone": "", "raw_label": raw}

    m_miui = RE_MIUI_CALL.match(fn)
    if m_miui:
        raw_n = m_miui.group(1).strip()
        phone = normalize_phone(m_miui.group(2))
        norm = normalize_name(raw_n)
        if norm.isdigit() or norm == phone:
            return {"category": "phone_bare_number", "is_multiparty": False, "contact_name": "", "phone": phone or norm, "raw_label": f"{raw_n}({m_miui.group(2).strip()})"}
        if norm and norm not in BAD_CONTACT_NAMES:
            return {"category": "phone_labeled", "is_multiparty": False, "contact_name": norm, "phone": phone, "raw_label": f"{raw_n}({m_miui.group(2).strip()})"}

    m_oppo = RE_OPPO_CALL.match(fn)
    if m_oppo and not fn.startswith("imp-"):
        raw_n = m_oppo.group(1).strip()
        is_wx_oppo = raw_n.startswith("微信-") or raw_n.startswith("微信 ")
        clean_raw = raw_n[3:].strip() if is_wx_oppo else raw_n
        norm = normalize_name(clean_raw)
        digits = normalize_phone(norm)
        if digits and len(digits) >= 7 and (norm.replace("+", "").replace("-", "").replace(" ", "").isdigit()):
            return {"category": "phone_bare_number", "is_multiparty": False, "contact_name": "", "phone": digits, "raw_label": raw_n}
        if norm and norm not in BAD_CONTACT_NAMES:
            return {"category": "wechat_named" if is_wx_oppo else "phone_labeled", "is_multiparty": False, "contact_name": norm, "phone": "", "raw_label": raw_n}
        if is_wx_oppo:
            return {"category": "wechat_unnamed", "is_multiparty": True, "contact_name": "", "phone": "", "raw_label": raw_n}

    return {"category": "other", "is_multiparty": True, "contact_name": "", "phone": "", "raw_label": ""}


def guess_role_tag(name: str, is_self: bool = False) -> str:
    if is_self:
        return "本人"
    for h in FAMILY_HINTS:
        if h in name:
            return "家人"
    return "联系人"


def make_person_id(key: str) -> str:
    return "spk-" + hashlib.sha256(key.encode("utf-8")).hexdigest()[:12]


# ---------- Clustering Helpers ----------
def cos_kmeans2(embs: np.ndarray, iters: int = 20) -> tuple[np.ndarray, np.ndarray, float]:
    sim = embs @ embs.T
    i, j = np.unravel_index(np.argmin(sim), sim.shape)
    cents = np.stack([embs[i].copy(), embs[j].copy()])
    labels = np.zeros(len(embs), dtype=int)
    for it in range(iters):
        new = (embs @ cents.T).argmax(axis=1)
        if it > 0 and np.array_equal(new, labels):
            break
        labels = new
        for k in (0, 1):
            sel = labels == k
            if sel.any():
                cents[k] = l2_norm(embs[sel].mean(axis=0))
    sep = 1.0 - float(np.dot(cents[0], cents[1]))
    return labels, cents, sep


def agglomerative_cosine_cluster(embs: np.ndarray, dist_thr: float = 0.44, max_k: int = 8) -> tuple[np.ndarray, list[np.ndarray]]:
    """Average-linkage agglomerative clustering on L2-normalized embeddings (pure NumPy, fast for N<=200)."""
    n = len(embs)
    if n == 0:
        return np.zeros(0, dtype=int), []
    if n == 1:
        return np.zeros(1, dtype=int), [embs[0]]
    clusters: list[list[int]] = [[i] for i in range(n)]
    cents: list[np.ndarray] = [embs[i].copy() for i in range(n)]

    while len(clusters) > 1:
        C = np.stack(cents, axis=0)
        sim = C @ C.T
        np.fill_diagonal(sim, -2.0)
        idx = int(np.argmax(sim))
        a, b = divmod(idx, len(clusters))
        best_sim = float(sim[a, b])
        if 1.0 - best_sim > dist_thr and len(clusters) <= max_k:
            break
        if a > b:
            a, b = b, a
        clusters[a].extend(clusters[b])
        del clusters[b]
        cents[a] = l2_norm(embs[clusters[a]].mean(axis=0))
        del cents[b]

    # Drop tiny noise clusters (<2 windows) by reassigning to nearest substantial cluster
    big = [i for i, cl in enumerate(clusters) if len(cl) >= 2]
    if not big:
        big = [int(np.argmax([len(cl) for cl in clusters]))]
    big_cents = [cents[i] for i in big]
    C_big = np.stack(big_cents, axis=0)
    labels = (embs @ C_big.T).argmax(axis=1)
    # Recompute clean centroids
    final_cents: list[np.ndarray] = []
    remap: dict[int, int] = {}
    for k in range(len(big_cents)):
        sel = labels == k
        if sel.any():
            remap[k] = len(final_cents)
            final_cents.append(l2_norm(embs[sel].mean(axis=0)))
    labels = np.array([remap[int(x)] for x in labels], dtype=int)
    return labels, final_cents


def smooth_labels(labels: list[str], window: int = 3) -> list[str]:
    if len(labels) < 3:
        return labels
    out = list(labels)
    half = window // 2
    for i in range(len(labels)):
        lo, hi = max(0, i - half), min(len(labels), i + half + 1)
        out[i] = Counter(labels[lo:hi]).most_common(1)[0][0]
    return out


# ---------- Per-Process ONNX Worker ----------
_WORKER_SESS = None
_WORKER_IN = ""
_WORKER_SERVER = ""
_WORKER_TOKEN = ""


def _init_worker(model_path: str, server: str, token: str, threads: int = 2) -> None:
    global _WORKER_SESS, _WORKER_IN, _WORKER_SERVER, _WORKER_TOKEN
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = threads
    opts.inter_op_num_threads = 1
    _WORKER_SESS = ort.InferenceSession(model_path, sess_options=opts, providers=["CPUExecutionProvider"])
    _WORKER_IN = _WORKER_SESS.get_inputs()[0].name
    _WORKER_SERVER = server.rstrip("/")
    _WORKER_TOKEN = token


def _embed_windows(wins: list[tuple[float, float, np.ndarray]], batch_size: int = 16) -> tuple[list[tuple[float, float]], np.ndarray | None]:
    if not wins:
        return [], None
    feats = []
    times = []
    for s, e, pcm in wins:
        f = kaldi_fbank(pcm)
        if f is not None:
            feats.append(f)
            times.append((s, e))
    if not feats:
        return [], None
    # Pad/trim to uniform frame length within each batch (all fixed win_sec share exact shape)
    min_t = min(f.shape[0] for f in feats)
    feats = [f[:min_t] for f in feats]
    embs_parts = []
    for i in range(0, len(feats), batch_size):
        batch = np.stack(feats[i : i + batch_size], axis=0).astype(np.float32)
        out = _WORKER_SESS.run(None, {_WORKER_IN: batch})[0]
        out = out / (np.linalg.norm(out, axis=1, keepdims=True) + 1e-9)
        embs_parts.append(out.astype(np.float32))
    return times, np.concatenate(embs_parts, axis=0)


def _fetch_audio(asset_id: str) -> bytes:
    url = f"{_WORKER_SERVER}/api/vault/audio/{asset_id}"
    req = urllib.request.Request(url, headers={"X-Auth-Token": _WORKER_TOKEN})
    with urllib.request.urlopen(req, timeout=45) as r:
        return r.read()


def _http_json(server: str, token: str, path: str, payload: Any = None, timeout: int = 120) -> Any:
    url = server.rstrip("/") + path
    headers = {"X-Auth-Token": token}
    data = None
    method = "GET"
    if payload is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        method = "POST"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


# ---------- Stage 1 Worker Tasks ----------
def _enroll_wechat_task(item: dict[str, Any]) -> dict[str, Any]:
    aid = item["id"]
    try:
        raw = _fetch_audio(aid)
        chs, _, dur = decode_audio_16k(raw, max_sec=600.0)
        if not chs or dur < 3.0:
            return {"ok": False, "id": aid, "reason": "short"}
        if len(chs) == 2 and is_orthogonal_stereo(chs[0], chs[1]):
            wl = extract_active_windows(chs[0], win_sec=2.0, hop_sec=2.0, max_wins=24)
            wr = extract_active_windows(chs[1], win_sec=2.0, hop_sec=2.0, max_wins=24)
            _, el = _embed_windows(wl)
            _, er = _embed_windows(wr)
            ml = l2_norm(el.mean(axis=0)).tolist() if el is not None and len(el) >= 2 else None
            mr = l2_norm(er.mean(axis=0)).tolist() if er is not None and len(er) >= 2 else None
            return {
                "ok": True, "id": aid, "contact_key": item["contact_key"], "stereo": True, "dur": dur,
                "L": ml, "L_sec": len(wl) * 2.0, "R": mr, "R_sec": len(wr) * 2.0,
            }
        # Fallback: mono WeChat
        wm = extract_active_windows(chs[0], win_sec=1.5, hop_sec=0.75, max_wins=48)
        _, em = _embed_windows(wm)
        if em is None or len(em) < 6:
            return {"ok": False, "id": aid, "reason": "few_wins"}
        labels, cents, sep = cos_kmeans2(em)
        return {
            "ok": True, "id": aid, "contact_key": item["contact_key"], "stereo": False, "dur": dur,
            "c0": cents[0].tolist(), "s0": float((labels == 0).sum()) * 0.75,
            "c1": cents[1].tolist(), "s1": float((labels == 1).sum()) * 0.75,
            "sep": sep,
        }
    except Exception as e:
        return {"ok": False, "id": aid, "reason": str(e)[:100]}


def _enroll_phone_task(item: dict[str, Any]) -> dict[str, Any]:
    aid = item["id"]
    try:
        raw = _fetch_audio(aid)
        chs, _, dur = decode_audio_16k(raw, max_sec=600.0)
        if not chs or dur < 4.0:
            return {"ok": False, "id": aid, "reason": "short"}
        pcm = chs[0] if len(chs) == 1 else (0.5 * (chs[0] + chs[1]))
        hop = 0.75 if dur <= 120.0 else 1.5
        wm = extract_active_windows(pcm, win_sec=1.5, hop_sec=hop, max_wins=64)
        _, em = _embed_windows(wm)
        if em is None or len(em) < 5:
            return {"ok": False, "id": aid, "reason": "few_wins"}
        labels, cents, sep = cos_kmeans2(em)
        # Trim 15% outliers per cluster
        out = []
        for k in (0, 1):
            sel = labels == k
            cnt = int(sel.sum())
            if cnt < 2:
                out.append((None, 0.0))
                continue
            sims = em[sel] @ cents[k]
            keep = sims >= float(np.quantile(sims, 0.15))
            vec = l2_norm(em[sel][keep].mean(axis=0))
            out.append((vec.tolist(), float(cnt) * hop))
        return {
            "ok": True, "id": aid, "contact_key": item["contact_key"], "dur": dur,
            "c0": out[0][0], "s0": out[0][1], "c1": out[1][0], "s1": out[1][1], "sep": sep,
        }
    except Exception as e:
        return {"ok": False, "id": aid, "reason": str(e)[:100]}


# ---------- Stage 2 Worker Task: Full-Corpus Diarization + Role Attribution ----------
_DIARIZE_LIB: dict[str, Any] = {}


def _init_diarize_worker(model_path: str, server: str, token: str, lib_path: str, threads: int = 2) -> None:
    global _DIARIZE_LIB
    _init_worker(model_path, server, token, threads=threads)
    lib = json.loads(Path(lib_path).read_text(encoding="utf-8"))
    # Pre-build fast matrix of all voiceprints: (M, 192)
    vecs = []
    meta = []  # (person_id, display_name, is_self, channel)
    me_vecs = []
    by_person: dict[str, list[np.ndarray]] = {}
    for p in lib["people"]:
        pid = p["id"]
        name = p["displayName"]
        is_self = bool(p.get("isSelf"))
        for emb_item in p.get("embeddings") or []:
            v = l2_norm(np.array(emb_item["vec"], dtype=np.float32))
            vecs.append(v)
            meta.append((pid, name, is_self, emb_item.get("channel", "any")))
            by_person.setdefault(pid, []).append(v)
            if is_self:
                me_vecs.append(v)
    self_name = next((p["displayName"] for p in lib["people"] if p.get("isSelf")), os.environ.get("RH_OWNER_NAME", "本人"))
    _DIARIZE_LIB = {
        "mat": np.stack(vecs, axis=0) if vecs else np.zeros((0, 192), dtype=np.float32),
        "meta": meta,
        "me_mat": np.stack(me_vecs, axis=0) if me_vecs else np.zeros((0, 192), dtype=np.float32),
        "by_person": by_person,
        "person_names": {p["id"]: p["displayName"] for p in lib["people"]},
        "alias_to_pid": lib.get("alias_to_pid", {}),
        "self_name": self_name,
    }


def _match_vector(vec: np.ndarray, prefer_pid: str = "", prefer_boost: float = 0.08, threshold: float = 0.48) -> tuple[str, str, bool, float]:
    mat = _DIARIZE_LIB["mat"]
    meta = _DIARIZE_LIB["meta"]
    if len(mat) == 0:
        return "spk-unknown", "未知说话人", False, 0.0
    sims = mat @ vec
    # Aggregate best score per person
    best_per_p: dict[str, tuple[float, str, bool]] = {}
    for idx, sc in enumerate(sims):
        pid, name, is_self, _ = meta[idx]
        s = float(sc)
        if pid == prefer_pid and prefer_boost > 0:
            s += prefer_boost
        prev = best_per_p.get(pid)
        if prev is None or s > prev[0]:
            best_per_p[pid] = (s, name, is_self)
    best_pid = max(best_per_p, key=lambda k: best_per_p[k][0])
    raw_score, best_name, is_self = best_per_p[best_pid]
    true_score = raw_score - (prefer_boost if best_pid == prefer_pid else 0.0)
    if raw_score >= threshold:
        return best_pid, best_name, is_self, true_score
    return "spk-unknown", "未知说话人", False, true_score


def _align_turns_with_text(
    raw_turns: list[dict[str, Any]],
    segments: list[dict[str, Any]],
    transcript: str,
    max_turns: int = 120,
) -> list[dict[str, Any]]:
    """Attach text to speaker turns using exact segment timestamps when present, else VAD-proportional sentence mapping."""
    if not raw_turns:
        return []
    # Case 1: Exact ASR segment timestamps available
    if segments and isinstance(segments, list) and len(segments) >= 1 and isinstance(segments[0], dict) and "start" in segments[0]:
        attributed: list[dict[str, Any]] = []
        for seg in segments:
            s = float(seg.get("start") or 0.0)
            e = float(seg.get("end") or s)
            txt = str(seg.get("text") or "").strip()
            if not txt:
                continue
            # Find turn with max overlap (or nearest)
            best_t = None
            best_ov = -1.0
            for t in raw_turns:
                ov = min(e, t["endSec"]) - max(s, t["startSec"])
                if ov > best_ov:
                    best_ov = ov
                    best_t = t
            if best_t is None or best_ov < 0:
                mid = 0.5 * (s + e)
                best_t = min(raw_turns, key=lambda t: abs(0.5 * (t["startSec"] + t["endSec"]) - mid))
            if attributed and attributed[-1]["personId"] == best_t["personId"] and attributed[-1]["label"] == best_t["label"] and (s - attributed[-1]["endSec"]) < 4.0 and len(attributed[-1]["text"]) < 360:
                attributed[-1]["endSec"] = round(max(attributed[-1]["endSec"], e), 2)
                attributed[-1]["text"] = (attributed[-1]["text"] + " " + txt).strip()
            else:
                attributed.append({
                    "startSec": round(s, 2),
                    "endSec": round(e, 2),
                    "personId": best_t["personId"],
                    "label": best_t["label"],
                    "isSelf": best_t["isSelf"],
                    "similarity": round(float(best_t.get("similarity") or 0.0), 3),
                    "text": txt,
                })
        return attributed[:max_turns]

    # Case 2: Plain transcript without timestamps -> proportional alignment onto detected speaker turns
    txt_clean = (transcript or "").strip()
    if not txt_clean:
        return raw_turns[:max_turns]
    # Merge adjacent same-speaker raw_turns first
    merged: list[dict[str, Any]] = []
    for t in raw_turns:
        if merged and merged[-1]["personId"] == t["personId"] and merged[-1]["label"] == t["label"] and (t["startSec"] - merged[-1]["endSec"]) < 3.0:
            merged[-1]["endSec"] = round(max(merged[-1]["endSec"], t["endSec"]), 2)
        else:
            merged.append(dict(t))
    sents = [s.strip() for s in re.split(r"(?<=[。！？!?])\s+|\n+", txt_clean) if s.strip()]
    if not sents:
        return merged[:max_turns]
    # Cap merged turns to reasonable count for alignment
    if len(merged) > max_turns:
        # Keep evenly spaced or longest turns
        merged = merged[:max_turns]
    durs = np.array([max(0.5, t["endSec"] - t["startSec"]) for t in merged], dtype=np.float64)
    cum_t = np.cumsum(durs) / float(durs.sum())
    sent_lens = np.array([max(1, len(s)) for s in sents], dtype=np.float64)
    cum_s = np.cumsum(sent_lens) / float(sent_lens.sum())
    buckets: list[list[str]] = [[] for _ in merged]
    for si, s in enumerate(sents):
        pos = float(cum_s[si])
        ti = int(np.searchsorted(cum_t, pos, side="left"))
        ti = min(ti, len(merged) - 1)
        buckets[ti].append(s)
    out = []
    for ti, t in enumerate(merged):
        out.append({
            "startSec": round(t["startSec"], 2),
            "endSec": round(t["endSec"], 2),
            "personId": t["personId"],
            "label": t["label"],
            "isSelf": t["isSelf"],
            "similarity": round(float(t.get("similarity") or 0.0), 3),
            "text": "".join(buckets[ti])[:1000],
        })
    return [x for x in out if x["text"] or (x["endSec"] - x["startSec"]) >= 1.5][:max_turns]


def _diarize_asset_task(item: dict[str, Any]) -> dict[str, Any]:
    aid = item["id"]
    fn = item["filename"]
    cls = classify_asset_filename(fn)
    alias_to_pid = _DIARIZE_LIB["alias_to_pid"]
    prefer_pid = ""
    if cls["contact_name"]:
        prefer_pid = alias_to_pid.get(cls["contact_name"], "")
    if not prefer_pid and cls["phone"]:
        prefer_pid = alias_to_pid.get(cls["phone"], "")
    prefer_name = _DIARIZE_LIB["person_names"].get(prefer_pid, cls["contact_name"] or cls["phone"] or "")
    segments = item.get("segments") or []
    transcript = item.get("transcript") or ""
    need_turns = bool(segments) or cls["is_multiparty"] or (float(item.get("size_bytes") or 0) >= 1_200_000)

    try:
        raw = _fetch_audio(aid)
        max_dec = 3600.0 if cls["is_multiparty"] else 1200.0
        chs, dec_dur, dur = decode_audio_16k(raw, max_sec=max_dec)
        del raw
        if not chs or dec_dur < 1.5:
            return {"assetId": aid, "status": "skipped", "method": "too-short", "durationSec": round(dur, 2), "speakers": []}
        dur_scale = max(1.0, dur / max(dec_dur, 1.0))

        me_mat = _DIARIZE_LIB["me_mat"]
        self_label = _DIARIZE_LIB.get("self_name") or os.environ.get("RH_OWNER_NAME", "本人")
        # ---- MODE A: Orthogonal Stereo (WeChat dual-channel physical split ONLY; never room-mic stereo) ----
        if cls["category"] in ("wechat_named", "wechat_unnamed") and len(chs) == 2 and is_orthogonal_stereo(chs[0], chs[1]):
            iv_l = extract_speech_intervals(chs[0])
            iv_r = extract_speech_intervals(chs[1])
            wl = extract_active_windows(chs[0], win_sec=2.0, hop_sec=2.0, max_wins=4)
            wr = extract_active_windows(chs[1], win_sec=2.0, hop_sec=2.0, max_wins=4)
            # Single batched ONNX call for both channels
            comb = wl + wr
            _, ec = _embed_windows(comb)
            nl = len(wl)
            el = ec[:nl] if (ec is not None and nl > 0) else None
            er = ec[nl:] if (ec is not None and len(wr) > 0) else None
            ml = l2_norm(el.mean(axis=0)) if el is not None and len(el) else None
            mr = l2_norm(er.mean(axis=0)) if er is not None and len(er) else None

            sim_l_me = float((me_mat @ ml).max()) if (ml is not None and len(me_mat)) else -1.0
            sim_r_me = float((me_mat @ mr).max()) if (mr is not None and len(me_mat)) else -1.0
            me_on_r = sim_r_me >= sim_l_me

            def _id_channel(vec: np.ndarray | None, is_me_side: bool, ch_name: str) -> tuple[str, str, bool, float]:
                if is_me_side and (sim_r_me if ch_name == "R" else sim_l_me) >= 0.35:
                    return "spk-me", self_label, True, max(sim_r_me if ch_name == "R" else sim_l_me, 0.0)
                if vec is None:
                    if not is_me_side and prefer_pid:
                        return prefer_pid, prefer_name, False, 0.0
                    return ("spk-me", self_label, True, 0.0) if is_me_side else ("spk-unknown", prefer_name or "未知说话人", False, 0.0)
                pid, lbl, is_s, sc = _match_vector(vec, prefer_pid=prefer_pid if not is_me_side else "", prefer_boost=0.10, threshold=0.45)
                if not is_me_side and pid == "spk-me":
                    if prefer_pid:
                        return prefer_pid, prefer_name, False, sc
                if pid == "spk-unknown" and not is_me_side and prefer_pid:
                    return prefer_pid, prefer_name, False, max(sc, 0.0)
                return pid, lbl, is_s, max(sc, 0.0)

            l_id = _id_channel(ml, not me_on_r, "L")
            r_id = _id_channel(mr, me_on_r, "R")
            talk_l = sum(e - s for s, e in iv_l) * dur_scale
            talk_r = sum(e - s for s, e in iv_r) * dur_scale
            tot_talk = max(talk_l + talk_r, 0.1)
            speakers = []
            if talk_l >= 0.4:
                speakers.append({
                    "personId": l_id[0], "label": l_id[1], "isSelf": l_id[2], "channel": "L",
                    "talkSec": round(talk_l, 1), "turnCount": int(round(len(iv_l) * dur_scale)), "talkRatio": round(talk_l / tot_talk, 3),
                    "avgSimilarity": round(l_id[3], 3), "source": "stereo-split",
                })
            if talk_r >= 0.4:
                speakers.append({
                    "personId": r_id[0], "label": r_id[1], "isSelf": r_id[2], "channel": "R",
                    "talkSec": round(talk_r, 1), "turnCount": int(round(len(iv_r) * dur_scale)), "talkRatio": round(talk_r / tot_talk, 3),
                    "avgSimilarity": round(r_id[3], 3), "source": "stereo-split",
                })
            raw_turns = []
            if need_turns:
                for s, e in iv_l:
                    raw_turns.append({"startSec": s, "endSec": e, "personId": l_id[0], "label": l_id[1], "isSelf": l_id[2], "similarity": l_id[3]})
                for s, e in iv_r:
                    raw_turns.append({"startSec": s, "endSec": e, "personId": r_id[0], "label": r_id[1], "isSelf": r_id[2], "similarity": r_id[3]})
                raw_turns.sort(key=lambda x: x["startSec"])
            turns = _align_turns_with_text(raw_turns, segments, transcript, max_turns=160 if cls["is_multiparty"] or segments else 60) if need_turns else None
            return {"assetId": aid, "status": "done", "method": "stereo-split", "durationSec": round(dur, 2), "speakers": speakers, "turns": turns}

        # ---- MODE A2: Stereo Tencent Meeting (R=local mic Me, L=all remote attendees -> cluster L!) ----
        if cls["category"] == "tencent_meeting" and len(chs) == 2 and is_orthogonal_stereo(chs[0], chs[1]):
            iv_l = extract_speech_intervals(chs[0])
            iv_r = extract_speech_intervals(chs[1])
            wr = extract_active_windows(chs[1], win_sec=2.0, hop_sec=2.0, max_wins=16)
            _, er = _embed_windows(wr)
            mr = l2_norm(er.mean(axis=0)) if er is not None and len(er) else None
            sim_r_me = float((me_mat @ mr).max()) if (mr is not None and len(me_mat)) else -1.0
            wl_check = extract_active_windows(chs[0], win_sec=2.0, hop_sec=2.0, max_wins=8)
            _, el_c = _embed_windows(wl_check)
            ml_c = l2_norm(el_c.mean(axis=0)) if el_c is not None and len(el_c) else None
            sim_l_me = float((me_mat @ ml_c).max()) if (ml_c is not None and len(me_mat)) else -1.0
            me_ch_idx = 1 if sim_r_me >= sim_l_me else 0
            rem_ch_idx = 1 - me_ch_idx
            me_sim_val = max(sim_r_me, sim_l_me, 0.0)
            iv_me = iv_r if me_ch_idx == 1 else iv_l
            talk_me = sum(e - s for s, e in iv_me)
            rem_pcm = chs[rem_ch_idx]
            rem_speech_sec = sum(e - s for s, e in (iv_l if rem_ch_idx == 0 else iv_r))

            hop = 1.0 if dur <= 300.0 else (1.5 if dur <= 1200.0 else 2.5)
            wm = extract_active_windows(rem_pcm, win_sec=1.5, hop_sec=hop, max_wins=120)
            times, em = _embed_windows(wm)
            eff_hop = max(hop, rem_speech_sec / max(len(times), 1)) if (rem_speech_sec > 0 and times) else hop
            raw_turns = []
            speakers = []
            if talk_me >= 1.0 and me_sim_val >= 0.35:
                for s, e in iv_me:
                    raw_turns.append({"startSec": round(s, 2), "endSec": round(e, 2), "personId": "spk-me", "label": self_label, "isSelf": True, "similarity": me_sim_val})
                speakers.append({"personId": "spk-me", "label": self_label, "isSelf": True, "channel": "R" if me_ch_idx == 1 else "L", "talkSec": round(talk_me, 1), "turnCount": len(iv_me), "talkRatio": 0.0, "avgSimilarity": round(me_sim_val, 3), "source": "meeting-stereo-cluster"})

            if em is not None and len(em) >= 4:
                cl_labels, cents = agglomerative_cosine_cluster(em, dist_thr=0.36, max_k=7)
                cl_info: dict[int, tuple[str, str, bool, float]] = {}
                unk_idx = 0
                for k, c in enumerate(cents):
                    pid, lbl, is_s, sc = _match_vector(c, threshold=0.48)
                    if pid == "spk-me":
                        # Remote channel cannot be Me unless echo; re-match excluding Me
                        pid, lbl, is_s, sc = "spk-unknown", "未知说话人", False, sc
                    if pid == "spk-unknown":
                        unk_idx += 1
                        lbl = f"未知参会人{unk_idx}"
                        pid = f"spk-unk-{unk_idx}"
                    cl_info[k] = (pid, lbl, is_s, sc)
                win_keys = smooth_labels([cl_info[int(lb)][0] for lb in cl_labels], 3)
                key_to_meta = {v[0]: v for v in cl_info.values()}
                spk_sec: dict[str, float] = defaultdict(float)
                spk_turns: dict[str, int] = defaultdict(int)
                rem_turns = []
                for idx, (s, e) in enumerate(times):
                    pk = win_keys[idx]
                    pid, lbl, is_s, sc = key_to_meta[pk]
                    spk_sec[pk] += eff_hop
                    if rem_turns and rem_turns[-1]["personId"] == pid and (s - rem_turns[-1]["endSec"]) <= max(eff_hop * 2.2, 6.0):
                        rem_turns[-1]["endSec"] = round(e, 2)
                    else:
                        spk_turns[pk] += 1
                        rem_turns.append({"startSec": round(s, 2), "endSec": round(e, 2), "personId": pid, "label": lbl, "isSelf": is_s, "similarity": sc})
                raw_turns.extend(rem_turns)
                for pk, sec in sorted(spk_sec.items(), key=lambda kv: -kv[1]):
                    pid, lbl, is_s, sc = key_to_meta[pk]
                    speakers.append({"personId": pid, "label": lbl, "isSelf": is_s, "channel": "L" if rem_ch_idx == 0 else "R", "talkSec": round(sec, 1), "turnCount": spk_turns[pk], "talkRatio": 0.0, "avgSimilarity": round(sc, 3), "source": "meeting-stereo-cluster"})
            elif em is not None and len(em) >= 1:
                c = l2_norm(em.mean(axis=0))
                pid, lbl, is_s, sc = _match_vector(c, threshold=0.48)
                speakers.append({"personId": pid, "label": lbl, "isSelf": is_s, "channel": "L" if rem_ch_idx == 0 else "R", "talkSec": round(rem_speech_sec or len(em) * eff_hop, 1), "turnCount": 1, "talkRatio": 0.0, "avgSimilarity": round(sc, 3), "source": "meeting-stereo-cluster"})

            tot_t = max(sum(sp["talkSec"] for sp in speakers), 0.1)
            for sp in speakers:
                sp["talkRatio"] = round(sp["talkSec"] / tot_t, 3)
            speakers.sort(key=lambda sp: -sp["talkSec"])
            raw_turns.sort(key=lambda x: x["startSec"])
            turns = _align_turns_with_text(raw_turns, segments, transcript, max_turns=160)
            return {"assetId": aid, "status": "done", "method": "meeting-stereo-cluster", "durationSec": round(dur, 2), "speakers": speakers, "turns": turns}

        # Mix stereo to mono for mono / meeting pipelines
        pcm = chs[0] if len(chs) == 1 else (0.5 * (chs[0] + chs[1]))

        # ---- MODE B: Multi-party / Unnamed Meeting Clustering + Open-Set Voiceprint Recognition ----
        if cls["is_multiparty"]:
            hop = 0.75 if dur <= 300.0 else (1.5 if dur <= 1200.0 else 2.5)
            total_speech_sec = sum(e - s for s, e in extract_speech_intervals(pcm))
            wm = extract_active_windows(pcm, win_sec=1.5, hop_sec=hop, max_wins=120)
            times, em = _embed_windows(wm)
            if em is None or len(em) == 0:
                return {"assetId": aid, "status": "skipped", "method": "no-speech", "durationSec": round(dur, 2), "speakers": []}
            eff_hop = max(hop, total_speech_sec / max(len(times), 1)) if total_speech_sec > 0 else hop
            if len(em) < 4:
                c = l2_norm(em.mean(axis=0))
                pid, lbl, is_s, sc = _match_vector(c, threshold=0.48)
                sp = [{"personId": pid, "label": lbl, "isSelf": is_s, "channel": "mono", "talkSec": round(len(em) * eff_hop, 1), "turnCount": 1, "talkRatio": 1.0, "avgSimilarity": round(sc, 3), "source": "multiparty-cluster"}]
                return {"assetId": aid, "status": "done", "method": "multiparty-cluster", "durationSec": round(dur, 2), "speakers": sp}

            cl_labels, cents = agglomerative_cosine_cluster(em, dist_thr=0.36, max_k=8)
            cl_info: dict[int, tuple[str, str, bool, float]] = {}
            unk_idx = 0
            used_pids: dict[str, int] = {}
            for k, c in enumerate(cents):
                pid, lbl, is_s, sc = _match_vector(c, threshold=0.48)
                if pid == "spk-unknown":
                    unk_idx += 1
                    lbl = f"未知说话人{unk_idx}"
                    pid = f"spk-unk-{unk_idx}"
                else:
                    used_pids[pid] = used_pids.get(pid, 0) + 1
                cl_info[k] = (pid, lbl, is_s, sc)

            win_keys = [cl_info[int(lb)][0] for lb in cl_labels]
            win_keys = smooth_labels(win_keys, 3)
            key_to_meta = {v[0]: v for v in cl_info.values()}
            # Aggregate per speaker & build turns
            spk_sec: dict[str, float] = defaultdict(float)
            spk_turns: dict[str, int] = defaultdict(int)
            raw_turns = []
            for idx, (s, e) in enumerate(times):
                pk = win_keys[idx]
                pid, lbl, is_s, sc = key_to_meta[pk]
                spk_sec[pk] += eff_hop
                if raw_turns and raw_turns[-1]["personId"] == pid and (s - raw_turns[-1]["endSec"]) <= max(eff_hop * 2.2, 6.0):
                    raw_turns[-1]["endSec"] = round(e, 2)
                else:
                    spk_turns[pk] += 1
                    raw_turns.append({"startSec": round(s, 2), "endSec": round(e, 2), "personId": pid, "label": lbl, "isSelf": is_s, "similarity": sc})
            tot_t = max(sum(spk_sec.values()), 0.1)
            speakers = []
            for pk, sec in sorted(spk_sec.items(), key=lambda kv: -kv[1]):
                pid, lbl, is_s, sc = key_to_meta[pk]
                speakers.append({
                    "personId": pid, "label": lbl, "isSelf": is_s, "channel": "mono",
                    "talkSec": round(sec, 1), "turnCount": spk_turns[pk], "talkRatio": round(sec / tot_t, 3),
                    "avgSimilarity": round(sc, 3), "source": "multiparty-cluster",
                })
            turns = _align_turns_with_text(raw_turns, segments, transcript, max_turns=160)
            return {"assetId": aid, "status": "done", "method": "multiparty-cluster", "durationSec": round(dur, 2), "speakers": speakers, "turns": turns}

        # ---- MODE C: Mono 1-on-1 Telephone Call ----
        hop = 1.5 if dec_dur <= 24.0 else max(1.5, dec_dur / 12.0)
        wm = extract_active_windows(pcm, win_sec=1.5, hop_sec=hop, max_wins=12)
        times, em = _embed_windows(wm)
        if em is None or len(em) == 0:
            # Very short or silent call: assign filename prior with 0 talk_sec
            sp = []
            if prefer_pid:
                sp.append({"personId": prefer_pid, "label": prefer_name, "isSelf": False, "channel": "mono", "talkSec": round(dur, 1), "turnCount": 1, "talkRatio": 1.0, "avgSimilarity": 0.0, "source": "filename-prior"})
            return {"assetId": aid, "status": "done", "method": "filename-prior", "durationSec": round(dur, 2), "speakers": sp}

        # Score every window against Me vs Contact (if enrolled), else k=2 separation
        other_vecs = _DIARIZE_LIB["by_person"].get(prefer_pid, []) if prefer_pid else []
        if len(me_mat) > 0 and len(other_vecs) > 0:
            oth_mat = np.stack(other_vecs, axis=0)
            s_me = (em @ me_mat.T).max(axis=1)
            s_oth = (em @ oth_mat.T).max(axis=1)
            win_is_me = s_me >= s_oth
            win_sim = np.where(win_is_me, s_me, s_oth)
            other_pid, other_lbl = prefer_pid, prefer_name
        elif len(em) >= 5 and len(me_mat) > 0:
            labels, cents, sep = cos_kmeans2(em)
            s0 = float((me_mat @ cents[0]).max())
            s1 = float((me_mat @ cents[1]).max())
            me_k = 0 if s0 >= s1 else 1
            oth_k = 1 - me_k
            win_is_me = (labels == me_k) if max(s0, s1) >= 0.32 else np.zeros(len(em), dtype=bool)
            if prefer_pid:
                other_pid, other_lbl, oth_sc = prefer_pid, prefer_name, float(np.dot(cents[oth_k], cents[oth_k]))
            else:
                other_pid, other_lbl, _, oth_sc = _match_vector(cents[oth_k], threshold=0.50)
            win_sim = np.where(win_is_me, max(s0, s1), oth_sc)
        else:
            s_me = (em @ me_mat.T).max(axis=1) if len(me_mat) else np.zeros(len(em))
            win_is_me = s_me >= 0.45
            other_pid = prefer_pid or "spk-unknown"
            other_lbl = prefer_name or "未知说话人"
            win_sim = np.where(win_is_me, s_me, 0.5)

        win_keys = ["spk-me" if m else other_pid for m in win_is_me]
        win_keys = smooth_labels(win_keys, 3)
        me_sec = sum(hop for k in win_keys if k == "spk-me") * dur_scale
        oth_sec = sum(hop for k in win_keys if k != "spk-me") * dur_scale
        tot_t = max(me_sec + oth_sec, 0.1)
        me_sims = [float(win_sim[i]) for i, k in enumerate(win_keys) if k == "spk-me"]
        oth_sims = [float(win_sim[i]) for i, k in enumerate(win_keys) if k != "spk-me"]

        raw_turns = []
        me_turns = 0
        oth_turns = 0
        for idx, (s, e) in enumerate(times):
            pk = win_keys[idx]
            is_s = pk == "spk-me"
            lbl = self_label if is_s else other_lbl
            sim = float(win_sim[idx])
            if raw_turns and raw_turns[-1]["personId"] == pk and (s - raw_turns[-1]["endSec"]) <= hop * 2.2:
                raw_turns[-1]["endSec"] = round(e, 2)
            else:
                if is_s:
                    me_turns += 1
                else:
                    oth_turns += 1
                raw_turns.append({"startSec": round(s, 2), "endSec": round(e, 2), "personId": pk, "label": lbl, "isSelf": is_s, "similarity": sim})

        speakers = []
        if me_sec >= 0.4:
            speakers.append({
                "personId": "spk-me", "label": self_label, "isSelf": True, "channel": "mono",
                "talkSec": round(me_sec, 1), "turnCount": me_turns, "talkRatio": round(me_sec / tot_t, 3),
                "avgSimilarity": round(float(np.mean(me_sims)) if me_sims else 0.0, 3), "source": "mono-diarize",
            })
        if oth_sec >= 0.4 or not speakers:
            speakers.append({
                "personId": other_pid, "label": other_lbl, "isSelf": False, "channel": "mono",
                "talkSec": round(oth_sec, 1), "turnCount": max(oth_turns, 1), "talkRatio": round(oth_sec / tot_t, 3),
                "avgSimilarity": round(float(np.mean(oth_sims)) if oth_sims else 0.0, 3), "source": "mono-diarize",
            })
        turns = _align_turns_with_text(raw_turns, segments, transcript, max_turns=60) if need_turns else None
        return {"assetId": aid, "status": "done", "method": "mono-diarize", "durationSec": round(dur, 2), "speakers": speakers, "turns": turns}
    except Exception as e:
        return {"assetId": aid, "status": "error", "method": "error", "speakers": [], "error": str(e)[:120]}


# ---------- Orchestrator: Stage 1 (Enroll) ----------
def run_enroll(args: argparse.Namespace) -> None:
    t0 = time.time()
    catalog = json.loads(Path(args.catalog).read_text(encoding="utf-8-sig"))
    token = Path(args.token_file).read_text(encoding="utf-8").strip()
    print(f"[enroll] loaded catalog={len(catalog)} assets, workers={args.workers}", flush=True)

    # Group contacts cleanly: merge phone-name pairs into canonical key
    # Step 0: Build phone -> name map from MIUI labeled calls (Name(Phone))
    phone_to_name: dict[str, str] = {}
    name_phones: dict[str, set[str]] = defaultdict(set)
    name_aliases: dict[str, set[str]] = defaultdict(set)
    wx_by_key: dict[str, list[dict[str, Any]]] = defaultdict(list)
    phone_by_key: dict[str, list[dict[str, Any]]] = defaultdict(list)

    for a in catalog:
        cls = classify_asset_filename(a["filename"])
        if cls["contact_name"] and cls["phone"]:
            phone_to_name[cls["phone"]] = cls["contact_name"]
            name_phones[cls["contact_name"]].add(cls["phone"])

    for a in catalog:
        cls = classify_asset_filename(a["filename"])
        if cls["is_multiparty"]:
            continue
        name = cls["contact_name"]
        phone = cls["phone"]
        if not name and phone in phone_to_name:
            name = phone_to_name[phone]
        key = name if name else phone
        if not key:
            continue
        if phone:
            name_phones[key].add(phone)
        if cls["raw_label"] and cls["raw_label"] != key:
            name_aliases[key].add(cls["raw_label"])
        rec = dict(a)
        rec["contact_key"] = key
        if cls["category"] == "wechat_named":
            wx_by_key[key].append(rec)
        else:
            phone_by_key[key].append(rec)

    all_keys = sorted(set(wx_by_key.keys()) | set(phone_by_key.keys()))
    print(f"[enroll] canonical contacts={len(all_keys)} (wechat_contacts={len(wx_by_key)}, phone_contacts={len(phone_by_key)})", flush=True)

    # ---- Step 1A: WeChat Stereo Enrollment ----
    wx_tasks = []
    for k, rs in wx_by_key.items():
        # Pick up to 4 medium/long files (skip super tiny <60KB and gigantic >40MB for speed)
        cands = [r for r in rs if 60_000 <= int(r.get("size_bytes") or 0) <= 50_000_000]
        if not cands:
            cands = rs
        cands.sort(key=lambda r: int(r.get("size_bytes") or 0), reverse=True)
        wx_tasks.extend(cands[: args.max_per_contact])
    print(f"[enroll] Step 1A: processing {len(wx_tasks)} WeChat recordings across {args.workers} workers...", flush=True)

    wx_results = []
    with concurrent.futures.ProcessPoolExecutor(
        max_workers=args.workers,
        initializer=_init_worker,
        initargs=(args.model, args.server, token, 2),
    ) as pool:
        for idx, res in enumerate(pool.map(_enroll_wechat_task, wx_tasks), 1):
            if res.get("ok"):
                wx_results.append(res)
            if idx % 100 == 0 or idx == len(wx_tasks):
                print(f"[enroll][1A] {idx}/{len(wx_tasks)} ok={len(wx_results)} ({time.time()-t0:.1f}s)", flush=True)

    # Build pure WeChat Me centroid from stereo R-channel consensus across distinct contacts
    stereo_res = [r for r in wx_results if r.get("stereo") and r.get("R") and r.get("L")]
    # Pick 1 sample per contact for unbiased consensus
    by_c_r = {}
    by_c_l = {}
    for r in stereo_res:
        by_c_r.setdefault(r["contact_key"], np.array(r["R"], dtype=np.float32))
        by_c_l.setdefault(r["contact_key"], np.array(r["L"], dtype=np.float32))
    r_vecs = list(by_c_r.values())
    l_vecs = list(by_c_l.values())
    r_mean_sim = float(np.mean([cos_sim(r_vecs[i], r_vecs[j]) for i in range(min(40, len(r_vecs))) for j in range(i + 1, min(40, len(r_vecs)))])) if len(r_vecs) >= 3 else 0.0
    l_mean_sim = float(np.mean([cos_sim(l_vecs[i], l_vecs[j]) for i in range(min(40, len(l_vecs))) for j in range(i + 1, min(40, len(l_vecs)))])) if len(l_vecs) >= 3 else 0.0
    default_me_side = "R" if r_mean_sim >= l_mean_sim else "L"
    seed_vecs = r_vecs if default_me_side == "R" else l_vecs
    init_me = l2_norm(np.mean(seed_vecs, axis=0))
    # Refine Me centroid keeping only high-agreement samples (>= 0.45)
    clean_me_wx = [v for v in seed_vecs if cos_sim(v, init_me) >= 0.45] or seed_vecs
    wx_me_cen = l2_norm(np.mean(clean_me_wx, axis=0))
    print(f"[enroll][1A] WeChat Me anchor ready: side={default_me_side} (R_sim={r_mean_sim:.3f}, L_sim={l_mean_sim:.3f}), clean_samples={len(clean_me_wx)}", flush=True)

    # Dynamically separate Me vs Contact per WeChat call
    wx_contact_embs: dict[str, list[tuple[np.ndarray, float]]] = defaultdict(list)
    me_wx_all: list[tuple[np.ndarray, float]] = []
    for r in wx_results:
        k = r["contact_key"]
        if r.get("stereo"):
            v_l = np.array(r["L"], dtype=np.float32) if r.get("L") else None
            v_r = np.array(r["R"], dtype=np.float32) if r.get("R") else None
            s_l = cos_sim(v_l, wx_me_cen) if v_l is not None else -1.0
            s_r = cos_sim(v_r, wx_me_cen) if v_r is not None else -1.0
            if s_r >= s_l:
                if v_r is not None and s_r >= 0.40:
                    me_wx_all.append((v_r, float(r.get("R_sec") or 0)))
                if v_l is not None and s_l < 0.55:
                    wx_contact_embs[k].append((v_l, float(r.get("L_sec") or 0)))
            else:
                if v_l is not None and s_l >= 0.40:
                    me_wx_all.append((v_l, float(r.get("L_sec") or 0)))
                if v_r is not None and s_r < 0.55:
                    wx_contact_embs[k].append((v_r, float(r.get("R_sec") or 0)))
        else:
            if float(r.get("sep") or 0) >= 0.18:
                c0, c1 = np.array(r["c0"], dtype=np.float32), np.array(r["c1"], dtype=np.float32)
                s0, s1 = cos_sim(c0, wx_me_cen), cos_sim(c1, wx_me_cen)
                if max(s0, s1) >= 0.40:
                    oth = (c1, float(r["s1"])) if s0 >= s1 else (c0, float(r["s0"]))
                    wx_contact_embs[k].append(oth)

    if me_wx_all:
        wx_me_cen = l2_norm(np.mean([v for v, _ in me_wx_all], axis=0))
    print(f"[enroll][1A] WeChat contacts with voiceprints: {len(wx_contact_embs)}, Me WeChat clips: {len(me_wx_all)}", flush=True)

    # ---- Step 1B: Mono Telephone Enrollment ----
    phone_tasks = []
    for k, rs in phone_by_key.items():
        cands = [r for r in rs if 30_000 <= int(r.get("size_bytes") or 0) <= 25_000_000]
        if not cands:
            cands = rs
        cands.sort(key=lambda r: int(r.get("size_bytes") or 0), reverse=True)
        phone_tasks.extend(cands[: args.max_per_contact])
    print(f"[enroll] Step 1B: processing {len(phone_tasks)} telephone recordings across {args.workers} workers...", flush=True)

    phone_results = []
    with concurrent.futures.ProcessPoolExecutor(
        max_workers=args.workers,
        initializer=_init_worker,
        initargs=(args.model, args.server, token, 2),
    ) as pool:
        for idx, res in enumerate(pool.map(_enroll_phone_task, phone_tasks), 1):
            if res.get("ok"):
                phone_results.append(res)
            if idx % 200 == 0 or idx == len(phone_tasks):
                print(f"[enroll][1B] {idx}/{len(phone_tasks)} ok={len(phone_results)} ({time.time()-t0:.1f}s)", flush=True)

    # First derive telephone-domain Me centroid using high-confidence matches against wx_me_cen
    me_phone_seed = []
    for r in phone_results:
        if float(r.get("sep") or 0) < 0.16:
            continue
        for ck in ("c0", "c1"):
            if r.get(ck):
                v = np.array(r[ck], dtype=np.float32)
                if cos_sim(v, wx_me_cen) >= 0.55:
                    me_phone_seed.append(v)
    phone_me_cen = l2_norm(np.mean(me_phone_seed, axis=0)) if me_phone_seed else wx_me_cen
    print(f"[enroll][1B] Telephone Me anchor ready: seed_clips={len(me_phone_seed)}, cos(wx_me, phone_me)={cos_sim(wx_me_cen, phone_me_cen):.3f}", flush=True)

    phone_contact_embs: dict[str, list[tuple[np.ndarray, float]]] = defaultdict(list)
    me_phone_all: list[tuple[np.ndarray, float]] = []
    for r in phone_results:
        k = r["contact_key"]
        if float(r.get("sep") or 0) < 0.15:
            continue
        v0 = np.array(r["c0"], dtype=np.float32) if r.get("c0") else None
        v1 = np.array(r["c1"], dtype=np.float32) if r.get("c1") else None
        if v0 is None or v1 is None:
            continue
        s0 = max(cos_sim(v0, phone_me_cen), cos_sim(v0, wx_me_cen))
        s1 = max(cos_sim(v1, phone_me_cen), cos_sim(v1, wx_me_cen))
        if max(s0, s1) < 0.35:
            continue
        if s0 >= s1:
            me_phone_all.append((v0, float(r.get("s0") or 0)))
            if float(r.get("s1") or 0) >= 3.0:
                phone_contact_embs[k].append((v1, float(r.get("s1") or 0)))
        else:
            me_phone_all.append((v1, float(r.get("s1") or 0)))
            if float(r.get("s0") or 0) >= 3.0:
                phone_contact_embs[k].append((v0, float(r.get("s0") or 0)))
    if me_phone_all:
        phone_me_cen = l2_norm(np.mean([v for v, _ in me_phone_all], axis=0))
    print(f"[enroll][1B] Phone contacts with voiceprints: {len(phone_contact_embs)}, Me phone clips: {len(me_phone_all)}", flush=True)

    # ---- Step 1C: Aggregate Centroids + Voiceprint-Verified Entity Merging ----
    def _agg(lst: list[tuple[np.ndarray, float]]) -> tuple[np.ndarray | None, int, float, float]:
        if not lst:
            return None, 0, 0.0, 0.0
        embs = np.stack([v for v, _ in lst], axis=0)
        cen = l2_norm(embs.mean(axis=0))
        if len(lst) >= 3:
            sims = embs @ cen
            keep = [i for i, s in enumerate(sims) if float(s) >= 0.35] or list(range(len(lst)))
            cen = l2_norm(embs[keep].mean(axis=0))
            coh = float(np.mean(embs[keep] @ cen))
            return cen, len(keep), sum(lst[i][1] for i in keep), coh
        coh = float(np.mean(embs @ cen))
        return cen, len(lst), sum(s for _, s in lst), coh

    profiles: dict[str, dict[str, Any]] = {}
    for k in all_keys:
        wx_c, wx_n, wx_s, wx_coh = _agg(wx_contact_embs.get(k, []))
        ph_c, ph_n, ph_s, ph_coh = _agg(phone_contact_embs.get(k, []))
        embs_out = []
        if wx_c is not None:
            embs_out.append({"channel": "wechat", "vec": [round(float(x), 5) for x in wx_c]})
        if ph_c is not None:
            embs_out.append({"channel": "phone", "vec": [round(float(x), 5) for x in ph_c]})
        tot_n = wx_n + ph_n
        tot_s = wx_s + ph_s
        coh = max(wx_coh, ph_coh)
        profiles[k] = {
            "key": k,
            "displayName": k,
            "isSelf": False,
            "isBarePhone": k.isdigit() and len(k) >= 7,
            "aliases": sorted(name_aliases.get(k, set())),
            "phones": sorted(name_phones.get(k, set())),
            "embeddings": embs_out,
            "wx_vec": wx_c,
            "ph_vec": ph_c,
            "sampleCount": tot_n,
            "sampleDurationSec": round(tot_s, 1),
            "coherence": round(coh, 3),
            "rawCallCount": len(wx_by_key.get(k, [])) + len(phone_by_key.get(k, [])),
        }

    # Cross-channel validation accuracy on contacts that have BOTH WeChat and Phone voiceprints!
    both_keys = [k for k, p in profiles.items() if p["wx_vec"] is not None and p["ph_vec"] is not None]
    if len(both_keys) >= 5:
        top1_hits = 0
        top3_hits = 0
        same_sims = []
        for k in both_keys:
            pv = profiles[k]["ph_vec"]
            ranked = sorted([(cos_sim(pv, profiles[k2]["wx_vec"]), k2) for k2 in both_keys], reverse=True)
            same_sims.append(cos_sim(pv, profiles[k]["wx_vec"]))
            if ranked[0][1] == k:
                top1_hits += 1
            if any(x[1] == k for x in ranked[:3]):
                top3_hits += 1
        print(f"[enroll][BENCH] Cross-channel (Phone -> WeChat, N={len(both_keys)} contacts): Top-1={top1_hits}/{len(both_keys)} ({100*top1_hits/len(both_keys):.1f}%), Top-3={top3_hits}/{len(both_keys)} ({100*top3_hits/len(both_keys):.1f}%), mean_same_cos={np.mean(same_sims):.3f}", flush=True)

    # Merge bare phone numbers into named profiles if phone-channel voiceprint similarity >= 0.72!
    named_with_ph = [k for k, p in profiles.items() if not p["isBarePhone"] and p["ph_vec"] is not None and p["sampleCount"] >= 2]
    merged_bare = 0
    alias_to_key: dict[str, str] = {}
    for k in list(profiles.keys()):
        p = profiles[k]
        if p["isBarePhone"] and p["ph_vec"] is not None and named_with_ph:
            best_s, best_target = max(((cos_sim(p["ph_vec"], profiles[t]["ph_vec"]), t) for t in named_with_ph), key=lambda x: x[0])
            if best_s >= 0.72:
                tgt = profiles[best_target]
                tgt["phones"] = sorted(set(tgt["phones"]) | set(p["phones"]) | {k})
                tgt["aliases"] = sorted(set(tgt["aliases"]) | set(p["aliases"]) | {k})
                tgt["sampleCount"] += p["sampleCount"]
                tgt["sampleDurationSec"] = round(tgt["sampleDurationSec"] + p["sampleDurationSec"], 1)
                alias_to_key[k] = best_target
                del profiles[k]
                merged_bare += 1
                print(f"[enroll][MERGE] bare phone {k} -> {best_target} (cos={best_s:.3f})", flush=True)
    print(f"[enroll][MERGE] merged {merged_bare} bare phone numbers via voiceprint match", flush=True)

    # Assemble final people list (Me first)
    people_payload = [{
        "id": "spk-me",
        "displayName": args.owner_name,
        "isSelf": True,
        "roleTag": "本人",
        "aliases": ["本人", args.owner_name],
        "phones": [],
        "embeddings": [
            {"channel": "wechat", "vec": [round(float(x), 5) for x in wx_me_cen]},
            {"channel": "phone", "vec": [round(float(x), 5) for x in phone_me_cen]},
        ],
        "embeddingDim": 192,
        "sampleCount": len(me_wx_all) + len(me_phone_all),
        "sampleDurationSec": round(sum(s for _, s in me_wx_all) + sum(s for _, s in me_phone_all), 1),
        "coherence": round(cos_sim(wx_me_cen, phone_me_cen), 3),
    }]

    alias_to_pid: dict[str, str] = {"本人": "spk-me", args.owner_name: "spk-me"}
    for k, p in sorted(profiles.items(), key=lambda kv: (-kv[1]["rawCallCount"], kv[0])):
        pid = make_person_id(k)
        people_payload.append({
            "id": pid,
            "displayName": p["displayName"],
            "isSelf": False,
            "roleTag": guess_role_tag(p["displayName"], False),
            "aliases": p["aliases"][:20],
            "phones": p["phones"][:10],
            "embeddings": p["embeddings"],
            "embeddingDim": 192,
            "sampleCount": p["sampleCount"],
            "sampleDurationSec": p["sampleDurationSec"],
            "coherence": p["coherence"],
        })
        alias_to_pid[k] = pid
        for ph in p["phones"]:
            alias_to_pid[ph] = pid
        for al in p["aliases"]:
            alias_to_pid[al] = pid
    for bare, tgt in alias_to_key.items():
        if tgt in alias_to_pid:
            alias_to_pid[bare] = alias_to_pid[tgt]

    enrolled_cnt = sum(1 for p in people_payload if p["embeddings"])
    lib_out = {
        "model": "campplus_cn_common-192",
        "dim": 192,
        "createdAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "people": people_payload,
        "alias_to_pid": alias_to_pid,
    }
    Path(args.lib_out).write_text(json.dumps(lib_out, ensure_ascii=False), encoding="utf-8")
    print(f"[enroll] saved {args.lib_out}: total_people={len(people_payload)}, enrolled_voiceprints={enrolled_cnt}", flush=True)

    # Push people to NAS in chunks of 250
    for i in range(0, len(people_payload), 250):
        chunk = people_payload[i : i + 250]
        resp = _http_json(args.server, token, "/api/voiceprints/people/batch", {"items": chunk, "replaceAll": (i == 0)})
        print(f"[enroll] pushed people chunk {i}..{i+len(chunk)}: {resp}", flush=True)
    print(f"[enroll] DONE in {time.time()-t0:.1f}s!", flush=True)


# ---------- Orchestrator: Stage 2 (Diarize All) ----------
def run_diarize_all(args: argparse.Namespace) -> None:
    t0 = time.time()
    catalog = json.loads(Path(args.catalog).read_text(encoding="utf-8-sig"))
    token = Path(args.token_file).read_text(encoding="utf-8").strip()

    # Optional filter to skip already-diarized assets when resuming
    done_ids: set[str] = set()
    ckpt_path = Path(args.checkpoint) if args.checkpoint else None
    if ckpt_path and ckpt_path.exists():
        done_ids = {ln.strip() for ln in ckpt_path.read_text(encoding="utf-8").splitlines() if ln.strip()}
    todo = [a for a in catalog if a["id"] not in done_ids]
    if getattr(args, "only_multiparty", False):
        todo = [a for a in todo if classify_asset_filename(a["filename"])["category"] in ("tencent_meeting", "field_or_standard", "other")]
    # Prioritize multi-party meetings first, then smallest-to-largest 1v1 calls so giant files never stack memory!
    todo.sort(key=lambda a: (0 if classify_asset_filename(a["filename"])["is_multiparty"] else 1, int(a.get("size_bytes") or 0)))
    if args.limit > 0:
        todo = todo[: args.limit]
    print(f"[diarize-all] total={len(catalog)}, already_done={len(done_ids)}, remaining={len(todo)}, workers={args.workers}", flush=True)
    if not todo:
        resp = _http_json(args.server, token, "/api/voiceprints/recompute", {})
        print(f"[diarize-all] nothing pending, recompute={resp}", flush=True)
        return

    batch: list[dict[str, Any]] = []
    done_count = 0
    ok_count = 0
    err_count = 0
    total_dur = 0.0

    def _flush() -> None:
        nonlocal batch
        if not batch:
            return
        resp = _http_json(args.server, token, "/api/voiceprints/diarization/batch", {"items": batch}, timeout=120)
        if ckpt_path:
            with open(ckpt_path, "a", encoding="utf-8") as f:
                for it in batch:
                    f.write(it["assetId"] + "\n")
        batch = []
        return resp

    with concurrent.futures.ProcessPoolExecutor(
        max_workers=args.workers,
        initializer=_init_diarize_worker,
        initargs=(args.model, args.server, token, args.lib_in, 2),
    ) as pool:
        it_todo = iter(todo)
        inflight: set[concurrent.futures.Future] = set()
        max_inflight = max(args.workers * 4, 24)
        for _ in range(min(max_inflight, len(todo))):
            inflight.add(pool.submit(_diarize_asset_task, next(it_todo)))
        while inflight:
            done_futs, inflight = concurrent.futures.wait(inflight, return_when=concurrent.futures.FIRST_COMPLETED)
            for fut in done_futs:
                try:
                    nxt = next(it_todo)
                    inflight.add(pool.submit(_diarize_asset_task, nxt))
                except StopIteration:
                    pass
                res = fut.result()
                done_count += 1
                if res.get("status") == "done":
                    ok_count += 1
                    total_dur += float(res.get("durationSec") or 0.0)
                elif res.get("status") == "error":
                    err_count += 1
                batch.append(res)
                if len(batch) >= 100:
                    _flush()
                if done_count % 200 == 0 or done_count == len(todo):
                    dt = time.time() - t0
                    spd = total_dur / max(dt, 0.1)
                    eta = (len(todo) - done_count) / max(done_count / max(dt, 0.1), 0.01)
                    print(
                        f"[diarize-all] {done_count}/{len(todo)} ok={ok_count} err={err_count} | "
                        f"audio={total_dur/3600:.1f}h in {dt/60:.1f}m ({spd:.0f}x rt) | ETA={eta/60:.1f}m",
                        flush=True,
                    )
        _flush()

    recomp = _http_json(args.server, token, "/api/voiceprints/recompute", {})
    print(f"[diarize-all] FINISHED {done_count} assets ({total_dur/3600:.2f}h audio) in {(time.time()-t0)/60:.1f}m | recompute={recomp}", flush=True)


# ---------- Live Single-Asset Helper (for vault_gpu_worker.py) ----------
def analyze_single_local_file(
    audio_path: str,
    filename: str,
    segments: list[dict[str, Any]],
    transcript: str,
    model_path: str,
    lib_data: dict[str, Any],
) -> dict[str, Any]:
    """Run in-process speaker attribution on a local audio file right after GPU ASR."""
    global _WORKER_SESS, _WORKER_IN, _DIARIZE_LIB
    if _WORKER_SESS is None:
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 4
        opts.inter_op_num_threads = 1
        _WORKER_SESS = ort.InferenceSession(model_path, sess_options=opts, providers=["CPUExecutionProvider"])
        _WORKER_IN = _WORKER_SESS.get_inputs()[0].name
    vecs, meta, me_vecs = [], [], []
    by_person: dict[str, list[np.ndarray]] = {}
    alias_to_pid: dict[str, str] = {}
    person_names: dict[str, str] = {}
    for p in lib_data.get("people") or []:
        pid = p["id"]
        name = p["displayName"]
        is_self = bool(p.get("isSelf"))
        person_names[pid] = name
        alias_to_pid[name] = pid
        for al in p.get("aliases") or []:
            alias_to_pid[str(al)] = pid
        for ph in p.get("phones") or []:
            alias_to_pid[str(ph)] = pid
        for emb_item in p.get("embeddings") or []:
            v = l2_norm(np.array(emb_item["vec"], dtype=np.float32))
            vecs.append(v)
            meta.append((pid, name, is_self, emb_item.get("channel", "any")))
            by_person.setdefault(pid, []).append(v)
            if is_self:
                me_vecs.append(v)
    self_name = next((p["displayName"] for p in (lib_data.get("people") or []) if p.get("isSelf")), os.environ.get("RH_OWNER_NAME", "本人"))
    _DIARIZE_LIB = {
        "mat": np.stack(vecs, axis=0) if vecs else np.zeros((0, 192), dtype=np.float32),
        "meta": meta,
        "me_mat": np.stack(me_vecs, axis=0) if me_vecs else np.zeros((0, 192), dtype=np.float32),
        "by_person": by_person,
        "person_names": person_names,
        "alias_to_pid": alias_to_pid,
        "self_name": self_name,
    }
    # Monkey-free local decode using same logic via temporary raw bytes
    raw = Path(audio_path).read_bytes()
    orig_fetch = globals()["_fetch_audio"]
    globals()["_fetch_audio"] = lambda _aid: raw
    try:
        return _diarize_asset_task({
            "id": "local",
            "filename": filename,
            "size_bytes": len(raw),
            "segments": segments,
            "transcript": transcript,
        })
    finally:
        globals()["_fetch_audio"] = orig_fetch


def main() -> None:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    p1 = sub.add_parser("enroll")
    p1.add_argument("--server", required=True)
    p1.add_argument("--token-file", required=True)
    p1.add_argument("--model", required=True)
    p1.add_argument("--catalog", required=True)
    p1.add_argument("--lib-out", required=True)
    p1.add_argument("--owner-name", default=os.environ.get("RH_OWNER_NAME", "本人"))
    p1.add_argument("--max-per-contact", type=int, default=4)
    p1.add_argument("--workers", type=int, default=6)

    p2 = sub.add_parser("diarize-all")
    p2.add_argument("--server", required=True)
    p2.add_argument("--token-file", required=True)
    p2.add_argument("--model", required=True)
    p2.add_argument("--catalog", required=True)
    p2.add_argument("--lib-in", required=True)
    p2.add_argument("--checkpoint", default="")
    p2.add_argument("--limit", type=int, default=0)
    p2.add_argument("--only-multiparty", action="store_true")
    p2.add_argument("--workers", type=int, default=6)

    args = ap.parse_args()
    if args.cmd == "enroll":
        run_enroll(args)
    elif args.cmd == "diarize-all":
        run_diarize_all(args)


if __name__ == "__main__":
    main()
