#!/usr/bin/env python3
"""GPU ASR + Local LLM Transcript Polishing & Event Extraction Worker for Recording Helper Vault.

Supports:
  - primary worker: faster-whisper-large-v3-turbo (CUDA/CPU) + local Ollama Qwen polishing/extraction
  - secondary worker (--pause-on-battery): assists when primary is offline or queue backs up
  - Job types: 'transcribe_and_extract' (full ASR + polish + extract) and 'repolish' (skip ASR, polish + extract)
"""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

import requests

# Force UTF-8 stdio so Chinese filenames/transcripts never raise cp1252 charmap errors on English Windows
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        try:
            _stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass

OVERRIDE_KEYWORDS = [
    "改为", "改期", "延期", "推迟", "取消", "不再", "调整为", "最新", "重新安排", "提前到", "变更", "作废", "换成",
]
ACTION_HINTS = [
    "请", "需要", "记得", "安排", "确认", "发给我", "提交", "对齐", "联系", "跟进", "处理", "准备", "补充", "核对", "同步", "完成",
]
DUE_PATTERNS = [
    r"(今天|明天|后天|本周[一二三四五六日天]|下周[一二三四五六日天]|周[一二三四五六日天][上下中晚]午?|\d{1,2}月\d{1,2}[日号])",
]
GENERIC_EVENT_TOKENS = {
    "现场录音", "通话录音", "标准录音", "微信录音", "录音", "语音", "会议", "沟通",
    "mic", "imp", "redmi", "oppo", "iphone",
}
BAD_PEOPLE_SUBSTRINGS = {
    "开工", "施工", "人工", "完工", "做工", "返工", "用工", "停工", "分工", "员工", "工作", "工程",
    "工业", "工艺", "工具", "工序", "工期", "工地", "工资", "工位", "工单", "工时", "加工", "代工",
    "前的", "当前", "一期", "二期", "三期", "开的", "体的", "合作", "开发", "一个", "一些", "七是",
    "个人", "个是", "他去", "以就", "你先", "你去", "去总", "就总", "就是", "我的", "才开", "按老",
    "月份", "有些", "现在", "理开", "的开", "的施", "看到", "这个", "这些", "那个", "总结", "总之",
    "总是", "总计", "总体", "总额", "总监", "经理", "项目", "老师", "主任", "领导", "同事", "大家",
    "我们", "你们", "他们", "自己", "对方", "客户", "甲方", "乙方", "这边", "那边",
}
ASR_HALLUCINATION_PREFIXES = [
    r"^(?:会?议录音转写|普通话与中英混说.*?标点。?|以下是简体中文对话，?请准确标点。?)\s*[，,。:：\s]*",
]


def acquire_single_instance_lock(work_dir: Path):
    work_dir.mkdir(parents=True, exist_ok=True)
    lock_path = work_dir / "worker.lock"
    fh = open(lock_path, "a+")
    try:
        if os.name == "nt":
            import msvcrt
            fh.seek(0)
            msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fh.close()
        print(f"[worker] another instance already holds {lock_path}; exiting.", flush=True)
        sys.exit(0)
    fh.seek(0)
    fh.truncate()
    fh.write(f"{os.getpid()}\n")
    fh.flush()
    return fh


def get_free_vram_mb() -> int:
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=memory.free", "--format=csv,noheader,nounits"],
            stderr=subprocess.DEVNULL, text=True, timeout=5,
        ).strip()
        if out:
            return int(float(out.splitlines()[0].strip()))
    except Exception:
        pass
    return 0


def has_local_llm_headroom(min_vram_mb: int = 5500) -> bool:
    return get_free_vram_mb() >= min_vram_mb


def pick_llm_url(primary_url: str, fallback_url: str) -> str:
    p = (primary_url or "").strip()
    fb = (fallback_url or "").strip()
    if not p:
        return fb
    if not fb:
        return p
    # If primary is localhost Ollama and local GPU is saturated by another workload, prefer reachable LAN fallback
    if ("127.0.0.1" in p or "localhost" in p) and not has_local_llm_headroom():
        try:
            health = fb.rstrip("/").replace("/v1", "") + "/api/tags"
            r = requests.get(health, timeout=3)
            if r.status_code == 200:
                return fb
        except Exception:
            pass
    return p


