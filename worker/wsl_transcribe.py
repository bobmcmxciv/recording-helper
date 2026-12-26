#!/usr/bin/env python3
"""Helper executed inside WSL (/opt/asr/venv) to run faster-whisper on CUDA."""
import json
import os
import sys
import time
from faster_whisper import WhisperModel


def run_transcribe(audio_path: str, model_name: str, device: str, compute_type: str):
    model = WhisperModel(model_name, device=device, compute_type=compute_type, local_files_only=True)
    segments_iter, info = model.transcribe(
        audio_path,
        language=None,
        vad_filter=True,
        beam_size=5,
        condition_on_previous_text=False,
        initial_prompt="以下是简体中文对话，请准确标点。",
    )
    segments = []
    lines = []
    for seg in segments_iter:
        txt = seg.text.strip()
        if not txt:
            continue
        segments.append({"start": round(seg.start, 2), "end": round(seg.end, 2), "text": txt})
        lines.append(txt)
        pct = min(99, int((seg.end / max(info.duration, 1.0)) * 100))
        print(f"PROGRESS:{pct}:{seg.end:.1f}/{info.duration:.1f}", flush=True)
    return segments, lines, info


def main() -> None:
    if len(sys.argv) < 3:
        print("usage: wsl_transcribe.py <audio_path> <out_json> [model]", file=sys.stderr)
        sys.exit(2)
    audio_path = sys.argv[1]
    out_json = sys.argv[2]
    model_name = sys.argv[3] if len(sys.argv) > 3 else os.environ.get(
        "RH_ASR_MODEL", "mobiuslabsgmbh/faster-whisper-large-v3-turbo"
    )
    t0 = time.time()
    import subprocess
    free_vram_mb = 0
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=memory.free", "--format=csv,noheader,nounits"],
            stderr=subprocess.DEVNULL, text=True, timeout=5,
        ).strip()
        if out:
            free_vram_mb = int(float(out.splitlines()[0].strip()))
    except Exception:
        free_vram_mb = 0
    dev, compute = ("cuda", "float16") if free_vram_mb >= 2600 else ("cpu", "int8")
    if dev == "cpu":
        print(f"LOW_VRAM_CPU_MODE: free_vram_mb={free_vram_mb}", file=sys.stderr, flush=True)
    try:
        segments, lines, info = run_transcribe(audio_path, model_name, dev, compute)
    except Exception as e:
        print(f"CUDA_FALLBACK_TO_CPU: {e}", file=sys.stderr, flush=True)
        dev, compute = "cpu", "int8"
        segments, lines, info = run_transcribe(audio_path, model_name, dev, compute)

    result = {
        "text": "\n".join(lines),
        "language": info.language or "zh",
        "durationSec": round(float(info.duration or 0.0), 2),
        "segments": segments,
        "modelInfo": f"{model_name} ({dev}/{compute})",
        "elapsedSec": round(time.time() - t0, 2),
    }
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump(result, f, ensure_ascii=False)
    print(f"DONE:{len(result['text'])}:{result['elapsedSec']}", flush=True)


if __name__ == "__main__":
    main()
