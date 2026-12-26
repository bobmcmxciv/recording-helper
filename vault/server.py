#!/usr/bin/env python3
"""
Recording Helper Self-Hosted Audio Vault & Event Workbench Server.

- Zero external dependencies (Python 3.10+ stdlib + sqlite3 WAL).
- Stores immutable original audio files in <RH_VAULT_DIR>/audio/YYYY/MM/.
- Supports resumable 8 MB chunked SHA-256 uploads, single-shot uploads, and bulk-tar ingestion.
- Dispatches lease-protected GPU transcription and LLM polishing jobs across primary/secondary GPU workers.
- Serves the Unified Event Workbench Web UI and optionally syncs structured events/todos with a remote mirror.
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import json
import mimetypes
import os
import re
import secrets
import shutil
import io
import sqlite3
import tarfile
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

VERSION = "2.2.17"
OWNER_NAME = (os.environ.get("RH_OWNER_NAME") or "本人").strip() or "本人"
SELF_NAMES = frozenset(filter(None, ("本人", "我", OWNER_NAME)))
DEFAULT_CHUNK_SIZE = 8 * 1024 * 1024  # 8 MB
MAX_SINGLE_UPLOAD = 2 * 1024 * 1024 * 1024  # 2 GB
SAFE_ID_RE = re.compile(r"^[a-zA-Z0-9._-]{2,120}$")
SAFE_SHA_RE = re.compile(r"^[a-fA-F0-9]{64}$")
ALLOWED_AUDIO_EXTS = {
    ".m4a", ".mp3", ".wav", ".aac", ".flac", ".ogg", ".opus",
    ".mp4", ".amr", ".wma", ".webm", ".3gp", ".caf", ".aiff",
}


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def unix_now() -> float:
    return time.time()


def safe_ext(filename: str) -> str:
    ext = Path(filename or "").suffix.lower()
    return ext if ext in ALLOWED_AUDIO_EXTS else ".m4a"


def safe_slug(text: str, fallback: str = "device") -> str:
    cleaned = re.sub(r"[^a-zA-Z0-9_-]+", "-", (text or "").strip()).strip("-")
    return cleaned[:32] or fallback


def fmt_clock(sec: float | None) -> str:
    if sec is None or sec < 0:
        return "00:00"
    s = int(sec)
    if s >= 3600:
        return f"{s // 3600}:{s // 60 % 60:02d}:{s % 60:02d}"
    return f"{s // 60:02d}:{s % 60:02d}"


class VaultDB:
    def __init__(self, vault_dir: Path):
        self.vault_dir = vault_dir
        self.audio_dir = vault_dir / "audio"
        self.uploads_dir = vault_dir / "uploads"
        self.db_dir = vault_dir / "db"
        self.secrets_dir = vault_dir / "secrets"
        for d in (self.audio_dir, self.uploads_dir, self.db_dir, self.secrets_dir):
            d.mkdir(parents=True, exist_ok=True)
        self.db_path = self.db_dir / "vault.sqlite"
        self.lock = threading.RLock()
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=30, check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute("PRAGMA busy_timeout=15000")
        return conn

    def _init_db(self) -> None:
        with self.lock:
            conn = self._connect()
            try:
                conn.executescript(
                    """
                    CREATE TABLE IF NOT EXISTS media_assets (
                        id TEXT PRIMARY KEY,
                        sha256 TEXT NOT NULL UNIQUE,
                        recording_id TEXT,
                        filename TEXT NOT NULL,
                        ext TEXT NOT NULL,
                        size_bytes INTEGER NOT NULL,
                        duration_sec REAL,
                        device TEXT NOT NULL,
                        source TEXT NOT NULL DEFAULT 'auto',
                        recorded_at TEXT,
                        rel_path TEXT NOT NULL,
                        status TEXT NOT NULL DEFAULT 'uploaded',
                        transcript TEXT DEFAULT '',
                        language TEXT DEFAULT '',
                        segments_json TEXT DEFAULT '[]',
                        speakers_json TEXT DEFAULT '[]',
                        summary TEXT DEFAULT '',
                        worker_name TEXT DEFAULT '',
                        model_info TEXT DEFAULT '',
                        error TEXT DEFAULT '',
                        created_at TEXT NOT NULL,
                        updated_at TEXT NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS upload_sessions (
                        upload_id TEXT PRIMARY KEY,
                        sha256 TEXT NOT NULL,
                        filename TEXT NOT NULL,
                        size_bytes INTEGER NOT NULL,
                        chunk_size INTEGER NOT NULL,
                        total_chunks INTEGER NOT NULL,
                        device TEXT NOT NULL,
                        source TEXT NOT NULL DEFAULT 'auto',
                        recorded_at TEXT,
                        duration_sec REAL,
                        recording_id TEXT,
                        received_chunks_json TEXT NOT NULL DEFAULT '[]',
                        created_at REAL NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS gpu_jobs (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        asset_id TEXT NOT NULL,
                        job_type TEXT NOT NULL DEFAULT 'transcribe_and_extract',
                        status TEXT NOT NULL DEFAULT 'pending',
                        stage TEXT NOT NULL DEFAULT '等待 GPU 认领',
                        progress INTEGER NOT NULL DEFAULT 0,
                        worker_id TEXT,
                        worker_host TEXT,
                        gpu_name TEXT,
                        lease_until REAL DEFAULT 0,
                        attempts INTEGER NOT NULL DEFAULT 0,
                        error TEXT DEFAULT '',
                        created_at REAL NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_gpu_jobs_status ON gpu_jobs(status, lease_until);
                    CREATE TABLE IF NOT EXISTS workers (
                        worker_id TEXT PRIMARY KEY,
                        host TEXT NOT NULL,
                        gpu_name TEXT NOT NULL,
                        vram_mb INTEGER DEFAULT 0,
                        role TEXT NOT NULL DEFAULT 'primary',
                        status TEXT NOT NULL DEFAULT 'idle',
                        on_battery INTEGER NOT NULL DEFAULT 0,
                        current_job_id INTEGER,
                        last_seen REAL NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS events (
                        id TEXT PRIMARY KEY,
                        title TEXT NOT NULL,
                        project TEXT DEFAULT '',
                        status TEXT NOT NULL DEFAULT 'active',
                        consensus TEXT DEFAULT '',
                        people_json TEXT DEFAULT '[]',
                        created_at TEXT NOT NULL,
                        updated_at TEXT NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS event_timeline (
                        id TEXT PRIMARY KEY,
                        event_id TEXT NOT NULL,
                        asset_id TEXT,
                        recording_title TEXT NOT NULL,
                        device TEXT DEFAULT '',
                        worker_name TEXT DEFAULT '',
                        tag TEXT NOT NULL DEFAULT '最新口径',
                        content TEXT NOT NULL,
                        time_sec REAL DEFAULT 0,
                        occurred_at TEXT NOT NULL,
                        superseded INTEGER NOT NULL DEFAULT 0,
                        superseded_by TEXT,
                        override_note TEXT DEFAULT '',
                        created_at TEXT NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_timeline_event ON event_timeline(event_id, occurred_at DESC);
                    CREATE TABLE IF NOT EXISTS todos (
                        id TEXT PRIMARY KEY,
                        event_id TEXT,
                        asset_id TEXT,
                        title TEXT NOT NULL,
                        owner TEXT DEFAULT '本人',
                        due TEXT DEFAULT '',
                        quote TEXT DEFAULT '',
                        time_sec REAL DEFAULT 0,
                        anchor TEXT DEFAULT '',
                        category TEXT DEFAULT '',
                        done INTEGER NOT NULL DEFAULT 0,
                        done_at TEXT,
                        source_origin TEXT NOT NULL DEFAULT 'nas',
                        created_at TEXT NOT NULL,
                        updated_at TEXT NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_todos_event ON todos(event_id);
                    CREATE TABLE IF NOT EXISTS sync_meta (
                        k TEXT PRIMARY KEY,
                        v TEXT NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS people (
                        id TEXT PRIMARY KEY,
                        display_name TEXT NOT NULL,
                        is_self INTEGER NOT NULL DEFAULT 0,
                        role_tag TEXT NOT NULL DEFAULT '联系人',
                        aliases_json TEXT NOT NULL DEFAULT '[]',
                        phones_json TEXT NOT NULL DEFAULT '[]',
                        embeddings_json TEXT NOT NULL DEFAULT '[]',
                        embedding_dim INTEGER NOT NULL DEFAULT 192,
                        sample_count INTEGER NOT NULL DEFAULT 0,
                        sample_duration_sec REAL NOT NULL DEFAULT 0,
                        coherence REAL NOT NULL DEFAULT 0,
                        total_calls INTEGER NOT NULL DEFAULT 0,
                        total_duration_sec REAL NOT NULL DEFAULT 0,
                        self_talk_sec REAL NOT NULL DEFAULT 0,
                        other_talk_sec REAL NOT NULL DEFAULT 0,
                        first_call_at TEXT DEFAULT '',
                        last_call_at TEXT DEFAULT '',
                        summary TEXT DEFAULT '',
                        updated_at TEXT NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS asset_speakers (
                        asset_id TEXT NOT NULL,
                        person_id TEXT NOT NULL,
                        speaker_label TEXT NOT NULL,
                        is_self INTEGER NOT NULL DEFAULT 0,
                        channel_hint TEXT NOT NULL DEFAULT 'mono',
                        talk_sec REAL NOT NULL DEFAULT 0,
                        turn_count INTEGER NOT NULL DEFAULT 0,
                        talk_ratio REAL NOT NULL DEFAULT 0,
                        avg_similarity REAL NOT NULL DEFAULT 0,
                        source TEXT NOT NULL DEFAULT 'diarize',
                        updated_at TEXT NOT NULL,
                        PRIMARY KEY (asset_id, person_id, speaker_label)
                    );
                    CREATE INDEX IF NOT EXISTS idx_asset_speakers_person ON asset_speakers(person_id);
                    CREATE TABLE IF NOT EXISTS asset_turns (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        asset_id TEXT NOT NULL,
                        turn_idx INTEGER NOT NULL,
                        start_sec REAL NOT NULL DEFAULT 0,
                        end_sec REAL NOT NULL DEFAULT 0,
                        person_id TEXT DEFAULT '',
                        speaker_label TEXT NOT NULL,
                        is_self INTEGER NOT NULL DEFAULT 0,
                        similarity REAL NOT NULL DEFAULT 0,
                        text TEXT NOT NULL DEFAULT ''
                    );
                    CREATE INDEX IF NOT EXISTS idx_asset_turns_asset ON asset_turns(asset_id, turn_idx);
                    """
                )
                for col_sql in [
                    "ALTER TABLE media_assets ADD COLUMN raw_transcript TEXT DEFAULT ''",
                    "ALTER TABLE media_assets ADD COLUMN polished INTEGER NOT NULL DEFAULT 0",
                    "ALTER TABLE media_assets ADD COLUMN diarize_status TEXT NOT NULL DEFAULT 'pending'",
                    "ALTER TABLE media_assets ADD COLUMN diarize_method TEXT NOT NULL DEFAULT ''",
                    "ALTER TABLE media_assets ADD COLUMN diarize_updated_at TEXT DEFAULT ''",
                    "ALTER TABLE todos ADD COLUMN owner_role TEXT NOT NULL DEFAULT ''",
                    "ALTER TABLE todos ADD COLUMN owner_person_id TEXT NOT NULL DEFAULT ''",
                ]:
                    try:
                        conn.execute(col_sql)
                    except Exception:
                        pass
                conn.commit()
            finally:
                conn.close()

    def get_meta(self, key: str, default: str = "") -> str:
        with self.lock:
            conn = self._connect()
            try:
                row = conn.execute("SELECT v FROM sync_meta WHERE k=?", (key,)).fetchone()
                return row["v"] if row else default
            finally:
                conn.close()

    def set_meta(self, key: str, value: str) -> None:
        with self.lock:
            conn = self._connect()
            try:
                conn.execute("INSERT OR REPLACE INTO sync_meta(k, v) VALUES (?, ?)", (key, value))
                conn.commit()
            finally:
                conn.close()

    def _enqueue_job_locked(self, conn: sqlite3.Connection, asset_id: str, job_type: str = "transcribe_and_extract") -> int:
        existing = conn.execute(
            "SELECT id FROM gpu_jobs WHERE asset_id=? AND status IN ('pending','claimed') ORDER BY id DESC LIMIT 1",
            (asset_id,),
        ).fetchone()
        if existing:
            return int(existing["id"])
        now = unix_now()
        cur = conn.execute(
            "INSERT INTO gpu_jobs(asset_id, job_type, status, stage, progress, created_at, updated_at) VALUES (?, ?, 'pending', '等待 GPU 认领', 0, ?, ?)",
            (asset_id, job_type, now, now),
        )
        return int(cur.lastrowid)

    def register_audio_file(
        self,
        temp_path: Path,
        sha256: str,
        filename: str,
        size_bytes: int,
        device: str,
        source: str = "auto",
        recorded_at: str | None = None,
        duration_sec: float | None = None,
        recording_id: str | None = None,
    ) -> dict[str, Any]:
        sha_low = sha256.lower()
        now_iso = utc_now()
        rec_iso = (recorded_at or now_iso).strip()
        ym = rec_iso[:7] if re.match(r"^\d{4}-\d{2}", rec_iso) else now_iso[:7]
        year, month = ym.split("-")
        ext = safe_ext(filename)
        dev_slug = safe_slug(device, "phone")
        stamp = re.sub(r"[^0-9]", "", rec_iso[:19])[:14] or datetime.now().strftime("%Y%m%d%H%M%S")
        rel_path = f"{year}/{month}/{sha_low[:12]}_{dev_slug}_{stamp}{ext}"
        dest = self.audio_dir / year / month / f"{sha_low[:12]}_{dev_slug}_{stamp}{ext}"

        with self.lock:
            conn = self._connect()
            try:
                dup = conn.execute("SELECT id, status, rel_path FROM media_assets WHERE sha256=?", (sha_low,)).fetchone()
                if dup:
                    temp_path.unlink(missing_ok=True)
                    job = conn.execute("SELECT id, status FROM gpu_jobs WHERE asset_id=? ORDER BY id DESC LIMIT 1", (dup["id"],)).fetchone()
                    return {
                        "dedup": True,
                        "assetId": dup["id"],
                        "status": dup["status"],
                        "relPath": dup["rel_path"],
                        "jobId": int(job["id"]) if job else None,
                    }
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.move(str(temp_path), str(dest))
                asset_id = f"ast-{sha_low[:16]}"
                conn.execute(
                    """
                    INSERT INTO media_assets(
                        id, sha256, recording_id, filename, ext, size_bytes, duration_sec,
                        device, source, recorded_at, rel_path, status, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'uploaded', ?, ?)
                    """,
                    (
                        asset_id, sha_low, recording_id, filename or dest.name, ext, size_bytes,
                        duration_sec, device or "unknown", source or "auto", rec_iso, rel_path,
                        now_iso, now_iso,
                    ),
                )
                job_id = self._enqueue_job_locked(conn, asset_id)
                conn.commit()
                return {
                    "dedup": False,
                    "assetId": asset_id,
                    "jobId": job_id,
                    "sha256": sha_low,
                    "relPath": rel_path,
                    "status": "uploaded",
                }
            finally:
                conn.close()

    def ingest_tar_stream(self, stream: Any, device: str, source: str = "bulk-tar") -> dict[str, Any]:
        """Stream-ingest a POSIX tar archive directly into /audio with SHA-256 dedup and batched SQLite commits."""
        audio_exts = {".wav", ".mp3", ".m4a", ".aac", ".amr", ".awb", ".ogg", ".opus", ".flac", ".3gp", ".caf", ".aiff"}
        with self.lock:
            conn = self._connect()
            try:
                known_shas = {r[0] for r in conn.execute("SELECT sha256 FROM media_assets").fetchall()}
            finally:
                conn.close()

        uploaded = 0
        dedup = 0
        skipped = 0
        total_bytes = 0
        pending_rows: list[tuple[Any, ...]] = []
        dev_slug = safe_slug(device, "phone")

        def flush_batch() -> None:
            nonlocal uploaded, dedup
            if not pending_rows:
                return
            with self.lock:
                conn = self._connect()
                try:
                    for row in pending_rows:
                        asset_id, sha_low, filename, ext, size_bytes, rec_iso, rel_path, now_iso, tmp_p, dest_p = row
                        exists = conn.execute("SELECT 1 FROM media_assets WHERE sha256=?", (sha_low,)).fetchone()
                        if exists:
                            tmp_p.unlink(missing_ok=True)
                            dedup += 1
                            continue
                        dest_p.parent.mkdir(parents=True, exist_ok=True)
                        shutil.move(str(tmp_p), str(dest_p))
                        conn.execute(
                            """
                            INSERT INTO media_assets(
                                id, sha256, recording_id, filename, ext, size_bytes, duration_sec,
                                device, source, recorded_at, rel_path, status, created_at, updated_at
                            ) VALUES (?, ?, NULL, ?, ?, ?, NULL, ?, ?, ?, ?, 'uploaded', ?, ?)
                            """,
                            (asset_id, sha_low, filename, ext, size_bytes, device, source, rec_iso, rel_path, now_iso, now_iso),
                        )
                        self._enqueue_job_locked(conn, asset_id)
                        uploaded += 1
                    conn.commit()
                finally:
                    conn.close()
            pending_rows.clear()

        try:
            with tarfile.open(fileobj=stream, mode="r|*") as tf:
                for member in tf:
                    if not member.isfile():
                        continue
                    fname = os.path.basename(member.name).strip()
                    ext = os.path.splitext(fname)[1].lower()
                    if ext not in audio_exts or member.size <= 44 or member.size == 4824:
                        skipped += 1
                        continue
                    src_f = tf.extractfile(member)
                    if src_f is None:
                        skipped += 1
                        continue
                    tmp = self.uploads_dir / f"bulk-{secrets.token_hex(8)}{ext}"
                    h = hashlib.sha256()
                    sz = 0
                    with open(tmp, "wb") as out:
                        while True:
                            buf = src_f.read(512 * 1024)
                            if not buf:
                                break
                            out.write(buf)
                            h.update(buf)
                            sz += len(buf)
                    if sz <= 44 or sz == 4824:
                        tmp.unlink(missing_ok=True)
                        skipped += 1
                        continue
                    sha_low = h.hexdigest().lower()
                    if sha_low in known_shas:
                        tmp.unlink(missing_ok=True)
                        dedup += 1
                        continue
                    known_shas.add(sha_low)
                    total_bytes += sz
                    now_iso = utc_now()
                    rec_iso = _parse_recorded_at_iso(fname, float(member.mtime or 0))
                    ym = rec_iso[:7] if re.match(r"^\d{4}-\d{2}", rec_iso) else now_iso[:7]
                    year, month = ym.split("-")
                    stamp = re.sub(r"[^0-9]", "", rec_iso[:19])[:14] or datetime.now().strftime("%Y%m%d%H%M%S")
                    rel_path = f"{year}/{month}/{sha_low[:12]}_{dev_slug}_{stamp}{ext}"
                    dest = self.audio_dir / year / month / f"{sha_low[:12]}_{dev_slug}_{stamp}{ext}"
                    asset_id = f"ast-{sha_low[:16]}"
                    pending_rows.append((asset_id, sha_low, fname[:240], ext, sz, rec_iso, rel_path, now_iso, tmp, dest))
                    if len(pending_rows) >= 50:
                        flush_batch()
            flush_batch()
        except Exception:
            for row in pending_rows:
                row[8].unlink(missing_ok=True)
            raise
        return {"ok": True, "uploaded": uploaded, "dedup": dedup, "skipped": skipped, "bytes": total_bytes}

    def init_chunked_upload(self, payload: dict[str, Any]) -> dict[str, Any]:
        sha = str(payload.get("sha256") or "").strip().lower()
        if not SAFE_SHA_RE.match(sha):
            raise ValueError("invalid sha256")
        size_bytes = int(payload.get("sizeBytes") or 0)
        if size_bytes <= 0:
            raise ValueError("invalid sizeBytes")
        filename = str(payload.get("filename") or "recording.m4a")[:240]
        device = str(payload.get("device") or "unknown")[:80]
        source = str(payload.get("source") or "auto")[:40]
        recorded_at = payload.get("recordedAt")
        duration_sec = payload.get("durationSec")
        recording_id = payload.get("recordingId")
        chunk_size = int(payload.get("chunkSize") or DEFAULT_CHUNK_SIZE)
        chunk_size = max(256 * 1024, min(chunk_size, 16 * 1024 * 1024))

        with self.lock:
            conn = self._connect()
            try:
                dup = conn.execute("SELECT id, status, rel_path FROM media_assets WHERE sha256=?", (sha,)).fetchone()
                if dup:
                    return {"dedup": True, "assetId": dup["id"], "status": dup["status"], "relPath": dup["rel_path"]}
                if size_bytes > MAX_SINGLE_UPLOAD:
                    raise ValueError("invalid sizeBytes")
                total_chunks = (size_bytes + chunk_size - 1) // chunk_size
                existing = conn.execute(
                    "SELECT * FROM upload_sessions WHERE sha256=? AND size_bytes=? AND chunk_size=? ORDER BY created_at DESC LIMIT 1",
                    (sha, size_bytes, chunk_size),
                ).fetchone()
                if existing:
                    received = json.loads(existing["received_chunks_json"])
                    return {
                        "dedup": False,
                        "uploadId": existing["upload_id"],
                        "chunkSize": existing["chunk_size"],
                        "totalChunks": existing["total_chunks"],
                        "receivedChunks": received,
                    }
                upload_id = "upl-" + secrets.token_hex(12)
                (self.uploads_dir / upload_id).mkdir(parents=True, exist_ok=True)
                conn.execute(
                    """
                    INSERT INTO upload_sessions(
                        upload_id, sha256, filename, size_bytes, chunk_size, total_chunks,
                        device, source, recorded_at, duration_sec, recording_id, received_chunks_json, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '[]', ?)
                    """,
                    (
                        upload_id, sha, filename, size_bytes, chunk_size, total_chunks,
                        device, source, recorded_at, duration_sec, recording_id, unix_now(),
                    ),
                )
                conn.commit()
                return {
                    "dedup": False,
                    "uploadId": upload_id,
                    "chunkSize": chunk_size,
                    "totalChunks": total_chunks,
                    "receivedChunks": [],
                }
            finally:
                conn.close()

    def write_chunk(self, upload_id: str, index: int, stream, length: int) -> dict[str, Any]:
        if not SAFE_ID_RE.match(upload_id):
            raise ValueError("invalid uploadId")
        with self.lock:
            conn = self._connect()
            try:
                sess = conn.execute("SELECT * FROM upload_sessions WHERE upload_id=?", (upload_id,)).fetchone()
                if not sess:
                    raise KeyError("upload session not found")
                total = int(sess["total_chunks"])
                chunk_size = int(sess["chunk_size"])
                if index < 0 or index >= total:
                    raise ValueError("chunk index out of range")
                if length <= 0 or length > chunk_size:
                    raise ValueError("chunk size out of range")
            finally:
                conn.close()

        part_dir = self.uploads_dir / upload_id
        part_dir.mkdir(parents=True, exist_ok=True)
        part_path = part_dir / f"{index:06d}.part"
        remaining = length
        with open(part_path, "wb") as out:
            while remaining > 0:
                buf = stream.read(min(256 * 1024, remaining))
                if not buf:
                    break
                out.write(buf)
                remaining -= len(buf)
        if remaining != 0:
            part_path.unlink(missing_ok=True)
            raise ValueError("incomplete chunk body")

        with self.lock:
            conn = self._connect()
            try:
                sess = conn.execute("SELECT received_chunks_json, total_chunks FROM upload_sessions WHERE upload_id=?", (upload_id,)).fetchone()
                if not sess:
                    raise KeyError("upload session not found")
                received = sorted(set(json.loads(sess["received_chunks_json"]) + [index]))
                conn.execute("UPDATE upload_sessions SET received_chunks_json=? WHERE upload_id=?", (json.dumps(received), upload_id))
                conn.commit()
                return {"ok": True, "index": index, "receivedCount": len(received), "totalChunks": sess["total_chunks"]}
            finally:
                conn.close()

    def commit_chunked_upload(self, upload_id: str) -> dict[str, Any]:
        if not SAFE_ID_RE.match(upload_id):
            raise ValueError("invalid uploadId")
        with self.lock:
            conn = self._connect()
            try:
                sess = conn.execute("SELECT * FROM upload_sessions WHERE upload_id=?", (upload_id,)).fetchone()
                if not sess:
                    raise KeyError("upload session not found")
                sess_dict = dict(sess)
            finally:
                conn.close()

        part_dir = self.uploads_dir / upload_id
        total = int(sess_dict["total_chunks"])
        for i in range(total):
            if not (part_dir / f"{i:06d}.part").exists():
                raise ValueError(f"missing chunk {i}")

        assembled = part_dir / "assembled.bin"
        h = hashlib.sha256()
        total_written = 0
        with open(assembled, "wb") as out:
            for i in range(total):
                with open(part_dir / f"{i:06d}.part", "rb") as src:
                    while True:
                        buf = src.read(512 * 1024)
                        if not buf:
                            break
                        out.write(buf)
                        h.update(buf)
                        total_written += len(buf)

        actual_sha = h.hexdigest().lower()
        if actual_sha != sess_dict["sha256"].lower():
            assembled.unlink(missing_ok=True)
            raise ValueError(f"sha256 mismatch: expected {sess_dict['sha256']}, got {actual_sha}")

        res = self.register_audio_file(
            temp_path=assembled,
            sha256=actual_sha,
            filename=sess_dict["filename"],
            size_bytes=total_written,
            device=sess_dict["device"],
            source=sess_dict["source"],
            recorded_at=sess_dict["recorded_at"],
            duration_sec=sess_dict["duration_sec"],
            recording_id=sess_dict["recording_id"],
        )
        shutil.rmtree(part_dir, ignore_errors=True)
        with self.lock:
            conn = self._connect()
            try:
                conn.execute("DELETE FROM upload_sessions WHERE upload_id=?", (upload_id,))
                conn.commit()
            finally:
                conn.close()
        return res

    def worker_heartbeat(self, payload: dict[str, Any]) -> dict[str, Any]:
        wid = str(payload.get("workerId") or "").strip()[:80]
        if not wid:
            raise ValueError("missing workerId")
        host = str(payload.get("host") or wid)[:80]
        gpu = str(payload.get("gpuName") or "CPU")[:120]
        vram = int(payload.get("vramMb") or 0)
        role = "secondary" if payload.get("role") == "secondary" else "primary"
        status = str(payload.get("status") or "idle")[:32]
        on_battery = 1 if payload.get("onBattery") else 0
        cur_job = payload.get("currentJobId")
        now = unix_now()
        with self.lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    INSERT INTO workers(worker_id, host, gpu_name, vram_mb, role, status, on_battery, current_job_id, last_seen)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(worker_id) DO UPDATE SET
                        host=excluded.host, gpu_name=excluded.gpu_name, vram_mb=excluded.vram_mb,
                        role=excluded.role, status=excluded.status, on_battery=excluded.on_battery,
                        current_job_id=excluded.current_job_id, last_seen=excluded.last_seen
                    """,
                    (wid, host, gpu, vram, role, status, on_battery, cur_job, now),
                )
                conn.commit()
            finally:
                conn.close()
        return {"ok": True, "serverTime": now}

    def claim_job(self, payload: dict[str, Any]) -> dict[str, Any]:
        wid = str(payload.get("workerId") or "").strip()[:80]
        if not wid:
            raise ValueError("missing workerId")
        host = str(payload.get("host") or wid)[:80]
        gpu = str(payload.get("gpuName") or "GPU")[:120]
        vram = int(payload.get("vramMb") or 0)
        role = "secondary" if payload.get("role") == "secondary" else "primary"
        lease_sec = max(60, min(int(payload.get("leaseSeconds") or 180), 900))
        now = unix_now()

        with self.lock:
            conn = self._connect()
            try:
                conn.execute(
                    "UPDATE gpu_jobs SET status='pending', stage='租约超时自动重新排队', worker_id=NULL, lease_until=0, updated_at=? WHERE status='claimed' AND lease_until < ?",
                    (now, now),
                )
                conn.execute(
                    """
                    INSERT INTO workers(worker_id, host, gpu_name, vram_mb, role, status, on_battery, current_job_id, last_seen)
                    VALUES (?, ?, ?, ?, ?, 'polling', ?, NULL, ?)
                    ON CONFLICT(worker_id) DO UPDATE SET
                        host=excluded.host, gpu_name=excluded.gpu_name, vram_mb=excluded.vram_mb,
                        role=excluded.role, on_battery=excluded.on_battery, last_seen=excluded.last_seen
                    """,
                    (wid, host, gpu, vram, role, 1 if payload.get("onBattery") else 0, now),
                )

                pending_rows = conn.execute(
                    "SELECT * FROM gpu_jobs WHERE status='pending' ORDER BY CASE WHEN job_type='repolish' THEN 0 ELSE 1 END, id ASC LIMIT 5"
                ).fetchall()
                if not pending_rows:
                    conn.execute("UPDATE workers SET status='idle', current_job_id=NULL WHERE worker_id=?", (wid,))
                    conn.commit()
                    return {"job": None}

                if role == "secondary":
                    primary_idle = conn.execute(
                        "SELECT worker_id FROM workers WHERE role='primary' AND last_seen > ? AND status IN ('idle','polling')",
                        (now - 60,),
                    ).fetchone()
                    oldest_wait = now - float(pending_rows[0]["created_at"])
                    if primary_idle and len(pending_rows) < 2 and oldest_wait < 45:
                        conn.execute("UPDATE workers SET status='standby', current_job_id=NULL WHERE worker_id=?", (wid,))
                        conn.commit()
                        return {"job": None, "reason": "primary_available"}

                job = pending_rows[0]
                asset = conn.execute("SELECT * FROM media_assets WHERE id=?", (job["asset_id"],)).fetchone()
                if not asset:
                    conn.execute("UPDATE gpu_jobs SET status='failed', error='asset missing', updated_at=? WHERE id=?", (now, job["id"]))
                    conn.commit()
                    return {"job": None}

                conn.execute(
                    """
                    UPDATE gpu_jobs SET status='claimed', stage='已由 GPU 节点认领', progress=5,
                        worker_id=?, worker_host=?, gpu_name=?, lease_until=?, attempts=attempts+1, updated_at=?
                    WHERE id=?
                    """,
                    (wid, host, gpu, now + lease_sec, now, job["id"]),
                )
                conn.execute(
                    "UPDATE media_assets SET status='processing', worker_name=?, updated_at=? WHERE id=?",
                    (f"{host} {gpu}", utc_now(), asset["id"]),
                )
                conn.execute(
                    "UPDATE workers SET status='busy', current_job_id=?, last_seen=? WHERE worker_id=?",
                    (job["id"], now, wid),
                )
                active_events = [
                    {
                        "id": r["id"],
                        "title": r["title"],
                        "project": r["project"],
                        "consensus": r["consensus"],
                        "people": json.loads(r["people_json"] or "[]"),
                        "updatedAt": r["updated_at"],
                    }
                    for r in conn.execute(
                        "SELECT id, title, project, consensus, people_json, updated_at FROM events WHERE status != 'closed' ORDER BY updated_at DESC LIMIT 30"
                    ).fetchall()
                ]
                conn.commit()
                return {
                    "job": {
                        "jobId": int(job["id"]),
                        "assetId": asset["id"],
                        "jobType": job["job_type"],
                        "filename": asset["filename"],
                        "sizeBytes": asset["size_bytes"],
                        "device": asset["device"],
                        "recordedAt": asset["recorded_at"],
                        "audioUrl": f"/api/vault/audio/{asset['id']}",
                        "existingTranscript": (asset["raw_transcript"] or asset["transcript"] or "") if job["job_type"] == "repolish" else "",
                        "existingSegments": json.loads(asset["segments_json"] or "[]") if job["job_type"] == "repolish" else [],
                        "durationSec": asset["duration_sec"] if job["job_type"] == "repolish" else None,
                        "language": asset["language"] if job["job_type"] == "repolish" else "",
                        "existingModelInfo": asset["model_info"] if job["job_type"] == "repolish" else "",
                        "activeEvents": active_events,
                    }
                }
            finally:
                conn.close()

    def update_job_progress(self, job_id: int, payload: dict[str, Any]) -> dict[str, Any]:
        wid = str(payload.get("workerId") or "")
        stage = str(payload.get("stage") or "处理中")[:120]
        pct = max(0, min(100, int(payload.get("progress") or 0)))
        ext = max(60, min(int(payload.get("extendLeaseSeconds") or 180), 900))
        now = unix_now()
        with self.lock:
            conn = self._connect()
            try:
                conn.execute(
                    "UPDATE gpu_jobs SET stage=?, progress=?, lease_until=?, updated_at=? WHERE id=? AND status='claimed'",
                    (stage, pct, now + ext, now, job_id),
                )
                if wid:
                    conn.execute("UPDATE workers SET last_seen=?, status='busy' WHERE worker_id=?", (now, wid))
                conn.commit()
                return {"ok": True}
            finally:
                conn.close()

    def complete_job(self, job_id: int, payload: dict[str, Any]) -> dict[str, Any]:
        now = unix_now()
        now_iso = utc_now()
        wid = str(payload.get("workerId") or "")
        text = str(payload.get("text") or "").strip()
        raw_text = str(payload.get("rawText") or "").strip()
        polished_flag = 1 if payload.get("polished") else 0
        language = str(payload.get("language") or "zh")
        duration = payload.get("durationSec")
        segments = payload.get("segments") or []
        speakers = payload.get("speakers") or []
        summary = str(payload.get("summary") or "").strip()
        model_info = str(payload.get("modelInfo") or "")[:200]
        event_in = payload.get("event") or {}
        todos_in = payload.get("todos") or []

        with self.lock:
            conn = self._connect()
            try:
                job = conn.execute("SELECT * FROM gpu_jobs WHERE id=?", (job_id,)).fetchone()
                if not job:
                    raise KeyError("job not found")
                asset = conn.execute("SELECT * FROM media_assets WHERE id=?", (job["asset_id"],)).fetchone()
                if not asset:
                    raise KeyError("asset not found")
                worker_label = f"{job['worker_host'] or wid} {job['gpu_name'] or ''}".strip()

                keep_raw = raw_text or (asset["raw_transcript"] if "raw_transcript" in asset.keys() and asset["raw_transcript"] else text)
                conn.execute(
                    """
                    UPDATE media_assets SET status='ready', transcript=?, raw_transcript=?, polished=?,
                        language=?, duration_sec=COALESCE(?, duration_sec),
                        segments_json=?, speakers_json=?, summary=?, worker_name=?, model_info=?, error='', updated_at=?
                    WHERE id=?
                    """,
                    (
                        text, keep_raw, polished_flag, language, duration, json.dumps(segments, ensure_ascii=False),
                        json.dumps(speakers, ensure_ascii=False), summary, worker_label, model_info, now_iso, asset["id"],
                    ),
                )

                ev_id = str(event_in.get("eventId") or "").strip()
                existing_ev = conn.execute("SELECT * FROM events WHERE id=?", (ev_id,)).fetchone() if ev_id else None
                ev_title = str(event_in.get("title") or "").strip() or Path(asset["filename"]).stem[:60]
                ev_project = str(event_in.get("project") or "").strip()[:60]
                ev_consensus = str(event_in.get("consensus") or summary or text[:240]).strip()
                ev_people = [str(p).strip() for p in (event_in.get("people") or []) if str(p).strip()][:20]
                if "本人" not in ev_people:
                    ev_people.append("本人")
                supersedes = bool(event_in.get("supersedesPrevious"))
                override_note = str(event_in.get("overrideNote") or "").strip()

                if existing_ev:
                    ev_id = existing_ev["id"]
                    merged_people = sorted(set(json.loads(existing_ev["people_json"] or "[]") + ev_people))
                    new_status = "changed" if supersedes else existing_ev["status"]
                    conn.execute(
                        "UPDATE events SET consensus=?, project=COALESCE(NULLIF(?, ''), project), status=?, people_json=?, updated_at=? WHERE id=?",
                        (ev_consensus, ev_project, new_status, json.dumps(merged_people, ensure_ascii=False), now_iso, ev_id),
                    )
                else:
                    ev_id = "ev-" + secrets.token_hex(6)
                    conn.execute(
                        "INSERT INTO events(id, title, project, status, consensus, people_json, created_at, updated_at) VALUES (?, ?, ?, 'active', ?, ?, ?, ?)",
                        (ev_id, ev_title, ev_project, ev_consensus, json.dumps(ev_people, ensure_ascii=False), now_iso, now_iso),
                    )

                conn.execute("DELETE FROM event_timeline WHERE asset_id=?", (asset["id"],))
                tl_id = "tl-" + secrets.token_hex(6)
                time_sec = float(event_in.get("timeSec") or 0)
                if supersedes:
                    conn.execute(
                        "UPDATE event_timeline SET superseded=1, superseded_by=?, tag='已被覆盖', override_note=? WHERE event_id=? AND superseded=0",
                        (tl_id, override_note or "已被更新录音口径覆盖", ev_id),
                    )
                else:
                    conn.execute(
                        "UPDATE event_timeline SET tag='历史进展' WHERE event_id=? AND tag='最新口径'",
                        (ev_id,),
                    )
                conn.execute(
                    """
                    INSERT INTO event_timeline(
                        id, event_id, asset_id, recording_title, device, worker_name, tag,
                        content, time_sec, occurred_at, superseded, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, '最新口径', ?, ?, ?, 0, ?)
                    """,
                    (
                        tl_id, ev_id, asset["id"], asset["filename"], asset["device"], worker_label,
                        ev_consensus, time_sec, asset["recorded_at"] or now_iso, now_iso,
                    ),
                )

                prev_done = {
                    r["title"]: (r["done"], r["done_at"])
                    for r in conn.execute("SELECT title, done, done_at FROM todos WHERE asset_id=?", (asset["id"],)).fetchall()
                }
                conn.execute("DELETE FROM todos WHERE asset_id=? AND source_origin='nas'", (asset["id"],))
                for t in todos_in[:30]:
                    t_title = str(t.get("title") or "").strip()[:300]
                    if not t_title:
                        continue
                    t_sec = float(t.get("timeSec") or 0)
                    done_val, done_at = prev_done.get(t_title, (0, None))
                    t_id = "todo-" + hashlib.sha256(f"{asset['id']}|{t_title}".encode("utf-8")).hexdigest()[:16]
                    anchor = f"{fmt_clock(t_sec)} {asset['device']}"
                    owner_str = str(t.get("owner") or "本人")[:60]
                    owner_role = str(t.get("ownerRole") or "").strip()
                    if owner_role not in ("me", "other"):
                        owner_role = "me" if owner_str in ("本人", "我", "", OWNER_NAME) else "other"
                    owner_pid = str(t.get("ownerPersonId") or "")[:64]
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO todos(
                            id, event_id, asset_id, title, owner, owner_role, owner_person_id,
                            due, quote, time_sec, anchor, category, done, done_at,
                            source_origin, created_at, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'nas', ?, ?)
                        """,
                        (
                            t_id, ev_id, asset["id"], t_title,
                            owner_str, owner_role, owner_pid,
                            str(t.get("due") or "")[:60],
                            str(t.get("quote") or "")[:300],
                            t_sec, anchor, str(t.get("category") or "")[:40],
                            done_val, done_at, now_iso, now_iso,
                        ),
                    )

                conn.execute(
                    "UPDATE gpu_jobs SET status='done', stage='事件提炼完成', progress=100, updated_at=? WHERE id=?",
                    (now, job_id),
                )
                if wid:
                    conn.execute("UPDATE workers SET status='idle', current_job_id=NULL, last_seen=? WHERE worker_id=?", (now, wid))
                conn.commit()
                return {"ok": True, "eventId": ev_id, "timelineId": tl_id}
            finally:
                conn.close()

    def fail_job(self, job_id: int, payload: dict[str, Any]) -> dict[str, Any]:
        err = str(payload.get("error") or "unknown error")[:500]
        retryable = bool(payload.get("retryable"))
        wid = str(payload.get("workerId") or "")
        now = unix_now()
        with self.lock:
            conn = self._connect()
            try:
                job = conn.execute("SELECT * FROM gpu_jobs WHERE id=?", (job_id,)).fetchone()
                if not job:
                    return {"ok": False}
                if retryable and int(job["attempts"]) < 3:
                    conn.execute(
                        "UPDATE gpu_jobs SET status='pending', stage=?, worker_id=NULL, lease_until=0, error=?, updated_at=? WHERE id=?",
                        (f"待重试（{err[:40]}）", err, now, job_id),
                    )
                else:
                    conn.execute(
                        "UPDATE gpu_jobs SET status='failed', stage='处理失败', error=?, updated_at=? WHERE id=?",
                        (err, now, job_id),
                    )
                    conn.execute("UPDATE media_assets SET status='error', error=?, updated_at=? WHERE id=?", (err, utc_now(), job["asset_id"]))
                if wid:
                    conn.execute("UPDATE workers SET status='idle', current_job_id=NULL, last_seen=? WHERE worker_id=?", (now, wid))
                conn.commit()
                return {"ok": True}
            finally:
                conn.close()

    def repolish_assets(self, asset_ids: list[str] | None = None, reset_events: bool = False) -> dict[str, Any]:
        now = unix_now()
        with self.lock:
            conn = self._connect()
            try:
                if reset_events:
                    conn.execute("DELETE FROM event_timeline")
                    conn.execute("DELETE FROM todos WHERE source_origin='nas'")
                    conn.execute("DELETE FROM events")
                if asset_ids:
                    placeholders = ",".join("?" for _ in asset_ids)
                    rows = conn.execute(
                        f"SELECT id FROM media_assets WHERE id IN ({placeholders}) AND length(COALESCE(NULLIF(raw_transcript, ''), transcript, '')) > 0 ORDER BY recorded_at ASC, created_at ASC",
                        asset_ids,
                    ).fetchall()
                else:
                    rows = conn.execute(
                        "SELECT id FROM media_assets WHERE length(COALESCE(NULLIF(raw_transcript, ''), transcript, '')) > 0 ORDER BY recorded_at ASC, created_at ASC"
                    ).fetchall()
                queued = []
                for r in rows:
                    aid = r["id"]
                    conn.execute("DELETE FROM gpu_jobs WHERE asset_id=? AND status='pending'", (aid,))
                    conn.execute(
                        "INSERT INTO gpu_jobs(asset_id, job_type, status, stage, progress, created_at, updated_at) VALUES (?, 'repolish', 'pending', '等待大模型润色与提炼', 0, ?, ?)",
                        (aid, now, now),
                    )
                    queued.append(aid)
                conn.commit()
                return {"ok": True, "queuedCount": len(queued), "assetIds": queued, "resetEvents": reset_events}
            finally:
                conn.close()

    def delete_asset(self, asset_id: str) -> dict[str, Any]:
        with self.lock:
            conn = self._connect()
            try:
                row = conn.execute("SELECT id, rel_path FROM media_assets WHERE id=?", (asset_id,)).fetchone()
                if not row:
                    raise KeyError(f"asset not found: {asset_id}")
                ev_ids = [r["event_id"] for r in conn.execute("SELECT DISTINCT event_id FROM event_timeline WHERE asset_id=?", (asset_id,)).fetchall()]
                conn.execute("DELETE FROM gpu_jobs WHERE asset_id=?", (asset_id,))
                conn.execute("DELETE FROM event_timeline WHERE asset_id=?", (asset_id,))
                conn.execute("DELETE FROM todos WHERE asset_id=?", (asset_id,))
                conn.execute("DELETE FROM asset_speakers WHERE asset_id=?", (asset_id,))
                conn.execute("DELETE FROM asset_turns WHERE asset_id=?", (asset_id,))
                conn.execute("DELETE FROM media_assets WHERE id=?", (asset_id,))
                for eid in ev_ids:
                    left = conn.execute("SELECT COUNT(*) FROM event_timeline WHERE event_id=?", (eid,)).fetchone()[0]
                    if left == 0:
                        conn.execute("DELETE FROM todos WHERE event_id=?", (eid,))
                        conn.execute("DELETE FROM events WHERE id=?", (eid,))
                conn.commit()
                if row["rel_path"]:
                    p = self.vault_dir / row["rel_path"]
                    p.unlink(missing_ok=True)
                return {"ok": True, "deleted": asset_id}
            finally:
                conn.close()

    def rerun_event(self, event_id: str) -> dict[str, Any]:
        with self.lock:
            conn = self._connect()
            try:
                rows = conn.execute("SELECT DISTINCT asset_id FROM event_timeline WHERE event_id=? AND asset_id IS NOT NULL", (event_id,)).fetchall()
                job_ids = [self._enqueue_job_locked(conn, r["asset_id"]) for r in rows]
                conn.commit()
                return {"ok": True, "enqueued": job_ids}
            finally:
                conn.close()

    def merge_events(self, source_id: str, target_id: str) -> dict[str, Any]:
        if source_id == target_id:
            raise ValueError("cannot merge event into itself")
        now_iso = utc_now()
        with self.lock:
            conn = self._connect()
            try:
                src = conn.execute("SELECT * FROM events WHERE id=?", (source_id,)).fetchone()
                dst = conn.execute("SELECT * FROM events WHERE id=?", (target_id,)).fetchone()
                if not src or not dst:
                    raise KeyError("event not found")
                people = sorted(set(json.loads(src["people_json"] or "[]") + json.loads(dst["people_json"] or "[]")))
                conn.execute("UPDATE event_timeline SET event_id=? WHERE event_id=?", (target_id, source_id))
                conn.execute("UPDATE todos SET event_id=?, updated_at=? WHERE event_id=?", (target_id, now_iso, source_id))
                conn.execute("UPDATE events SET people_json=?, updated_at=? WHERE id=?", (json.dumps(people, ensure_ascii=False), now_iso, target_id))
                conn.execute("DELETE FROM events WHERE id=?", (source_id,))
                conn.commit()
                return {"ok": True, "targetId": target_id}
            finally:
                conn.close()

    def toggle_todo(self, todo_id: str, done: bool) -> dict[str, Any]:
        now_iso = utc_now()
        with self.lock:
            conn = self._connect()
            try:
                row = conn.execute("SELECT id FROM todos WHERE id=?", (todo_id,)).fetchone()
                if not row:
                    raise KeyError("todo not found")
                conn.execute(
                    "UPDATE todos SET done=?, done_at=?, updated_at=? WHERE id=?",
                    (1 if done else 0, now_iso if done else None, now_iso, todo_id),
                )
                conn.commit()
                return {"ok": True, "id": todo_id, "done": bool(done), "updatedAt": now_iso}
            finally:
                conn.close()

    def create_todo(self, payload: dict[str, Any]) -> dict[str, Any]:
        title = str(payload.get("title") or "").strip()[:300]
        if not title:
            raise ValueError("missing title")
        now_iso = utc_now()
        tid = "todo-" + secrets.token_hex(6)
        with self.lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    INSERT INTO todos(id, event_id, asset_id, title, owner, due, quote, time_sec, anchor, category, done, source_origin, created_at, updated_at)
                    VALUES (?, ?, NULL, ?, ?, ?, '', 0, '手动添加', '', 0, 'manual', ?, ?)
                    """,
                    (tid, payload.get("eventId"), title, str(payload.get("owner") or "本人")[:60], str(payload.get("due") or "")[:60], now_iso, now_iso),
                )
                conn.commit()
                return {"ok": True, "id": tid}
            finally:
                conn.close()

    def get_asset(self, asset_id: str) -> dict[str, Any] | None:
        with self.lock:
            conn = self._connect()
            try:
                r = conn.execute("SELECT * FROM media_assets WHERE id=?", (asset_id,)).fetchone()
                return dict(r) if r else None
            finally:
                conn.close()

    def upsert_people_batch(self, items: list[dict[str, Any]], replace_all: bool = False) -> dict[str, Any]:
        now_iso = utc_now()
        upserted = 0
        with self.lock:
            conn = self._connect()
            try:
                if replace_all:
                    conn.execute("DELETE FROM people")
                for p in items or []:
                    pid = str(p.get("id") or "").strip()
                    name = str(p.get("displayName") or p.get("display_name") or "").strip()
                    if not pid or not name:
                        continue
                    aliases = p.get("aliases") if isinstance(p.get("aliases"), list) else []
                    phones = p.get("phones") if isinstance(p.get("phones"), list) else []
                    embeddings = p.get("embeddings") if isinstance(p.get("embeddings"), list) else []
                    conn.execute(
                        """
                        INSERT INTO people(
                            id, display_name, is_self, role_tag, aliases_json, phones_json,
                            embeddings_json, embedding_dim, sample_count, sample_duration_sec,
                            coherence, total_calls, total_duration_sec, self_talk_sec, other_talk_sec,
                            first_call_at, last_call_at, summary, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            display_name=excluded.display_name,
                            is_self=excluded.is_self,
                            role_tag=excluded.role_tag,
                            aliases_json=excluded.aliases_json,
                            phones_json=excluded.phones_json,
                            embeddings_json=CASE WHEN excluded.embeddings_json!='[]' THEN excluded.embeddings_json ELSE people.embeddings_json END,
                            embedding_dim=excluded.embedding_dim,
                            sample_count=excluded.sample_count,
                            sample_duration_sec=excluded.sample_duration_sec,
                            coherence=excluded.coherence,
                            total_calls=CASE WHEN excluded.total_calls>0 THEN excluded.total_calls ELSE people.total_calls END,
                            total_duration_sec=CASE WHEN excluded.total_duration_sec>0 THEN excluded.total_duration_sec ELSE people.total_duration_sec END,
                            self_talk_sec=CASE WHEN excluded.self_talk_sec>0 THEN excluded.self_talk_sec ELSE people.self_talk_sec END,
                            other_talk_sec=CASE WHEN excluded.other_talk_sec>0 THEN excluded.other_talk_sec ELSE people.other_talk_sec END,
                            first_call_at=CASE WHEN excluded.first_call_at!='' THEN excluded.first_call_at ELSE people.first_call_at END,
                            last_call_at=CASE WHEN excluded.last_call_at!='' THEN excluded.last_call_at ELSE people.last_call_at END,
                            summary=CASE WHEN excluded.summary!='' THEN excluded.summary ELSE people.summary END,
                            updated_at=excluded.updated_at
                        """,
                        (
                            pid, name[:80], 1 if p.get("isSelf") or p.get("is_self") else 0,
                            str(p.get("roleTag") or p.get("role_tag") or ("本人" if p.get("isSelf") else "联系人"))[:32],
                            json.dumps(aliases, ensure_ascii=False),
                            json.dumps(phones, ensure_ascii=False),
                            json.dumps(embeddings, ensure_ascii=False),
                            int(p.get("embeddingDim") or p.get("embedding_dim") or 192),
                            int(p.get("sampleCount") or p.get("sample_count") or 0),
                            float(p.get("sampleDurationSec") or p.get("sample_duration_sec") or 0.0),
                            float(p.get("coherence") or 0.0),
                            int(p.get("totalCalls") or p.get("total_calls") or 0),
                            float(p.get("totalDurationSec") or p.get("total_duration_sec") or 0.0),
                            float(p.get("selfTalkSec") or p.get("self_talk_sec") or 0.0),
                            float(p.get("otherTalkSec") or p.get("other_talk_sec") or 0.0),
                            str(p.get("firstCallAt") or p.get("first_call_at") or ""),
                            str(p.get("lastCallAt") or p.get("last_call_at") or ""),
                            str(p.get("summary") or "")[:600],
                            now_iso,
                        ),
                    )
                    upserted += 1
                conn.commit()
                return {"ok": True, "upserted": upserted}
            finally:
                conn.close()

    def upsert_diarization_batch(self, items: list[dict[str, Any]]) -> dict[str, Any]:
        now_iso = utc_now()
        updated = 0
        turns_saved = 0
        with self.lock:
            conn = self._connect()
            try:
                for it in items or []:
                    aid = str(it.get("assetId") or it.get("asset_id") or "").strip()
                    if not aid:
                        continue
                    status = str(it.get("status") or "done")[:24]
                    method = str(it.get("method") or "diarize")[:40]
                    dur = it.get("durationSec")
                    speakers = it.get("speakers") if isinstance(it.get("speakers"), list) else []
                    turns = it.get("turns") if isinstance(it.get("turns"), list) else None

                    conn.execute("DELETE FROM asset_speakers WHERE asset_id=?", (aid,))
                    spk_names = []
                    for sp in speakers:
                        pid = str(sp.get("personId") or sp.get("person_id") or "spk-unknown")[:64]
                        lbl = str(sp.get("label") or sp.get("speaker_label") or "未知说话人")[:80]
                        if lbl not in spk_names:
                            spk_names.append(lbl)
                        conn.execute(
                            """
                            INSERT OR REPLACE INTO asset_speakers(
                                asset_id, person_id, speaker_label, is_self, channel_hint,
                                talk_sec, turn_count, talk_ratio, avg_similarity, source, updated_at
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                aid, pid, lbl, 1 if sp.get("isSelf") or sp.get("is_self") else 0,
                                str(sp.get("channel") or sp.get("channel_hint") or "mono")[:16],
                                float(sp.get("talkSec") or sp.get("talk_sec") or 0.0),
                                int(sp.get("turnCount") or sp.get("turn_count") or 0),
                                float(sp.get("talkRatio") or sp.get("talk_ratio") or 0.0),
                                float(sp.get("avgSimilarity") or sp.get("avg_similarity") or 0.0),
                                str(sp.get("source") or method)[:32],
                                now_iso,
                            ),
                        )
                    if turns is not None:
                        conn.execute("DELETE FROM asset_turns WHERE asset_id=?", (aid,))
                        for idx, tr in enumerate(turns):
                            conn.execute(
                                """
                                INSERT INTO asset_turns(
                                    asset_id, turn_idx, start_sec, end_sec, person_id,
                                    speaker_label, is_self, similarity, text
                                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                                """,
                                (
                                    aid, idx,
                                    float(tr.get("startSec") or tr.get("start_sec") or 0.0),
                                    float(tr.get("endSec") or tr.get("end_sec") or 0.0),
                                    str(tr.get("personId") or tr.get("person_id") or "")[:64],
                                    str(tr.get("label") or tr.get("speaker_label") or "未知说话人")[:80],
                                    1 if tr.get("isSelf") or tr.get("is_self") else 0,
                                    float(tr.get("similarity") or 0.0),
                                    str(tr.get("text") or "")[:2000],
                                ),
                            )
                            turns_saved += 1
                    conn.execute(
                        """
                        UPDATE media_assets
                        SET speakers_json=CASE WHEN ?!='[]' THEN ? ELSE speakers_json END,
                            duration_sec=COALESCE(?, duration_sec),
                            diarize_status=?, diarize_method=?, diarize_updated_at=?
                        WHERE id=?
                        """,
                        (
                            json.dumps(spk_names, ensure_ascii=False),
                            json.dumps(spk_names, ensure_ascii=False),
                            dur, status, method, now_iso, aid,
                        ),
                    )
                    updated += 1
                conn.commit()
                return {"ok": True, "updated": updated, "turnsSaved": turns_saved}
            finally:
                conn.close()

    def recompute_people_stats(self) -> dict[str, Any]:
        now_iso = utc_now()
        with self.lock:
            conn = self._connect()
            try:
                # Aggregate per person from asset_speakers + media_assets
                rows = conn.execute(
                    """
                    SELECT s.person_id,
                           COUNT(DISTINCT s.asset_id) AS calls,
                           COALESCE(SUM(COALESCE(m.duration_sec, s.talk_sec)), 0) AS total_dur,
                           COALESCE(SUM(s.talk_sec), 0) AS person_talk,
                           COALESCE(MIN(NULLIF(m.recorded_at, '')), '') AS first_at,
                           COALESCE(MAX(NULLIF(m.recorded_at, '')), '') AS last_at
                    FROM asset_speakers s
                    JOIN media_assets m ON m.id = s.asset_id
                    WHERE s.person_id != '' AND s.person_id != 'spk-unknown'
                    GROUP BY s.person_id
                    """
                ).fetchall()
                # Also compute how much self spoke in each person's calls
                self_by_person = {
                    r["person_id"]: float(r["self_talk"] or 0.0)
                    for r in conn.execute(
                        """
                        SELECT s_other.person_id, COALESCE(SUM(s_me.talk_sec), 0) AS self_talk
                        FROM asset_speakers s_other
                        JOIN asset_speakers s_me ON s_me.asset_id = s_other.asset_id AND s_me.is_self = 1
                        WHERE s_other.is_self = 0 AND s_other.person_id != '' AND s_other.person_id != 'spk-unknown'
                        GROUP BY s_other.person_id
                        """
                    ).fetchall()
                }
                updated = 0
                for r in rows:
                    pid = r["person_id"]
                    is_self_row = conn.execute("SELECT is_self FROM people WHERE id=?", (pid,)).fetchone()
                    if not is_self_row:
                        continue
                    if is_self_row["is_self"]:
                        self_t = float(r["person_talk"] or 0.0)
                        other_t = max(0.0, float(r["total_dur"] or 0.0) - self_t)
                    else:
                        other_t = float(r["person_talk"] or 0.0)
                        self_t = self_by_person.get(pid, 0.0)
                    calls_n = int(r["calls"] or 0)
                    tot_d = float(r["total_dur"] or 0.0)
                    # Build concise factual channel/balance profile summary
                    ch_rows = conn.execute(
                        """
                        SELECT SUM(CASE WHEN m.filename LIKE '微信录音%' OR m.filename LIKE '微信-%' THEN 1 ELSE 0 END) AS wx,
                               SUM(CASE WHEN m.filename LIKE '腾讯会议%' THEN 1 ELSE 0 END) AS mt,
                               SUM(CASE WHEN m.filename NOT LIKE '微信录音%' AND m.filename NOT LIKE '微信-%' AND m.filename NOT LIKE '腾讯会议%' THEN 1 ELSE 0 END) AS ph
                        FROM asset_speakers s JOIN media_assets m ON m.id=s.asset_id
                        WHERE s.person_id=?
                        """,
                        (pid,),
                    ).fetchone()
                    parts = []
                    if ch_rows["ph"]:
                        parts.append(f"电话 {int(ch_rows['ph'])} 次")
                    if ch_rows["wx"]:
                        parts.append(f"微信 {int(ch_rows['wx'])} 次")
                    if ch_rows["mt"]:
                        parts.append(f"会议 {int(ch_rows['mt'])} 次")
                    avg_m = (tot_d / max(calls_n, 1)) / 60.0
                    tot_sp = max(self_t + other_t, 1.0)
                    oth_pct = round(other_t / tot_sp * 100)
                    prof = f"{'、'.join(parts)}，平均单通 {avg_m:.1f} 分钟"
                    if not is_self_row["is_self"] and (self_t + other_t) >= 30:
                        prof += f"，对方发言占比 {oth_pct}%"
                    conn.execute(
                        """
                        UPDATE people SET
                            total_calls=?, total_duration_sec=?, self_talk_sec=?, other_talk_sec=?,
                            first_call_at=CASE WHEN ?!='' THEN ? ELSE first_call_at END,
                            last_call_at=CASE WHEN ?!='' THEN ? ELSE last_call_at END,
                            summary=?, updated_at=?
                        WHERE id=?
                        """,
                        (
                            calls_n, round(tot_d, 1),
                            round(self_t, 1), round(other_t, 1),
                            r["first_at"], r["first_at"], r["last_at"], r["last_at"],
                            prof, now_iso, pid,
                        ),
                    )
                    updated += 1

                # Classify todos.owner_role (me vs other) and match owner_person_id
                people_by_name: dict[str, str] = {}
                for pr in conn.execute("SELECT id, display_name, is_self, aliases_json FROM people").fetchall():
                    if pr["is_self"]:
                        people_by_name["本人"] = pr["id"]
                        people_by_name[OWNER_NAME] = pr["id"]
                    people_by_name[pr["display_name"]] = pr["id"]
                    try:
                        for al in json.loads(pr["aliases_json"] or "[]"):
                            people_by_name[str(al)] = pr["id"]
                    except Exception:
                        pass
                todo_rows = conn.execute("SELECT id, asset_id, owner, owner_role, time_sec, title, quote FROM todos").fetchall()
                me_todos = 0
                other_todos = 0
                for td in todo_rows:
                    owner = (td["owner"] or "").strip()
                    title = (td["title"] or "").strip()
                    quote = (td["quote"] or "").strip()
                    tsec = float(td["time_sec"] or 0.0)
                    role = (td["owner_role"] or "").strip()
                    pid = people_by_name.get(owner, "")
                    other_cues = ("发给我", "给我发", "对方", "回复我", "提供给我", "由对方", "请他", "请她", "等他", "等她")
                    has_other_cue = any(c in title or c in quote for c in other_cues)
                    if has_other_cue:
                        role = "other"
                    elif td["asset_id"] and (owner in ("本人", "我", "", OWNER_NAME) or not pid):
                        # Match actual speaker turn at todo.time_sec when available
                        tr = conn.execute(
                            "SELECT person_id, speaker_label, is_self FROM asset_turns WHERE asset_id=? AND start_sec <= ? AND end_sec >= ? ORDER BY turn_idx ASC LIMIT 1",
                            (td["asset_id"], tsec, tsec),
                        ).fetchone()
                        if tr and not tr["is_self"] and tr["speaker_label"]:
                            role = "other"
                            owner = tr["speaker_label"]
                            pid = tr["person_id"] or people_by_name.get(owner, "")
                        elif tr and tr["is_self"]:
                            role = "me"
                            pid = tr["person_id"] or people_by_name.get("本人", "")
                    if role not in ("me", "other"):
                        role = "me" if owner in ("本人", "我", "", OWNER_NAME) else "other"
                    if role == "other" and not pid and td["asset_id"]:
                        sp = conn.execute(
                            "SELECT person_id, speaker_label FROM asset_speakers WHERE asset_id=? AND is_self=0 ORDER BY talk_sec DESC LIMIT 1",
                            (td["asset_id"],),
                        ).fetchone()
                        if sp:
                            pid = sp["person_id"]
                            if owner in ("本人", ""):
                                owner = sp["speaker_label"]
                    if role == "me":
                        me_todos += 1
                    else:
                        other_todos += 1
                    conn.execute(
                        "UPDATE todos SET owner=?, owner_role=?, owner_person_id=? WHERE id=?",
                        (owner or "本人", role, pid, td["id"]),
                    )
                conn.commit()
                return {"ok": True, "peopleUpdated": updated, "myTodos": me_todos, "otherTodos": other_todos}
            finally:
                conn.close()

    def get_voiceprints_export(self) -> dict[str, Any]:
        with self.lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT id, display_name, is_self, role_tag, aliases_json, phones_json, embeddings_json, embedding_dim, sample_count, sample_duration_sec, coherence FROM people WHERE embeddings_json != '[]' ORDER BY is_self DESC, total_calls DESC, sample_count DESC"
                ).fetchall()
                library: dict[str, list[list[float]]] = {}
                people_out = []
                for r in rows:
                    embs = json.loads(r["embeddings_json"] or "[]")
                    vecs = []
                    for item in embs:
                        if isinstance(item, dict) and isinstance(item.get("vec"), list):
                            vecs.append(item["vec"])
                        elif isinstance(item, list):
                            vecs.append(item)
                    if vecs:
                        library[r["display_name"]] = vecs
                    people_out.append({
                        "id": r["id"],
                        "displayName": r["display_name"],
                        "isSelf": bool(r["is_self"]),
                        "roleTag": r["role_tag"],
                        "aliases": json.loads(r["aliases_json"] or "[]"),
                        "phones": json.loads(r["phones_json"] or "[]"),
                        "embeddings": embs,
                        "sampleCount": int(r["sample_count"] or 0),
                        "sampleDurationSec": float(r["sample_duration_sec"] or 0.0),
                        "coherence": float(r["coherence"] or 0.0),
                    })
                return {
                    "model": "campplus_cn_common-192",
                    "dim": 192,
                    "count": len(people_out),
                    "library": library,
                    "people": people_out,
                }
            finally:
                conn.close()

    def get_person_detail(self, person_id: str) -> dict[str, Any] | None:
        with self.lock:
            conn = self._connect()
            try:
                p = conn.execute("SELECT * FROM people WHERE id=?", (person_id,)).fetchone()
                if not p:
                    return None
                recs = conn.execute(
                    """
                    SELECT m.id, m.filename, m.device, m.recorded_at, m.duration_sec, m.size_bytes,
                           m.summary, m.transcript, m.polished, m.diarize_method,
                           s.talk_sec, s.turn_count, s.talk_ratio, s.avg_similarity, s.channel_hint,
                           (SELECT COUNT(*) FROM asset_turns t WHERE t.asset_id=m.id) AS turns_count
                    FROM asset_speakers s
                    JOIN media_assets m ON m.id = s.asset_id
                    WHERE s.person_id=?
                    ORDER BY m.recorded_at DESC, m.created_at DESC
                    LIMIT 60
                    """,
                    (person_id,),
                ).fetchall()
                todos = conn.execute(
                    """
                    SELECT * FROM todos
                    WHERE owner_person_id=? OR asset_id IN (SELECT asset_id FROM asset_speakers WHERE person_id=?)
                    ORDER BY done ASC, updated_at DESC LIMIT 60
                    """,
                    (person_id, person_id),
                ).fetchall()
                return {
                    "person": {
                        "id": p["id"],
                        "displayName": p["display_name"],
                        "isSelf": bool(p["is_self"]),
                        "roleTag": p["role_tag"],
                        "aliases": json.loads(p["aliases_json"] or "[]"),
                        "phones": json.loads(p["phones_json"] or "[]"),
                        "hasVoiceprint": (p["embeddings_json"] or "[]") != "[]",
                        "sampleCount": int(p["sample_count"] or 0),
                        "sampleDurationSec": float(p["sample_duration_sec"] or 0.0),
                        "coherence": float(p["coherence"] or 0.0),
                        "totalCalls": int(p["total_calls"] or 0),
                        "totalDurationSec": float(p["total_duration_sec"] or 0.0),
                        "selfTalkSec": float(p["self_talk_sec"] or 0.0),
                        "otherTalkSec": float(p["other_talk_sec"] or 0.0),
                        "firstCallAt": p["first_call_at"] or "",
                        "lastCallAt": p["last_call_at"] or "",
                        "summary": p["summary"] or "",
                    },
                    "recordings": [
                        {
                            "assetId": r["id"],
                            "filename": r["filename"],
                            "device": r["device"],
                            "recordedAt": r["recorded_at"] or "",
                            "durationSec": float(r["duration_sec"] or 0.0),
                            "talkSec": float(r["talk_sec"] or 0.0),
                            "turnCount": int(r["turn_count"] or 0),
                            "talkRatio": float(r["talk_ratio"] or 0.0),
                            "avgSimilarity": float(r["avg_similarity"] or 0.0),
                            "channel": r["channel_hint"] or "mono",
                            "method": r["diarize_method"] or "",
                            "summary": r["summary"] or "",
                            "hasTranscript": bool((r["transcript"] or "").strip()),
                            "turnsCount": int(r["turns_count"] or 0),
                            "audioUrl": f"/api/vault/audio/{r['id']}",
                        }
                        for r in recs
                    ],
                    "todos": [
                        {
                            "id": td["id"],
                            "title": td["title"],
                            "owner": td["owner"],
                            "ownerRole": td["owner_role"] or ("me" if td["owner"] in ("本人", "我", "", OWNER_NAME) else "other"),
                            "due": td["due"],
                            "quote": td["quote"],
                            "done": bool(td["done"]),
                            "anchor": td["anchor"],
                            "assetId": td["asset_id"],
                        }
                        for td in todos
                    ],
                }
            finally:
                conn.close()

    def get_asset_turns(self, asset_id: str) -> dict[str, Any]:
        with self.lock:
            conn = self._connect()
            try:
                asset = conn.execute("SELECT id, filename, device, recorded_at, duration_sec, transcript, summary, diarize_method FROM media_assets WHERE id=?", (asset_id,)).fetchone()
                if not asset:
                    raise KeyError("asset not found")
                speakers = [
                    {
                        "personId": r["person_id"],
                        "label": r["speaker_label"],
                        "isSelf": bool(r["is_self"]),
                        "channel": r["channel_hint"],
                        "talkSec": float(r["talk_sec"] or 0.0),
                        "turnCount": int(r["turn_count"] or 0),
                        "talkRatio": float(r["talk_ratio"] or 0.0),
                        "avgSimilarity": float(r["avg_similarity"] or 0.0),
                        "source": r["source"],
                    }
                    for r in conn.execute(
                        "SELECT * FROM asset_speakers WHERE asset_id=? ORDER BY talk_sec DESC", (asset_id,)
                    ).fetchall()
                ]
                turns = [
                    {
                        "turnIdx": int(r["turn_idx"]),
                        "startSec": float(r["start_sec"] or 0.0),
                        "endSec": float(r["end_sec"] or 0.0),
                        "time": fmt_clock(r["start_sec"]),
                        "personId": r["person_id"] or "",
                        "label": r["speaker_label"],
                        "isSelf": bool(r["is_self"]),
                        "similarity": float(r["similarity"] or 0.0),
                        "text": r["text"] or "",
                    }
                    for r in conn.execute(
                        "SELECT * FROM asset_turns WHERE asset_id=? ORDER BY turn_idx ASC", (asset_id,)
                    ).fetchall()
                ]
                return {
                    "assetId": asset["id"],
                    "filename": asset["filename"],
                    "device": asset["device"],
                    "recordedAt": asset["recorded_at"] or "",
                    "durationSec": float(asset["duration_sec"] or 0.0),
                    "method": asset["diarize_method"] or "",
                    "summary": asset["summary"] or "",
                    "speakers": speakers,
                    "turns": turns,
                    "audioUrl": f"/api/vault/audio/{asset['id']}",
                }
            finally:
                conn.close()

    def _voiceprint_summary_locked(self, conn: sqlite3.Connection) -> tuple[dict[str, Any], list[dict[str, Any]], list[dict[str, Any]]]:
        p_tot = conn.execute("SELECT COUNT(*) AS c, SUM(CASE WHEN embeddings_json!='[]' THEN 1 ELSE 0 END) AS vp FROM people").fetchone()
        d_tot = conn.execute("SELECT COUNT(*) AS tot, SUM(CASE WHEN diarize_status='done' THEN 1 ELSE 0 END) AS done FROM media_assets").fetchone()
        t_tot = conn.execute("SELECT COUNT(*) AS c, COUNT(DISTINCT asset_id) AS assets FROM asset_turns").fetchone()
        m_tot = conn.execute(
            """
            SELECT COUNT(DISTINCT m.id) AS c
            FROM media_assets m
            JOIN asset_speakers s ON s.asset_id = m.id
            WHERE (m.filename LIKE '腾讯会议%' OR m.filename LIKE '微信录音 语音通话%' OR m.filename LIKE '微信录音\\_%' ESCAPE '\\' OR m.filename LIKE '标准录音%' OR m.filename LIKE '现场录音%')
              AND s.is_self = 0 AND s.person_id != 'spk-unknown'
            """
        ).fetchone()
        td_roles = conn.execute(
            """
            SELECT SUM(CASE WHEN done=0 AND COALESCE(owner_role, CASE WHEN owner IN ('本人','我','') OR owner IN (SELECT display_name FROM people WHERE is_self=1) THEN 'me' ELSE 'other' END)='me' THEN 1 ELSE 0 END) AS my_open,
                   SUM(CASE WHEN done=0 AND COALESCE(owner_role, CASE WHEN owner IN ('本人','我','') OR owner IN (SELECT display_name FROM people WHERE is_self=1) THEN 'me' ELSE 'other' END)='other' THEN 1 ELSE 0 END) AS other_open
            FROM todos
            """
        ).fetchone()
        vp_stats = {
            "peopleCount": int(p_tot["c"] or 0),
            "enrolledVoiceprints": int(p_tot["vp"] or 0),
            "diarizedAssets": int(d_tot["done"] or 0),
            "totalAssets": int(d_tot["tot"] or 0),
            "turnsCount": int(t_tot["c"] or 0),
            "turnsAssets": int(t_tot["assets"] or 0),
            "meetingsIdentified": int(m_tot["c"] or 0),
            "myOpenTodos": int(td_roles["my_open"] or 0),
            "otherOpenTodos": int(td_roles["other_open"] or 0),
        }
        people_rows = conn.execute(
            """
            SELECT id, display_name, is_self, role_tag, aliases_json, phones_json,
                   (embeddings_json != '[]') AS has_vp, sample_count, sample_duration_sec,
                   coherence, total_calls, total_duration_sec, self_talk_sec, other_talk_sec,
                   first_call_at, last_call_at, summary
            FROM people
            ORDER BY is_self DESC, total_calls DESC, total_duration_sec DESC
            LIMIT 160
            """
        ).fetchall()
        people_list = [
            {
                "id": r["id"],
                "displayName": r["display_name"],
                "isSelf": bool(r["is_self"]),
                "roleTag": r["role_tag"],
                "aliases": json.loads(r["aliases_json"] or "[]"),
                "phones": json.loads(r["phones_json"] or "[]"),
                "hasVoiceprint": bool(r["has_vp"]),
                "sampleCount": int(r["sample_count"] or 0),
                "sampleDurationSec": float(r["sample_duration_sec"] or 0.0),
                "coherence": float(r["coherence"] or 0.0),
                "totalCalls": int(r["total_calls"] or 0),
                "totalDurationSec": float(r["total_duration_sec"] or 0.0),
                "selfTalkSec": float(r["self_talk_sec"] or 0.0),
                "otherTalkSec": float(r["other_talk_sec"] or 0.0),
                "firstCallAt": r["first_call_at"] or "",
                "lastCallAt": r["last_call_at"] or "",
                "summary": r["summary"] or "",
            }
            for r in people_rows
        ]
        # Top multi-party / unnamed meetings with identified speakers
        mt_rows = conn.execute(
            """
            SELECT m.id, m.filename, m.device, m.recorded_at, m.duration_sec, m.summary, m.diarize_method,
                   (SELECT COUNT(*) FROM asset_turns t WHERE t.asset_id=m.id) AS turns_count
            FROM media_assets m
            WHERE m.diarize_status='done'
              AND (m.filename LIKE '腾讯会议%' OR m.filename LIKE '微信录音 语音通话%' OR m.filename LIKE '微信录音\\_%' ESCAPE '\\' OR m.filename LIKE '标准录音%' OR m.filename LIKE '现场录音%')
            ORDER BY m.recorded_at DESC
            LIMIT 80
            """
        ).fetchall()
        meetings = []
        for mr in mt_rows:
            sps = [
                {
                    "personId": s["person_id"],
                    "label": s["speaker_label"],
                    "isSelf": bool(s["is_self"]),
                    "talkSec": round(float(s["talk_sec"] or 0.0), 1),
                    "talkRatio": round(float(s["talk_ratio"] or 0.0), 3),
                    "similarity": round(float(s["avg_similarity"] or 0.0), 3),
                }
                for s in conn.execute(
                    "SELECT person_id, speaker_label, is_self, talk_sec, talk_ratio, avg_similarity FROM asset_speakers WHERE asset_id=? ORDER BY talk_sec DESC",
                    (mr["id"],),
                ).fetchall()
            ]
            meetings.append({
                "assetId": mr["id"],
                "filename": mr["filename"],
                "device": mr["device"],
                "recordedAt": mr["recorded_at"] or "",
                "durationSec": round(float(mr["duration_sec"] or 0.0), 1),
                "method": mr["diarize_method"] or "",
                "summary": mr["summary"] or "",
                "turnsCount": int(mr["turns_count"] or 0),
                "speakers": sps,
                "audioUrl": f"/api/vault/audio/{mr['id']}",
            })
        return vp_stats, people_list, meetings

    def workbench_state(self) -> dict[str, Any]:
        now = unix_now()
        with self.lock:
            conn = self._connect()
            try:
                events_rows = conn.execute("SELECT * FROM events ORDER BY updated_at DESC LIMIT 120").fetchall()
                tl_rows = conn.execute(
                    """
                    SELECT t.*, COALESCE(a.polished, 0) AS asset_polished, COALESCE(a.transcript, '') AS asset_transcript
                    FROM event_timeline t LEFT JOIN media_assets a ON a.id = t.asset_id
                    ORDER BY t.occurred_at DESC, t.created_at DESC
                    """
                ).fetchall()
                todo_rows = conn.execute("SELECT * FROM todos ORDER BY done ASC, updated_at DESC").fetchall()
                job_rows = conn.execute(
                    """
                    SELECT j.*, a.filename, a.size_bytes, a.device, a.status AS asset_status
                    FROM gpu_jobs j JOIN media_assets a ON a.id = j.asset_id
                    ORDER BY j.id DESC LIMIT 40
                    """
                ).fetchall()
                worker_rows = conn.execute("SELECT * FROM workers ORDER BY role ASC, last_seen DESC").fetchall()
                asset_stats = conn.execute(
                    "SELECT COUNT(*) AS total, COALESCE(SUM(size_bytes), 0) AS bytes FROM media_assets"
                ).fetchone()
                devices = [
                    r["device"]
                    for r in conn.execute("SELECT DISTINCT device FROM media_assets ORDER BY updated_at DESC LIMIT 10").fetchall()
                ]

                tl_by_ev: dict[str, list[dict[str, Any]]] = {}
                for r in tl_rows:
                    tl_by_ev.setdefault(r["event_id"], []).append(
                        {
                            "id": r["id"],
                            "assetId": r["asset_id"],
                            "rec": r["recording_title"],
                            "device": r["device"],
                            "worker": r["worker_name"],
                            "tag": r["tag"],
                            "latest": r["tag"] == "最新口径" and not r["superseded"],
                            "superseded": bool(r["superseded"]),
                            "overrideNote": r["override_note"],
                            "timeSec": float(r["time_sec"] or 0),
                            "time": fmt_clock(r["time_sec"]),
                            "occurredAt": r["occurred_at"],
                            "text": r["content"],
                            "polished": bool(r["asset_polished"]) if "asset_polished" in r.keys() else False,
                            "transcript": (r["asset_transcript"] or "")[:6000] if "asset_transcript" in r.keys() else "",
                            "audioUrl": f"/api/vault/audio/{r['asset_id']}" if r["asset_id"] else None,
                        }
                    )

                todos_by_ev: dict[str, list[dict[str, Any]]] = {}
                for r in todo_rows:
                    owner_val = r["owner"] or "本人"
                    owner_role = (r["owner_role"] if "owner_role" in r.keys() else "") or ("me" if owner_val in ("本人", "我", "", OWNER_NAME) else "other")
                    todos_by_ev.setdefault(r["event_id"] or "", []).append(
                        {
                            "id": r["id"],
                            "eventId": r["event_id"],
                            "assetId": r["asset_id"],
                            "title": r["title"],
                            "owner": owner_val,
                            "ownerRole": owner_role,
                            "ownerPersonId": r["owner_person_id"] if "owner_person_id" in r.keys() else "",
                            "due": r["due"],
                            "quote": r["quote"],
                            "timeSec": float(r["time_sec"] or 0),
                            "anchor": r["anchor"],
                            "done": bool(r["done"]),
                            "updatedAt": r["updated_at"],
                            "audioUrl": f"/api/vault/audio/{r['asset_id']}" if r["asset_id"] else None,
                        }
                    )

                events = []
                for e in events_rows:
                    tl = tl_by_ev.get(e["id"], [])
                    td = todos_by_ev.get(e["id"], [])
                    events.append(
                        {
                            "id": e["id"],
                            "title": e["title"],
                            "project": e["project"],
                            "status": e["status"],
                            "consensus": e["consensus"],
                            "people": json.loads(e["people_json"] or "[]"),
                            "updated": e["updated_at"],
                            "recordings": len(tl),
                            "timeline": tl,
                            "todos": td,
                        }
                    )

                workers = []
                for w in worker_rows:
                    online = (now - float(w["last_seen"])) < 90
                    workers.append(
                        {
                            "workerId": w["worker_id"],
                            "host": w["host"],
                            "gpuName": w["gpu_name"],
                            "vramMb": w["vram_mb"],
                            "role": w["role"],
                            "status": w["status"] if online else "offline",
                            "online": online,
                            "onBattery": bool(w["on_battery"]),
                            "lastSeen": w["last_seen"],
                        }
                    )

                queue = [
                    {
                        "jobId": j["id"],
                        "assetId": j["asset_id"],
                        "file": j["filename"],
                        "sizeBytes": j["size_bytes"],
                        "device": j["device"],
                        "upload": "NAS 已落盘",
                        "node": f"{j['worker_host']} {j['gpu_name']}".strip() if j["worker_host"] else "待分配",
                        "stage": j["stage"],
                        "status": j["status"],
                        "pct": int(j["progress"] or 0),
                        "error": j["error"],
                    }
                    for j in job_rows
                ]

                vp_stats, people_list, meetings_list = self._voiceprint_summary_locked(conn)
                return {
                    "mode": "nas",
                    "audioAvailable": True,
                    "stats": {
                        "assets": int(asset_stats["total"]),
                        "audioBytes": int(asset_stats["bytes"]),
                        "events": len(events),
                        "openTodos": sum(1 for r in todo_rows if not r["done"]),
                        "devices": devices,
                    },
                    "voiceprintStats": vp_stats,
                    "people": people_list,
                    "meetings": meetings_list,
                    "workers": workers,
                    "events": events,
                    "queue": queue,
                    "sync": {
                        "ecsUrl": self.get_meta("ecs_url", ""),
                        "lastPush": self.get_meta("last_ecs_push", ""),
                        "lastPull": self.get_meta("last_ecs_pull", ""),
                        "lastError": self.get_meta("last_ecs_error", ""),
                    },
                }
            finally:
                conn.close()

    def build_ecs_push_payload(self) -> dict[str, Any]:
        with self.lock:
            conn = self._connect()
            try:
                assets = [
                    {
                        "id": r["id"],
                        "sha256": r["sha256"],
                        "filename": r["filename"],
                        "sizeBytes": r["size_bytes"],
                        "durationSec": r["duration_sec"],
                        "device": r["device"],
                        "recordedAt": r["recorded_at"],
                        "status": r["status"],
                        "transcript": r["transcript"],
                        "summary": r["summary"],
                        "workerName": r["worker_name"],
                        "polished": bool(r["polished"]) if "polished" in r.keys() else False,
                        "updatedAt": r["updated_at"],
                    }
                    for r in conn.execute("SELECT * FROM media_assets ORDER BY updated_at DESC LIMIT 500").fetchall()
                ]
                events = [dict(r) for r in conn.execute("SELECT * FROM events ORDER BY updated_at DESC LIMIT 500").fetchall()]
                timeline = [dict(r) for r in conn.execute("SELECT * FROM event_timeline ORDER BY occurred_at DESC LIMIT 2000").fetchall()]
                todos = [dict(r) for r in conn.execute("SELECT * FROM todos ORDER BY updated_at DESC LIMIT 2000").fetchall()]
                workers = [dict(r) for r in conn.execute("SELECT * FROM workers").fetchall()]
                tot_row = conn.execute("SELECT COUNT(*) AS c, COALESCE(SUM(size_bytes), 0) AS b FROM media_assets").fetchone()
                dev_rows = [r[0] for r in conn.execute("SELECT DISTINCT device FROM media_assets WHERE device != '' ORDER BY device").fetchall()]
                vp_stats, people_list, meetings_list = self._voiceprint_summary_locked(conn)
                # Mirror speaker turns for top 40 multi-party meetings + recent timeline assets (never push raw embeddings)
                turn_asset_ids = [m["assetId"] for m in meetings_list[:40]]
                for tl in timeline[:40]:
                    aid = tl.get("asset_id")
                    if aid and aid not in turn_asset_ids:
                        turn_asset_ids.append(aid)
                mirrored_turns: dict[str, list[dict[str, Any]]] = {}
                for aid in turn_asset_ids[:60]:
                    trows = conn.execute(
                        "SELECT turn_idx, start_sec, end_sec, person_id, speaker_label, is_self, similarity, text FROM asset_turns WHERE asset_id=? ORDER BY turn_idx ASC LIMIT 200",
                        (aid,),
                    ).fetchall()
                    if trows:
                        mirrored_turns[aid] = [
                            {
                                "turnIdx": int(tr["turn_idx"]),
                                "startSec": float(tr["start_sec"] or 0.0),
                                "endSec": float(tr["end_sec"] or 0.0),
                                "time": fmt_clock(tr["start_sec"]),
                                "personId": tr["person_id"] or "",
                                "label": tr["speaker_label"],
                                "isSelf": bool(tr["is_self"]),
                                "similarity": round(float(tr["similarity"] or 0.0), 3),
                                "text": (tr["text"] or "")[:400],
                            }
                            for tr in trows
                        ]
                return {
                    "source": os.environ.get("RH_VAULT_SOURCE_ID", "vault-primary"),
                    "pushedAt": utc_now(),
                    "nasStats": {
                        "assets": int(tot_row["c"] or 0),
                        "audioBytes": int(tot_row["b"] or 0),
                        "devices": dev_rows,
                    },
                    "voiceprintStats": vp_stats,
                    "people": people_list,
                    "meetings": meetings_list,
                    "assetTurns": mirrored_turns,
                    "assets": assets,
                    "events": events,
                    "timeline": timeline,
                    "todos": todos,
                    "workers": workers,
                }
            finally:
                conn.close()

    def apply_ecs_todo_updates(self, updates: list[dict[str, Any]]) -> int:
        applied = 0
        with self.lock:
            conn = self._connect()
            try:
                for u in updates:
                    tid = str(u.get("id") or "")
                    u_at = str(u.get("updatedAt") or "")
                    if not tid or not u_at:
                        continue
                    cur = conn.execute("SELECT updated_at, done FROM todos WHERE id=?", (tid,)).fetchone()
                    if cur and u_at > (cur["updated_at"] or ""):
                        done_int = 1 if u.get("done") else 0
                        conn.execute(
                            "UPDATE todos SET done=?, done_at=?, updated_at=? WHERE id=?",
                            (done_int, u.get("doneAt"), u_at, tid),
                        )
                        applied += 1
                conn.commit()
            finally:
                conn.close()
        return applied


class ECSSyncer:
    def __init__(self, db: VaultDB, cfg_path: Path):
        self.db = db
        self.cfg_path = cfg_path
        self.lock = threading.Lock()

    def load_cfg(self) -> dict[str, str] | None:
        if not self.cfg_path.exists():
            return None
        try:
            d = json.loads(self.cfg_path.read_text(encoding="utf-8"))
            url = str(d.get("url") or "").rstrip("/")
            token = str(d.get("token") or "").strip()
            if url and token:
                self.db.set_meta("ecs_url", url)
                return {"url": url, "token": token}
        except Exception:
            pass
        return None

    def sync_once(self) -> dict[str, Any]:
        with self.lock:
            cfg = self.load_cfg()
            if not cfg:
                return {"ok": False, "skipped": True, "reason": "ecs_sync.json not configured"}
            base = cfg["url"]
            headers = {"X-Auth-Token": cfg["token"], "Content-Type": "application/json"}
            try:
                since = self.db.get_meta("last_ecs_pull", "")
                pull_url = f"{base}/api/vault-sync/pull?since={urllib.parse.quote(since)}"
                req = urllib.request.Request(pull_url, headers={"X-Auth-Token": cfg["token"]}, method="GET")
                pulled = 0
                with urllib.request.urlopen(req, timeout=20) as resp:
                    pull_data = json.loads(resp.read().decode("utf-8"))
                    pulled = self.db.apply_ecs_todo_updates(pull_data.get("todoUpdates") or [])
                    self.db.set_meta("last_ecs_pull", pull_data.get("serverTime") or utc_now())

                payload = self.db.build_ecs_push_payload()
                body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                push_req = urllib.request.Request(f"{base}/api/vault-sync/push", data=body, headers=headers, method="POST")
                with urllib.request.urlopen(push_req, timeout=30) as resp:
                    push_res = json.loads(resp.read().decode("utf-8"))
                self.db.set_meta("last_ecs_push", utc_now())
                self.db.set_meta("last_ecs_error", "")
                return {"ok": True, "pulled": pulled, "pushed": push_res}
            except Exception as e:
                self.db.set_meta("last_ecs_error", str(e)[:300])
                return {"ok": False, "error": str(e)}


class _ChunkedBodyStream(io.RawIOBase):
    """Minimal HTTP/1.1 chunked transfer-encoding reader for streaming tar uploads."""
    def __init__(self, rfile):
        self._rfile = rfile
        self._rem = 0
        self._eof = False

    def readable(self) -> bool:
        return True

    def readinto(self, b) -> int:
        if self._eof:
            return 0
        if self._rem == 0:
            line = self._rfile.readline()
            if not line:
                self._eof = True
                return 0
            size_hex = line.split(b";", 1)[0].strip()
            if not size_hex:
                self._eof = True
                return 0
            self._rem = int(size_hex, 16)
            if self._rem == 0:
                while True:
                    trailer = self._rfile.readline()
                    if not trailer or trailer in (b"\r\n", b"\n"):
                        break
                self._eof = True
                return 0
        to_read = min(len(b), self._rem)
        chunk = self._rfile.read(to_read)
        if not chunk:
            self._eof = True
            return 0
        n = len(chunk)
        b[:n] = chunk
        self._rem -= n
        if self._rem == 0:
            self._rfile.readline()
        return n


def _parse_recorded_at_iso(filename: str, fallback_ts: float) -> str:
    patterns = (
        r"(20\d{2})[-_./](\d{2})[-_./](\d{2})[\sT_-](\d{2})[:_-](\d{2})[:_-](\d{2})",
        r"(20\d{2})(\d{2})(\d{2})[_-](\d{2})(\d{2})(\d{2})",
        r"(?<!\d)(20\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(?!\d)",
        r"(?<!\d)(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(?!\d)",
    )
    local_tz = datetime.now().astimezone().tzinfo
    for idx, pat in enumerate(patterns):
        m = re.search(pat, filename)
        if not m:
            continue
        try:
            if idx < 3:
                y, mo, d, h, mi, s = (int(m.group(i)) for i in range(1, 7))
            else:
                y = 2000 + int(m.group(1))
                mo, d, h, mi = (int(m.group(2)), int(m.group(3)), int(m.group(4)), int(m.group(5)))
                s = 0
                if not (2018 <= y <= 2030):
                    continue
            dt = datetime(y, mo, d, h, mi, s, tzinfo=local_tz)
            return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        except ValueError:
            continue
    dt = datetime.fromtimestamp(fallback_ts if fallback_ts > 0 else time.time(), tz=timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def load_or_create_token(vault_dir: Path) -> str:
    env_tok = os.environ.get("RH_VAULT_TOKEN", "").strip()
    if env_tok:
        return env_tok
    tok_path = vault_dir / "secrets" / "vault.token"
    if tok_path.exists():
        val = tok_path.read_text(encoding="utf-8").strip()
        if val:
            return val
    hub_tok = Path("/srv/web-services/recording-helper-hub/secrets/rh.token")
    if hub_tok.exists():
        val = hub_tok.read_text(encoding="utf-8").strip()
        if val:
            tok_path.write_text(val + "\n", encoding="utf-8")
            os.chmod(tok_path, 0o600)
            return val
    val = secrets.token_urlsafe(24)
    tok_path.write_text(val + "\n", encoding="utf-8")
    os.chmod(tok_path, 0o600)
    return val


def make_handler(db: VaultDB, syncer: ECSSyncer, token: str, web_dir: Path):
    class VaultHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            sys.stdout.write(f"[{utc_now()}] {self.address_string()} {fmt % args}\n")
            sys.stdout.flush()

        def _send_json(self, code: int, obj: Any) -> None:
            data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.close_connection = True
            self.send_header("Cache-Control", "no-store")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Auth-Token, X-Filename, X-Device, X-Sha256, X-Recorded-At, X-Recording-Id, X-Source")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, OPTIONS")
            self.end_headers()
            self.wfile.write(data)

        def _send_file(self, path: Path, content_type: str | None = None) -> None:
            if not path.exists() or not path.is_file():
                return self._send_json(404, {"error": "not found"})
            data = path.read_bytes()
            ctype = content_type or mimetypes.guess_type(str(path))[0] or "application/octet-stream"
            if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
                ctype += "; charset=utf-8"
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(data)

        def _authed(self, parsed: urllib.parse.ParseResult) -> bool:
            qs = urllib.parse.parse_qs(parsed.query)
            got = (self.headers.get("X-Auth-Token") or (qs.get("token", [""])[0])).strip()
            if not got:
                return False
            if hmac.compare_digest(got, token):
                return True
            compat_path = db.vault_dir / "secrets" / "vault.compat_tokens"
            if compat_path.exists():
                for line in compat_path.read_text(encoding="utf-8", errors="ignore").splitlines():
                    alt = line.strip()
                    if alt and hmac.compare_digest(got, alt):
                        return True
            return False

        def _read_json(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0:
                return {}
            if length > 20 * 1024 * 1024:
                raise ValueError("json body too large")
            raw = self.rfile.read(length)
            return json.loads(raw.decode("utf-8") or "{}")

        def do_OPTIONS(self) -> None:
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Auth-Token, X-Filename, X-Device, X-Sha256, X-Recorded-At, X-Recording-Id, X-Source")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, OPTIONS")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            p = parsed.path

            if p in ("/", "/index.html", "/workbench", "/workbench/"):
                return self._send_file(web_dir / "index.html", "text/html")
            if p == "/api/vault/health":
                return self._send_json(200, {"ok": True, "service": "rh-vault", "version": VERSION, "time": utc_now()})

            if not self._authed(parsed):
                return self._send_json(401, {"error": "unauthorized"})

            if p == "/api/workbench/state":
                return self._send_json(200, db.workbench_state())

            if p == "/api/voiceprints/export":
                return self._send_json(200, db.get_voiceprints_export())

            if p == "/api/voiceprints/catalog":
                qs = urllib.parse.parse_qs(parsed.query)
                with_text = (qs.get("withText", ["0"])[0] == "1")
                with db.lock:
                    conn = db._connect()
                    try:
                        cols = "id, filename, ext, size_bytes, duration_sec, device, recorded_at, diarize_status"
                        if with_text:
                            cols += ", transcript, segments_json"
                        rows = conn.execute(f"SELECT {cols} FROM media_assets ORDER BY recorded_at DESC").fetchall()
                        out = []
                        for r in rows:
                            it = {
                                "id": r["id"], "filename": r["filename"], "ext": r["ext"],
                                "size_bytes": r["size_bytes"], "duration_sec": r["duration_sec"],
                                "device": r["device"], "recorded_at": r["recorded_at"] or "",
                                "diarize_status": r["diarize_status"] or "pending",
                            }
                            if with_text:
                                it["transcript"] = r["transcript"] or ""
                                sj = r["segments_json"] or ""
                                try:
                                    it["segments"] = json.loads(sj) if len(sj) > 4 else []
                                except Exception:
                                    it["segments"] = []
                            out.append(it)
                    finally:
                        conn.close()
                return self._send_json(200, out)

            m = re.match(r"^/api/workbench/people/([a-zA-Z0-9_-]+)$", p)
            if m:
                detail = db.get_person_detail(m.group(1))
                if not detail:
                    return self._send_json(404, {"error": "person not found"})
                return self._send_json(200, detail)

            m = re.match(r"^/api/workbench/assets/([a-zA-Z0-9_-]+)/turns$", p)
            if m:
                try:
                    return self._send_json(200, db.get_asset_turns(m.group(1)))
                except KeyError:
                    return self._send_json(404, {"error": "asset not found"})

            m = re.match(r"^/api/vault/audio/([a-zA-Z0-9_-]+)$", p)
            if m:
                return self._serve_audio(m.group(1))

            return self._send_json(404, {"error": "not found"})

        def _serve_audio(self, asset_id: str) -> None:
            asset = db.get_asset(asset_id)
            if not asset:
                return self._send_json(404, {"error": "audio not found"})
            fpath = db.audio_dir / asset["rel_path"]
            if not fpath.exists():
                return self._send_json(404, {"error": "audio file missing on disk"})
            fsize = fpath.stat().st_size
            ctype = mimetypes.guess_type(str(fpath))[0] or "audio/mp4"
            rng = self.headers.get("Range")
            start, end = 0, fsize - 1
            status = 200
            if rng and rng.startswith("bytes="):
                spec = rng[6:].split(",")[0].strip()
                a, b = spec.split("-", 1)
                start = int(a) if a else 0
                end = int(b) if b else fsize - 1
                start = max(0, min(start, fsize - 1))
                end = max(start, min(end, fsize - 1))
                status = 206
            length = end - start + 1
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(length))
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{fsize}")
            self.end_headers()
            with open(fpath, "rb") as f:
                f.seek(start)
                left = length
                while left > 0:
                    chunk = f.read(min(256 * 1024, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)

        def do_PUT(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            if not self._authed(parsed):
                return self._send_json(401, {"error": "unauthorized"})
            m = re.match(r"^/api/vault/uploads/([a-zA-Z0-9._-]+)/chunk/(\d+)$", parsed.path)
            if not m:
                return self._send_json(404, {"error": "not found"})
            try:
                length = int(self.headers.get("Content-Length") or 0)
                res = db.write_chunk(m.group(1), int(m.group(2)), self.rfile, length)
                return self._send_json(200, res)
            except KeyError as e:
                return self._send_json(404, {"error": str(e)})
            except ValueError as e:
                return self._send_json(400, {"error": str(e)})
            except Exception as e:
                return self._send_json(500, {"error": str(e)})

        def do_POST(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            p = parsed.path
            if not self._authed(parsed):
                return self._send_json(401, {"error": "unauthorized"})
            try:
                if p == "/api/vault/uploads/init":
                    return self._send_json(200, db.init_chunked_upload(self._read_json()))

                m = re.match(r"^/api/vault/uploads/([a-zA-Z0-9._-]+)/commit$", p)
                if m:
                    return self._send_json(200, db.commit_chunked_upload(m.group(1)))

                if p == "/api/vault/bulk-tar":
                    device = urllib.parse.unquote(self.headers.get("X-Device") or "bulk-device")[:80]
                    source = urllib.parse.unquote(self.headers.get("X-Source") or "bulk-tar")[:40]
                    te = (self.headers.get("Transfer-Encoding") or "").lower()
                    if "chunked" in te:
                        body_stream = io.BufferedReader(_ChunkedBodyStream(self.rfile), buffer_size=512 * 1024)
                    else:
                        clen = int(self.headers.get("Content-Length") or 0)
                        if clen <= 0:
                            return self._send_json(400, {"error": "missing Content-Length or chunked encoding"})
                        body_stream = io.BytesIO(self.rfile.read(clen))
                    res = db.ingest_tar_stream(body_stream, device=device, source=source)
                    return self._send_json(200, res)

                if p == "/api/vault/upload":
                    length = int(self.headers.get("Content-Length") or 0)
                    if length <= 0 or length > MAX_SINGLE_UPLOAD:
                        return self._send_json(400, {"error": "invalid Content-Length"})
                    filename = urllib.parse.unquote(self.headers.get("X-Filename") or "recording.m4a")
                    device = urllib.parse.unquote(self.headers.get("X-Device") or "web-upload")
                    source = urllib.parse.unquote(self.headers.get("X-Source") or "manual")
                    recorded_at = self.headers.get("X-Recorded-At")
                    recording_id = self.headers.get("X-Recording-Id")
                    expected_sha = (self.headers.get("X-Sha256") or "").strip().lower()
                    tmp = db.uploads_dir / f"single-{secrets.token_hex(8)}.tmp"
                    h = hashlib.sha256()
                    rem = length
                    with open(tmp, "wb") as out:
                        while rem > 0:
                            buf = self.rfile.read(min(512 * 1024, rem))
                            if not buf:
                                break
                            out.write(buf)
                            h.update(buf)
                            rem -= len(buf)
                    if rem != 0:
                        tmp.unlink(missing_ok=True)
                        return self._send_json(400, {"error": "incomplete upload stream"})
                    actual_sha = h.hexdigest().lower()
                    if expected_sha and expected_sha != actual_sha:
                        tmp.unlink(missing_ok=True)
                        return self._send_json(400, {"error": "sha256 mismatch"})
                    res = db.register_audio_file(
                        temp_path=tmp, sha256=actual_sha, filename=filename, size_bytes=length,
                        device=device, source=source, recorded_at=recorded_at, recording_id=recording_id,
                    )
                    return self._send_json(200, res)

                if p == "/api/vault/workers/heartbeat":
                    return self._send_json(200, db.worker_heartbeat(self._read_json()))

                if p == "/api/vault/workers/claim":
                    return self._send_json(200, db.claim_job(self._read_json()))

                m = re.match(r"^/api/vault/workers/jobs/(\d+)/progress$", p)
                if m:
                    return self._send_json(200, db.update_job_progress(int(m.group(1)), self._read_json()))

                m = re.match(r"^/api/vault/workers/jobs/(\d+)/complete$", p)
                if m:
                    res = db.complete_job(int(m.group(1)), self._read_json())
                    threading.Thread(target=syncer.sync_once, daemon=True).start()
                    return self._send_json(200, res)

                m = re.match(r"^/api/vault/workers/jobs/(\d+)/fail$", p)
                if m:
                    return self._send_json(200, db.fail_job(int(m.group(1)), self._read_json()))

                m = re.match(r"^/api/workbench/events/([a-zA-Z0-9_-]+)/rerun$", p)
                if m:
                    return self._send_json(200, db.rerun_event(m.group(1)))

                if p == "/api/workbench/events/merge":
                    d = self._read_json()
                    res = db.merge_events(str(d.get("sourceId") or ""), str(d.get("targetId") or ""))
                    threading.Thread(target=syncer.sync_once, daemon=True).start()
                    return self._send_json(200, res)

                if p == "/api/workbench/todos":
                    res = db.create_todo(self._read_json())
                    threading.Thread(target=syncer.sync_once, daemon=True).start()
                    return self._send_json(200, res)

                m = re.match(r"^/api/workbench/todos/([a-zA-Z0-9_-]+)/toggle$", p)
                if m:
                    d = self._read_json()
                    res = db.toggle_todo(m.group(1), bool(d.get("done")))
                    threading.Thread(target=syncer.sync_once, daemon=True).start()
                    return self._send_json(200, res)

                if p == "/api/vault/admin/repolish":
                    d = self._read_json()
                    res = db.repolish_assets(d.get("assetIds"), bool(d.get("resetEvents")))
                    return self._send_json(200, res)

                if p == "/api/vault/admin/delete-asset":
                    d = self._read_json()
                    res = db.delete_asset(str(d.get("assetId") or ""))
                    threading.Thread(target=syncer.sync_once, daemon=True).start()
                    return self._send_json(200, res)

                if p == "/api/workbench/sync-ecs":
                    return self._send_json(200, syncer.sync_once())

                if p == "/api/voiceprints/people/batch":
                    d = self._read_json()
                    res = db.upsert_people_batch(d.get("items") or [], bool(d.get("replaceAll")))
                    return self._send_json(200, res)

                if p == "/api/voiceprints/diarization/batch":
                    d = self._read_json()
                    res = db.upsert_diarization_batch(d.get("items") or [])
                    return self._send_json(200, res)

                if p == "/api/voiceprints/recompute":
                    res = db.recompute_people_stats()
                    threading.Thread(target=syncer.sync_once, daemon=True).start()
                    return self._send_json(200, res)

                return self._send_json(404, {"error": "not found"})
            except KeyError as e:
                return self._send_json(404, {"error": str(e)})
            except ValueError as e:
                return self._send_json(400, {"error": str(e)})
            except Exception as e:
                return self._send_json(500, {"error": str(e)})

    return VaultHandler


def start_sync_loop(syncer: ECSSyncer, interval: int = 30) -> None:
    def loop():
        while True:
            time.sleep(interval)
            try:
                syncer.sync_once()
            except Exception:
                pass
    threading.Thread(target=loop, daemon=True).start()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default=os.environ.get("RH_VAULT_HOST", "0.0.0.0"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("RH_VAULT_PORT", "8792")))
    ap.add_argument("--vault-dir", default=os.environ.get("RH_VAULT_DIR", "./vault-data"))
    args = ap.parse_args()

    vault_dir = Path(args.vault_dir)
    web_dir = Path(__file__).resolve().parent / "web"
    db = VaultDB(vault_dir)
    token = load_or_create_token(vault_dir)
    syncer = ECSSyncer(db, vault_dir / "secrets" / "ecs_sync.json")
    start_sync_loop(syncer, interval=30)

    httpd = ThreadingHTTPServer((args.host, args.port), make_handler(db, syncer, token, web_dir))
    print(f"[rh-vault] listening on http://{args.host}:{args.port} vault={vault_dir} token_len={len(token)}", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