def detect_gpu() -> tuple[str, int]:
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
        if out:
            line = out.splitlines()[0]
            parts = [p.strip() for p in line.split(",")]
            name = parts[0].replace("NVIDIA GeForce ", "")
            vram = int(float(parts[1])) if len(parts) > 1 else 0
            return name, vram
    except Exception:
        pass
    return "CPU", 0


def is_on_battery() -> bool:
    if os.name == "nt":
        try:
            class SYSTEM_POWER_STATUS(ctypes.Structure):
                _fields_ = [
                    ("ACLineStatus", ctypes.c_byte),
                    ("BatteryFlag", ctypes.c_byte),
                    ("BatteryLifePercent", ctypes.c_byte),
                    ("SystemStatusFlag", ctypes.c_byte),
                    ("BatteryLifeTime", ctypes.c_ulong),
                    ("BatteryFullLifeTime", ctypes.c_ulong),
                ]
            st = SYSTEM_POWER_STATUS()
            if ctypes.windll.kernel32.GetSystemPowerStatus(ctypes.byref(st)):
                return st.ACLineStatus == 0
        except Exception:
            return False
    return False


def win_to_wsl_path(p: Path) -> str:
    s = str(p.resolve())
    if len(s) >= 2 and s[1] == ":":
        drive = s[0].lower()
        rest = s[2:].replace("\\", "/")
        return f"/mnt/{drive}{rest}"
    return s.replace("\\", "/")


def pick_server(servers: list[str], token: str) -> str:
    for s in servers:
        s = s.strip().rstrip("/")
        if not s:
            continue
        try:
            r = requests.get(f"{s}/api/vault/health", timeout=4)
            if r.status_code == 200 and r.json().get("ok"):
                return s
        except Exception:
            continue
    return servers[0].strip().rstrip("/")


WHISPER_HALLUCINATION_SUBSTRINGS = (
    "优优独播剧场",
    "YoYo Television Series",
    "请不吝点赞",
    "点赞订阅",
    "感谢观看",
    "字幕由",
    "明镜与点点",
    "Amara.org",
)


def clean_asr_text(text: str) -> str:
    lines = []
    for raw_line in (text or "").splitlines():
        line = raw_line.strip()
        if any(h in line for h in WHISPER_HALLUCINATION_SUBSTRINGS):
            continue
        for pat in ASR_HALLUCINATION_PREFIXES:
            line = re.sub(pat, "", line).strip()
        if line:
            lines.append(line)
    return "\n".join(lines)


def sanitize_people(raw_people: list[Any], contact: str | None = None) -> list[str]:
    out: list[str] = []
    if contact and 2 <= len(contact) <= 6:
        out.append(contact)
    for item in raw_people or []:
        name = str(item or "").strip()
        if not name or len(name) < 2 or len(name) > 8:
            continue
        if name == "本人":
            continue
        if any(bad in name for bad in BAD_PEOPLE_SUBSTRINGS):
            continue
        if re.search(r"[0-9\s，。！？、:：()（）\[\]]", name):
            continue
        if name not in out:
            out.append(name)
        if len(out) >= 8:
            break
    if "本人" not in out:
        out.append("本人")
    return out


