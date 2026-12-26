# -*- coding: utf-8 -*-
"""
轻量声纹引擎：CAM++ (3D-Speaker, 阿里开源) + silero-vad + 纯numpy双人聚类。
不依赖 wespeaker/funasr/modelscope，只需要 torch / torchaudio / silero-vad / numpy。
权重: https://modelscope.cn/models/iic/speech_campplus_sv_zh-cn_16k-common (campplus_cn_common.bin, 192维)
"""
import wave

import numpy as np
import torch
import torchaudio

from silero_vad import load_silero_vad, get_speech_timestamps
from campplus_dtdnn import CAMPPlus


def load_wav16k(path):
    """读 16k 单声道 16bit WAV（ffmpeg 转出的标准格式）→ (1, n) float32 -1..1。
    不走 torchaudio.load（2.11 起依赖 torchcodec）。"""
    with wave.open(path, 'rb') as w:
        assert w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2, \
            f'需要16k/mono/16bit wav, 实际 {w.getframerate()}/{w.getnchannels()}/{w.getsampwidth()}'
        pcm = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
    return torch.from_numpy(pcm.astype(np.float32) / 32768.0).unsqueeze(0)


def cos_kmeans2(embs, iters=25, seed=7):
    """余弦 k-means, k=2。embs: (N, D) 已L2归一化。返回 labels(N,), centroids(2,D)"""
    n = len(embs)
    sim = embs @ embs.T
    # 初始化：相似度最低的一对
    i, j = np.unravel_index(np.argmin(sim), sim.shape)
    cents = np.stack([embs[i], embs[j]])
    labels = np.zeros(n, dtype=int)
    for _ in range(iters):
        s = embs @ cents.T          # (N,2)
        new = s.argmax(axis=1)
        if (new == labels).all() and _ > 0:
            break
        labels = new
        for k in (0, 1):
            sel = labels == k
            if sel.any():
                c = embs[sel].mean(axis=0)
                cents[k] = c / (np.linalg.norm(c) + 1e-9)
    return labels, cents


class VoiceEngine:
    def __init__(self, ckpt_path, device=None):
        self.device = device or ('cuda' if torch.cuda.is_available() else 'cpu')
        self.model = CAMPPlus(feat_dim=80, embedding_size=192)
        sd = torch.load(ckpt_path, map_location='cpu', weights_only=True)
        if isinstance(sd, dict) and 'state_dict' in sd:
            sd = sd['state_dict']
        sd = { (k[6:] if k.startswith('model.') else k): v for k, v in sd.items() }
        self.model.load_state_dict(sd, strict=True)
        self.model.eval().to(self.device)
        self.vad = load_silero_vad()

    def _fbank(self, wav):
        f = torchaudio.compliance.kaldi.fbank(
            wav * (1 << 15), num_mel_bins=80, frame_length=25, frame_shift=10,
            sample_frequency=16000, dither=0.0)
        return f - f.mean(dim=0, keepdim=True)

    def embed_pcm(self, wav):
        """wav: (1, n) float32 -1..1 @16k → 归一化 192 维向量"""
        with torch.no_grad():
            feat = self._fbank(wav).unsqueeze(0).to(self.device)
            e = self.model(feat).squeeze(0).float().cpu().numpy()
        return e / (np.linalg.norm(e) + 1e-9)

    def diarize_two(self, wav_path, win=1.5, hop=0.75, max_windows=400):
        """双人分离：VAD → 滑窗声纹 → k=2 余弦聚类。
        返回 {'speakers': {label: (emb, sec)}, 'separation': 两簇心距离, 'speech_sec': 语音总时长}
        或 None（语音太少）"""
        wav = load_wav16k(wav_path)
        sr = 16000
        ts = get_speech_timestamps(wav.squeeze(0), self.vad, sampling_rate=sr)
        W, H = int(win * sr), int(hop * sr)
        wins = []
        for t in ts:
            s, e = t['start'], t['end']
            if e - s < int(0.8 * W):
                if e - s >= int(0.6 * sr):
                    wins.append((s, e))
                continue
            cur = s
            while cur + W <= e:
                wins.append((cur, cur + W))
                cur += H
        if len(wins) < 8:
            return None
        if len(wins) > max_windows:
            idx = np.linspace(0, len(wins) - 1, max_windows).astype(int)
            wins = [wins[i] for i in idx]
        embs = np.stack([self.embed_pcm(wav[:, s:e]) for s, e in wins])
        labels, cents = cos_kmeans2(embs)
        speakers = {}
        for k in (0, 1):
            sel = labels == k
            if sel.sum() < 4:
                continue
            # 去掉离簇心最远的10%窗口（重叠语音/噪声）
            sims = embs[sel] @ cents[k]
            keep = sims >= np.quantile(sims, 0.10)
            emb = embs[sel][keep].mean(axis=0)
            emb /= np.linalg.norm(emb) + 1e-9
            speakers[str(k)] = (emb, float(sel.sum()) * hop)
        speech_sec = float(sum(e - s for s, e in wins)) / sr
        separation = 1.0 - float(np.dot(cents[0], cents[1]))
        return {'speakers': speakers, 'separation': separation, 'speech_sec': speech_sec}
