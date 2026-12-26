#!/usr/bin/env python3
"""Backfill existing JSONL.GZ transcript exports into vault.sqlite and mark redundant
pending GPU transcription jobs as completed.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import os
import re
import sqlite3
import sys
import time
from datetime import datetime, timezone
from pathlib import Path


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def norm_name(s: str) -> str:
    base = os.path.basename((s or "").strip())
    stem, _ = os.path.splitext(base)
    return re.sub(r"\s+", " ", stem).strip().lower()


def load_jsonl_gz(path: Path) -> list[dict]:
    if not path.exists():
        return []
    rows = []
    with gzip.open(path, "rt", encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except Exception:
                continue
    return rows


def main() -> None:
    vault_dir = Path(os.environ.get("RH_VAULT_DIR", "./vault-data"))
    vault_db = Path(os.environ.get("RH_VAULT_DB", str(vault_dir / "db" / "vault.sqlite")))
    ecs_gz = vault_dir / "staging_hub_transcripts.jsonl.gz"
    iphone_gz = vault_dir / "staging_ios_transcripts.jsonl.gz"
    redmi_gz = vault_dir / "staging_android_backup_transcripts.jsonl.gz"

    ecs_rows = load_jsonl_gz(ecs_gz)
    iphone_rows = load_jsonl_gz(iphone_gz)
    redmi_rows = load_jsonl_gz(redmi_gz)
    print(f"LOADED: ecs_rows={len(ecs_rows)} iphone_rows={len(iphone_rows)} redmi_backup_rows={len(redmi_rows)}", flush=True)

    # Build lookup indexes:
    # 1) Exact (basename, size) -> best record (preferring polished + summary)
    # 2) Unique normalized stem -> record (only if stem maps to a single size/record)
    by_name_size: dict[tuple[str, int], dict] = {}
    by_stem_candidates: dict[str, list[dict]] = {}

    def score(rec: dict) -> tuple[int, int, int]:
        return (
            1 if (rec.get("polished") or "").strip() else 0,
            1 if (rec.get("summary") or "").strip() else 0,
            len((rec.get("text") or "").strip()),
        )

    for src_tag, rows in (("ecs-existing", ecs_rows), ("iphone-store-v2", iphone_rows), ("redmi-backup", redmi_rows)):
        for r in rows:
            text = (r.get("text") or "").strip()
            pol = (r.get("polished") or "").strip()
            if not text and not pol:
                continue
            r["_src"] = src_tag
            fname = os.path.basename((r.get("filename") or r.get("audioFile") or r.get("title") or "").strip())
            sz = int(r.get("size") or 0)
            if fname and sz > 0:
                k = (fname, sz)
                if k not in by_name_size or score(r) > score(by_name_size[k]):
                    by_name_size[k] = r
            st = norm_name(fname or r.get("title") or "")
            if st and len(st) >= 6:
                by_stem_candidates.setdefault(st, []).append(r)

    by_unique_stem: dict[str, dict] = {}
    for st, cands in by_stem_candidates.items():
        best = max(cands, key=score)
        # Safe if all candidates share the same stem and either single candidate or same text length bucket
        if len(cands) == 1:
            by_unique_stem[st] = best

    conn = sqlite3.connect(str(vault_db), timeout=30)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout=30000")

    assets = conn.execute(
        "SELECT id, filename, size_bytes, status, transcript, raw_transcript, polished, summary, recorded_at, device FROM media_assets"
    ).fetchall()

    matched_exact = 0
    matched_stem = 0
    updated_assets = 0
    skipped_already_done = 0
    cancelled_jobs = 0
    with_polished = 0
    with_summary = 0
    now_iso = utc_now()

    for a in assets:
        # Never overwrite an asset already transcribed & polished on NAS
        if a["status"] == "done" and int(a["polished"] or 0) == 1 and (a["transcript"] or "").strip():
            skipped_already_done += 1
            continue
        # If already transcribed on NAS (by a GPU worker), only upgrade if existing record has polished/summary
        already_has_nas_text = a["status"] == "done" and bool((a["transcript"] or "").strip())

        rec = by_name_size.get((a["filename"], int(a["size_bytes"] or 0)))
        if rec is not None:
            matched_exact += 1
        else:
            st = norm_name(a["filename"])
            rec = by_unique_stem.get(st)
            if rec is not None:
                matched_stem += 1
        if rec is None:
            continue

        raw_txt = (rec.get("text") or "").strip()
        pol_txt = (rec.get("polished") or "").strip()
        summary = (rec.get("summary") or "").strip()
        title = (rec.get("title") or "").strip()
        dur = rec.get("duration")
        lang = rec.get("language") or "zh"
        is_polished = 1 if pol_txt else 0
        final_txt = pol_txt if pol_txt else raw_txt

        if already_has_nas_text and not pol_txt and not summary:
            skipped_already_done += 1
            continue

        if is_polished:
            with_polished += 1
        if summary:
            with_summary += 1

        stage_label = "复用已有转写与润色（免重复转写）" if (is_polished or summary) else "复用已有转写（免重复转写）"
        conn.execute(
            """
            UPDATE media_assets
               SET raw_transcript = COALESCE(NULLIF(raw_transcript, ''), ?),
                   transcript = ?,
                   polished = CASE WHEN ? = 1 THEN 1 ELSE polished END,
                   summary = CASE WHEN COALESCE(summary, '') = '' THEN ? ELSE summary END,
                   duration_sec = COALESCE(duration_sec, ?),
                   language = COALESCE(NULLIF(language, ''), ?),
                   status = 'done',
                   worker_name = ?,
                   model_info = ?,
                   error = '',
                   updated_at = ?
             WHERE id = ?
            """,
            (
                raw_txt or final_txt,
                final_txt,
                is_polished,
                summary or (title[:160] if title else ""),
                dur,
                lang,
                rec["_src"],
                f"reused:{rec['_src']}",
                now_iso,
                a["id"],
            ),
        )
        updated_assets += 1

        # Mark any pending gpu_jobs for this asset as done so GPU workers do not re-transcribe
        cur = conn.execute(
            """
            UPDATE gpu_jobs
               SET status = 'done',
                   stage = ?,
                   progress = 100,
                   worker_id = ?,
                   worker_host = ?,
                   gpu_name = 'reused-existing',
                   error = '',
                   updated_at = ?
             WHERE asset_id = ? AND status = 'pending' AND job_type = 'transcribe_and_extract'
            """,
            (stage_label, rec["_src"], rec["_src"], time.time(), a["id"]),
        )
        cancelled_jobs += cur.rowcount

    conn.commit()
    rem_pending = conn.execute("SELECT COUNT(*) FROM gpu_jobs WHERE status='pending'").fetchone()[0]
    done_total = conn.execute("SELECT COUNT(*) FROM gpu_jobs WHERE status='done'").fetchone()[0]
    assets_total = conn.execute("SELECT COUNT(*) FROM media_assets").fetchone()[0]
    assets_done = conn.execute("SELECT COUNT(*) FROM media_assets WHERE status='done'").fetchone()[0]
    conn.close()

    print(
        f"BACKFILL_SUMMARY: assets_total={assets_total} assets_done={assets_done} "
        f"matched_exact={matched_exact} matched_stem={matched_stem} updated={updated_assets} "
        f"with_polished={with_polished} with_summary={with_summary} skipped_already_done={skipped_already_done} "
        f"redundant_jobs_skipped={cancelled_jobs} remaining_pending_jobs={rem_pending} done_jobs_total={done_total}",
        flush=True,
    )


if __name__ == "__main__":
    main()