def transcribe_via_wsl(
    audio_path: Path,
    work_dir: Path,
    wsl_distro: str,
    model_name: str,
    progress_cb,
) -> dict[str, Any]:
    out_json = work_dir / f"asr_{audio_path.stem}_{int(time.time())}.json"
    helper_win = Path(__file__).resolve().parent / "wsl_transcribe.py"
    helper_wsl = win_to_wsl_path(helper_win)
    audio_wsl = win_to_wsl_path(audio_path)
    out_wsl = win_to_wsl_path(out_json)

    cmd = [
        "wsl", "-d", wsl_distro, "--",
        "bash", "-lc",
        f"source /opt/asr/env.sh >/dev/null 2>&1 || true; "
        f"export HF_HOME=/opt/asr/hf HUGGINGFACE_HUB_CACHE=/opt/asr/hf/hub HF_HUB_OFFLINE=1; "
        f"/opt/asr/venv/bin/python '{helper_wsl}' '{audio_wsl}' '{out_wsl}' '{model_name}'",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace")
    assert proc.stdout is not None
    last_report = 0.0
    for line in proc.stdout:
        line = line.strip()
        if line.startswith("PROGRESS:"):
            parts = line.split(":", 2)
            pct = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 20
            detail = parts[2] if len(parts) > 2 else ""
            now = time.time()
            if now - last_report >= 3.0:
                last_report = now
                progress_cb(f"GPU 转写中 ({detail})", 10 + int(pct * 0.45))
    stderr = proc.stderr.read() if proc.stderr else ""
    rc = proc.wait()
    if rc != 0 or not out_json.exists():
        raise RuntimeError(f"WSL ASR failed (rc={rc}): {stderr[-500:]}")
    data = json.loads(out_json.read_text(encoding="utf-8"))
    out_json.unlink(missing_ok=True)
    return data


def transcribe_local(audio_path: Path, model_name: str, device: str, progress_cb) -> dict[str, Any]:
    from faster_whisper import WhisperModel

    compute = "float16" if device in ("cuda", "auto") else "int8"
    dev = "cuda" if device == "auto" else device
    try:
        model = WhisperModel(model_name, device=dev, compute_type=compute)
    except Exception:
        model = WhisperModel(model_name, device="cpu", compute_type="int8")
        dev, compute = "cpu", "int8"
    t0 = time.time()
    segments_iter, info = model.transcribe(
        str(audio_path),
        language=None,
        vad_filter=True,
        beam_size=5,
        condition_on_previous_text=False,
        initial_prompt="以下是简体中文对话，请准确标点。",
    )
    segments, lines = [], []
    last_report = 0.0
    for seg in segments_iter:
        txt = seg.text.strip()
        if not txt:
            continue
        segments.append({"start": round(seg.start, 2), "end": round(seg.end, 2), "text": txt})
        lines.append(txt)
        now = time.time()
        if now - last_report >= 3.0:
            last_report = now
            pct = min(99, int((seg.end / max(info.duration or 1.0, 1.0)) * 100))
            progress_cb(f"GPU 转写中 ({seg.end:.0f}s/{info.duration:.0f}s)", 10 + int(pct * 0.45))
    return {
        "text": "\n".join(lines),
        "language": info.language or "zh",
        "durationSec": round(float(info.duration or 0.0), 2),
        "segments": segments,
        "modelInfo": f"{model_name} ({dev}/{compute})",
        "elapsedSec": round(time.time() - t0, 2),
    }


def extract_contact(filename: str) -> str | None:
    stem = Path(filename or "").stem
    for pat in [
        r"^([^(（_\-:：]{2,6})[（(]\d{5,}[)）]",
        r"^微信录音[ _]([^_\s]{2,8})_\d{6,}",
        r"^(?:通话录音|沟通|录音|访谈)[ _\-:：]+([^\s(（_\-]{2,6})",
    ]:
        m = re.search(pat, stem)
        if m:
            cand = re.sub(r"[^\u4e00-\u9fa5a-zA-Z]", "", m.group(1)).strip()
            if 2 <= len(cand) <= 6 and cand not in ("沟通", "现场录音", "标准录音", "通话录音"):
                return cand
    return None


def split_text_chunks(text: str, max_chars: int = 1600) -> list[str]:
    lines = [l.strip() for l in text.splitlines() if l.strip()]
    chunks: list[str] = []
    cur: list[str] = []
    cur_len = 0
    for line in lines:
        if len(line) > max_chars:
            if cur:
                chunks.append("\n".join(cur))
                cur, cur_len = [], 0
            for i in range(0, len(line), max_chars):
                chunks.append(line[i : i + max_chars])
            continue
        if cur_len + len(line) + 1 > max_chars and cur:
            chunks.append("\n".join(cur))
            cur, cur_len = [line], len(line)
        else:
            cur.append(line)
            cur_len += len(line) + 1
    if cur:
        chunks.append("\n".join(cur))
    return chunks


def llm_chat(
    llm_url: str,
    llm_key: str,
    llm_model: str,
    messages: list[dict[str, str]],
    *,
    json_mode: bool = False,
    temperature: float = 0.15,
    timeout: int = 180,
) -> str:
    url = llm_url.rstrip("/")
    if not url.endswith("/chat/completions"):
        url += "/chat/completions"
    headers = {"Content-Type": "application/json"}
    if llm_key:
        headers["Authorization"] = f"Bearer {llm_key}"
    payload: dict[str, Any] = {
        "model": llm_model,
        "temperature": temperature,
        "messages": messages,
    }
    if json_mode:
        payload["response_format"] = {"type": "json_object"}
    r = requests.post(url, headers=headers, json=payload, timeout=timeout)
    r.raise_for_status()
    return r.json()["choices"][0]["message"]["content"].strip()


def polish_transcript_llm(
    raw_text: str,
    filename: str,
    llm_url: str,
    llm_key: str,
    llm_model: str,
    progress_cb,
) -> tuple[str, bool]:
    cleaned = clean_asr_text(raw_text)
    if not cleaned or not llm_url:
        return cleaned, False
    chunks = split_text_chunks(cleaned, max_chars=1600)
    # For very long 2h recordings, cap LLM polishing chunks to 14 evenly-spaced or sequential chunks
    # (14 * 1600 = 22,400 chars covers almost all 1-2h Chinese meetings completely).
    max_chunks = 16
    if len(chunks) > max_chunks:
        head = chunks[:10]
        tail = chunks[-(max_chunks - 10):]
        target_chunks = head + tail
    else:
        target_chunks = chunks

    sys_prompt = (
        "你是专业的中文语音转写校对编辑。请把下面的语音识别初稿润色为准确、通顺、易读的中文记录：\n"
        "1. 结合上下文纠正明显的语音识别同音错字和专名误识（如“设计行→试运行”“最终页书→最终验收”“连条→联调”等）；\n"
        "2. 去除无意义的口癖重复（如多余的“嗯、啊、那个、就是说”），补齐准确标点并按语义合理分段；\n"
        "3. 严格忠于原意，严禁编造原文未提及的事实、人名、日期、项目或数字；\n"
        "4. 直接输出润色后的正文，不要输出任何开场白、解释或 Markdown 标题。"
    )
    polished_parts: list[str] = []
    total = len(target_chunks)
    for idx, ch in enumerate(target_chunks, 1):
        progress_cb(f"大模型原文润色中 ({idx}/{total})", 58 + int((idx / max(total, 1)) * 24))
        try:
            out = llm_chat(
                llm_url,
                llm_key,
                llm_model,
                [
                    {"role": "system", "content": sys_prompt},
                    {"role": "user", "content": f"文件名：{filename}\n\n原始转写片段（第 {idx}/{total} 段）：\n{ch}"},
                ],
                json_mode=False,
                temperature=0.1,
                timeout=180,
            )
            polished_parts.append(out if out else ch)
        except Exception as e:
            print(f"[worker] polish chunk {idx}/{total} failed: {e}", flush=True)
            polished_parts.append(ch)
    return "\n\n".join(polished_parts), True


def extract_event_and_todos_llm(
    job: dict[str, Any],
    asr: dict[str, Any],
    polished_text: str,
    llm_url: str,
    llm_key: str,
    llm_model: str,
) -> dict[str, Any] | None:
    if not llm_url:
        return None
    segs = asr.get("segments") or []
    # Sample representative timestamped anchors across beginning, middle, and end
    if len(segs) > 120:
        sample_segs = segs[:45] + segs[len(segs)//2 - 20 : len(segs)//2 + 20] + segs[-35:]
    else:
        sample_segs = segs
    anchors = "\n".join(f"[{s['start']:.0f}s] {s['text']}" for s in sample_segs[:120])

    # Condense polished text if longer than 9000 chars so it fits comfortably in local 8K-16K context
    if len(polished_text) > 9000:
        body_for_llm = (
            polished_text[:3500]
            + "\n\n...(中段节选)...\n\n"
            + polished_text[len(polished_text)//2 - 1500 : len(polished_text)//2 + 1500]
            + "\n\n...(结尾段)...\n\n"
            + polished_text[-2500:]
        )
    else:
        body_for_llm = polished_text

    active_events = job.get("activeEvents") or []
    ev_ctx = json.dumps(active_events[:15], ensure_ascii=False)
    prompt = (
        "你是私人录音事件整理助手。请根据润色后的录音正文、时间戳参考和当前活跃事件列表，严格输出合法 JSON（不要 markdown 代码块）：\n"
        '{"summary":"2-3句简明摘要，写清核心议题与结论",'
        '"event":{"eventId":"只有当本次录音明确属于某个现有活跃事件的后续沟通时才填其id，否则填空字符串",'
        '"title":"简洁具体的中文事件名(<=22字，不要写现场录音/日期文件名，提炼具体事项主题)",'
        '"project":"所属项目或业务线简短标签(可为空)",'
        '"consensus":"最新确认的结论、口径或决定(1-2句，干练书面语)",'
        '"supersedesPrevious":false,'
        '"overrideNote":"仅当明确推翻/改期/变更旧口径时填写变更点，否则空字符串",'
        '"people":["仅填录音中明确出现的真实人名或称呼如张工、林主任、王明，绝不要填普通动词名词如开工/施工/当前工"],'
        '"timeSec":0},'
        '"todos":[{"title":"精炼可执行的具体待办动作(<=40字，不要整段照抄口语)",'
        '"owner":"责任人(明确说了人名就填人名，否则填本人)",'
        '"due":"截止时间(明确提到才填，没提填空字符串)",'
        '"quote":"对应原文简短引文(<=80字)",'
        '"timeSec":0,'
        '"category":"工作或私事"}]}\n\n'
        f"录音文件：{job.get('filename')}\n"
        f"来源设备：{job.get('device')}\n"
        f"录制时间：{job.get('recordedAt')}\n"
        f"当前活跃事件列表：{ev_ctx}\n\n"
        f"润色后正文：\n{body_for_llm}\n\n"
        f"时间戳锚点参考：\n{anchors[:3000]}"
    )
    raw = llm_chat(
        llm_url,
        llm_key,
        llm_model,
        [
            {"role": "system", "content": "只输出严格合法的 JSON 对象，不附带任何解释。"},
            {"role": "user", "content": prompt},
        ],
        json_mode=True,
        temperature=0.1,
        timeout=180,
    )
    m = re.search(r"\{[\s\S]*\}", raw)
    if not m:
        return None
    parsed = json.loads(m.group(0))
    ev = parsed.get("event") or {}
    contact = extract_contact(job.get("filename") or "")
    ev["people"] = sanitize_people(ev.get("people") or [], contact=contact)
    # Guard against empty/generic title
    t = str(ev.get("title") or "").strip()
    if not t or t.startswith("现场录音") or len(t) < 2:
        ev["title"] = Path(job.get("filename") or "未命名录音").stem[:24]
    parsed["event"] = ev
    return parsed


def extract_event_and_todos_fallback(job: dict[str, Any], asr: dict[str, Any], polished_text: str) -> dict[str, Any]:
    text = polished_text or clean_asr_text(asr.get("text") or "")
    segs = asr.get("segments") or []
    filename = job.get("filename") or "录音"
    contact = extract_contact(filename)
    raw_people = []
    if contact:
        raw_people.append(contact)
    people = sanitize_people(raw_people, contact=contact)

    matched_ev_id = ""
    best_score = 0
    for ev in job.get("activeEvents") or []:
        ev_title = ev.get("title") or ""
        tokens = [
            w for w in re.findall(r"[\u4e00-\u9fa5a-zA-Z]{2,}", ev_title)
            if len(w) >= 2 and w.lower() not in GENERIC_EVENT_TOKENS
        ]
        score = sum(1 for tok in tokens if tok in text or tok in filename)
        if score > best_score and score >= 2:
            best_score = score
            matched_ev_id = ev.get("id") or ""

    supersedes = any(k in text for k in OVERRIDE_KEYWORDS)
    first_anchor = float(segs[0]["start"]) if segs else 0.0
    summary = text.replace("\n", " ").strip()[:200] or "已完成语音转写"
    title = Path(filename).stem[:24]

    todos = []
    seen = set()
    for s in segs:
        stxt = clean_asr_text(s["text"])
        if len(stxt) < 8:
            continue
        if any(h in stxt for h in ACTION_HINTS):
            due = ""
            for dp in DUE_PATTERNS:
                dm = re.search(dp, stxt)
                if dm:
                    due = dm.group(0)
                    break
            key = stxt[:24]
            if key in seen:
                continue
            seen.add(key)
            todos.append({
                "title": stxt[:60],
                "owner": contact or "本人",
                "due": due,
                "quote": f"“{stxt[:120]}”",
                "timeSec": float(s["start"]),
                "category": "工作",
            })
            if len(todos) >= 5:
                break

    return {
        "summary": summary,
        "event": {
            "eventId": matched_ev_id,
            "title": title,
            "project": "",
            "consensus": summary,
            "supersedesPrevious": bool(matched_ev_id and supersedes),
            "overrideNote": "检测到改期或口径变更关键词" if (matched_ev_id and supersedes) else "",
            "people": people,
            "timeSec": first_anchor,
        },
        "todos": todos,
    }


def process_job(args, server: str, headers: dict[str, str], worker_id: str, job: dict[str, Any]) -> None:
    jid = job["jobId"]
    jtype = job.get("jobType") or "transcribe_and_extract"
    tmp_dir = Path(args.work_dir)
    tmp_dir.mkdir(parents=True, exist_ok=True)
    ext = Path(job.get("filename") or "audio.wav").suffix or ".wav"
    local_audio = tmp_dir / f"job_{jid}_{job['assetId']}{ext}"

    def report(stage: str, pct: int) -> None:
        try:
            requests.post(
                f"{server}/api/vault/workers/jobs/{jid}/progress",
                headers=headers,
                json={"workerId": worker_id, "stage": stage, "progress": pct, "extendLeaseSeconds": 300},
                timeout=10,
            )
        except Exception:
            pass

    try:
        if jtype == "repolish" and job.get("existingTranscript"):
            raw_text = str(job.get("existingTranscript") or "")
            asr = {
                "text": raw_text,
                "language": job.get("language") or "zh",
                "durationSec": job.get("durationSec"),
                "segments": job.get("existingSegments") or [],
                "modelInfo": job.get("existingModelInfo") or args.model,
            }
            report("复用已有转写，启动大模型润色", 55)
        else:
            report("从 NAS 下载原音", 8)
            with requests.get(f"{server}{job['audioUrl']}", headers=headers, stream=True, timeout=300) as r:
                r.raise_for_status()
                with local_audio.open("wb") as f:
                    for chunk in r.iter_content(chunk_size=1024 * 1024):
                        if chunk:
                            f.write(chunk)

            report("GPU 启动语音转写", 12)
            if args.asr_backend == "wsl":
                asr = transcribe_via_wsl(local_audio, tmp_dir, args.wsl_distro, args.model, report)
            else:
                asr = transcribe_local(local_audio, args.model, args.device, report)
            raw_text = asr.get("text") or ""

        active_llm_url = pick_llm_url(args.llm_url, args.llm_fallback_url)
        # Stage 2: Transcript Polishing via local/LAN LLM
        polished_text, did_polish = polish_transcript_llm(
            raw_text,
            job.get("filename") or "",
            active_llm_url,
            args.llm_key,
            args.llm_model,
            report,
        )

        # Stage 3: Event & Todo Extraction on polished transcript
        report("大模型提炼事件与待办", 86)
        extracted = None
        if active_llm_url:
            try:
                extracted = extract_event_and_todos_llm(job, asr, polished_text, active_llm_url, args.llm_key, args.llm_model)
            except Exception as e:
                print(f"[worker] LLM extraction failed, falling back to rules: {e}", flush=True)
        if not extracted:
            extracted = extract_event_and_todos_fallback(job, asr, polished_text)

        # Stage 3b: Optional CAM++ Voiceprint Speaker Attribution (live hook for future recordings)
        vp_result = None
        vp_model = Path(__file__).resolve().parent / "models" / "campplus_cn_common.onnx"
        if jtype != "repolish" and local_audio.exists() and vp_model.exists():
            try:
                report("声纹识别与角色归属", 91)
                import voiceprint_pipeline as vpp
                vp_cache = tmp_dir / "voiceprints_export_cache.json"
                need_fetch = (not vp_cache.exists()) or ((time.time() - vp_cache.stat().st_mtime) > 1800)
                if need_fetch:
                    vr = requests.get(f"{server}/api/voiceprints/export", headers=headers, timeout=30)
                    if vr.status_code == 200:
                        vp_cache.write_text(vr.text, encoding="utf-8")
                if vp_cache.exists():
                    vp_lib = json.loads(vp_cache.read_text(encoding="utf-8"))
                    if vp_lib.get("people"):
                        vp_result = vpp.analyze_single_local_file(
                            str(local_audio), job.get("filename") or "",
                            asr.get("segments") or [], polished_text,
                            str(vp_model), vp_lib,
                        )
                        vp_result["assetId"] = job["assetId"]
                        requests.post(
                            f"{server}/api/voiceprints/diarization/batch",
                            headers=headers, json={"items": [vp_result]}, timeout=30,
                        )
                        # Enrich event people & split todo ownerRole by actual speaker at timeSec
                        real_spks = [s["label"] for s in (vp_result.get("speakers") or []) if s.get("label")]
                        if real_spks:
                            ev_obj = extracted.setdefault("event", {})
                            ev_obj["people"] = list(dict.fromkeys(real_spks + (ev_obj.get("people") or [])))[:8]
                        turns = vp_result.get("turns") or []
                        if turns:
                            for td in extracted.get("todos") or []:
                                tsec = float(td.get("timeSec") or 0)
                                match_t = next((tr for tr in turns if tr["startSec"] <= tsec <= tr["endSec"]), None)
                                if match_t:
                                    td["ownerRole"] = "me" if match_t.get("isSelf") else "other"
                                    td["ownerPersonId"] = match_t.get("personId") or ""
                                    if not match_t.get("isSelf") and match_t.get("label"):
                                        td["owner"] = match_t["label"]
            except Exception as vpe:
                print(f"[worker] voiceprint attribution skipped: {vpe}", flush=True)

        report("写回 NAS 事件库", 96)
        base_model = str(asr.get("modelInfo") or "").split(" + ")[0]
        model_info = f"{base_model} + {args.llm_model}" if did_polish else base_model
        payload = {
            "workerId": worker_id,
            "text": polished_text,
            "rawText": clean_asr_text(raw_text),
            "polished": did_polish,
            "language": asr.get("language") or "zh",
            "durationSec": asr.get("durationSec"),
            "segments": asr.get("segments") or [],
            "speakers": extracted.get("event", {}).get("people") or ["本人"],
            "summary": extracted.get("summary") or "",
            "modelInfo": model_info,
            "event": extracted.get("event") or {},
            "todos": extracted.get("todos") or [],
        }
        r = requests.post(f"{server}/api/vault/workers/jobs/{jid}/complete", headers=headers, json=payload, timeout=60)
        r.raise_for_status()
        print(
            f"[worker] job #{jid} ({jtype}) completed -> event={r.json().get('eventId')} "
            f"polished={did_polish} todos={len(payload['todos'])}",
            flush=True,
        )
    except Exception as e:
        print(f"[worker] job #{jid} failed: {e}", flush=True)
        try:
            requests.post(
                f"{server}/api/vault/workers/jobs/{jid}/fail",
                headers=headers,
                json={"workerId": worker_id, "error": str(e)[:500]},
                timeout=15,
            )
        except Exception:
            pass
    finally:
        local_audio.unlink(missing_ok=True)


def main() -> None:
    ap = argparse.ArgumentParser(description="Recording Helper Vault GPU ASR + LLM Polishing Worker")
    ap.add_argument("--server", default=os.environ.get("RH_VAULT_SERVER", "http://127.0.0.1:8792"))
    ap.add_argument("--fallback-server", default=os.environ.get("RH_VAULT_FALLBACK", ""))
    ap.add_argument("--token", default=os.environ.get("RH_VAULT_TOKEN", ""))
    ap.add_argument("--token-file", default=os.environ.get("RH_VAULT_TOKEN_FILE", ""))
    ap.add_argument("--role", choices=["primary", "secondary"], default=os.environ.get("RH_WORKER_ROLE", "primary"))
    ap.add_argument("--host-label", default=os.environ.get("RH_WORKER_HOST", socket.gethostname()))
    ap.add_argument("--asr-backend", choices=["wsl", "local"], default=os.environ.get("RH_ASR_BACKEND", "wsl"))
    ap.add_argument("--wsl-distro", default=os.environ.get("RH_WSL_DISTRO", "Ubuntu-22.04"))
    ap.add_argument("--model", default=os.environ.get("RH_ASR_MODEL", "mobiuslabsgmbh/faster-whisper-large-v3-turbo"))
    ap.add_argument("--device", default="auto")
    ap.add_argument("--work-dir", default=os.environ.get("RH_WORKER_TMP", str(Path(tempfile.gettempdir()) / "rh-worker")))
    ap.add_argument("--llm-url", default=os.environ.get("RH_LLM_URL", ""))
    ap.add_argument("--llm-fallback-url", default=os.environ.get("RH_LLM_FALLBACK_URL", ""))
    ap.add_argument("--llm-key", default=os.environ.get("RH_LLM_KEY", ""))
    ap.add_argument("--llm-model", default=os.environ.get("RH_LLM_MODEL", "qwen2.5:7b"))
    ap.add_argument("--pause-on-battery", action="store_true")
    ap.add_argument("--interval", type=int, default=8)
    ap.add_argument("--once", action="store_true", help="Process at most one job and exit")
    args = ap.parse_args()

    _lock = acquire_single_instance_lock(Path(args.work_dir))

    token = args.token.strip()
    if not token and args.token_file and Path(args.token_file).exists():
        token = Path(args.token_file).read_text(encoding="utf-8").strip()
    if not token:
        print("[worker] ERROR: missing --token or --token-file", file=sys.stderr)
        sys.exit(2)

    gpu_name, vram_mb = detect_gpu()
    worker_id = f"{args.role}@{args.host_label}"
    servers = [args.server, args.fallback_server]
    headers = {"X-Auth-Token": token}

    print(
        f"[worker] started id={worker_id} gpu={gpu_name} ({vram_mb} MiB) backend={args.asr_backend} "
        f"llm={args.llm_url or 'none'} model={args.llm_model} pause_on_battery={args.pause_on_battery}",
        flush=True,
    )

    while True:
        try:
            server = pick_server(servers, token)
            battery = is_on_battery()
            if args.pause_on_battery and battery:
                requests.post(
                    f"{server}/api/vault/workers/heartbeat",
                    headers=headers,
                    json={
                        "workerId": worker_id, "host": args.host_label, "gpuName": gpu_name,
                        "vramMb": vram_mb, "role": args.role, "status": "paused-battery", "onBattery": True,
                    },
                    timeout=8,
                )
                time.sleep(max(15, args.interval))
                continue

            r = requests.post(
                f"{server}/api/vault/workers/claim",
                headers=headers,
                json={
                    "workerId": worker_id, "host": args.host_label, "gpuName": gpu_name,
                    "vramMb": vram_mb, "role": args.role, "onBattery": battery, "leaseSeconds": 300,
                },
                timeout=15,
            )
            r.raise_for_status()
            data = r.json()
            job = data.get("job")
            if job:
                print(f"[worker] claimed job #{job['jobId']} ({job.get('jobType')}) file={job['filename']} device={job['device']}", flush=True)
                process_job(args, server, headers, worker_id, job)
                if args.once:
                    break
            else:
                if args.once:
                    print("[worker] no pending jobs; exiting (--once)", flush=True)
                    break
                time.sleep(args.interval)
        except KeyboardInterrupt:
            print("[worker] stopped by user", flush=True)
            break
        except Exception as e:
            print(f"[worker] loop error: {e}", flush=True)
            if args.once:
                sys.exit(1)
            time.sleep(max(10, args.interval))


if __name__ == "__main__":
    main()
