#!/usr/bin/env python3
"""Generate structured JSON role-based call analysis report from a local vault.sqlite database."""
from __future__ import annotations

import json
import sqlite3
import os
import sys
from pathlib import Path

DB_PATH = Path(sys.argv[1]) if len(sys.argv) > 1 else (Path(os.environ.get("RH_VAULT_DIR", "./vault-data")) / "db" / "vault.sqlite")


def main() -> None:
    c = sqlite3.connect(str(DB_PATH))
    c.row_factory = sqlite3.Row

    tot_assets, tot_bytes, tot_dur = c.execute(
        "SELECT COUNT(*), COALESCE(SUM(size_bytes),0), COALESCE(SUM(COALESCE(duration_sec,0)),0) FROM media_assets"
    ).fetchone()
    diar_by_status = c.execute("SELECT diarize_status, COUNT(*) FROM media_assets GROUP BY diarize_status ORDER BY COUNT(*) DESC").fetchall()
    diar_by_method = c.execute("SELECT diarize_method, COUNT(*) FROM media_assets WHERE diarize_status='done' GROUP BY diarize_method ORDER BY COUNT(*) DESC").fetchall()

    p_tot, p_vp, p_fam = c.execute(
        """
        SELECT COUNT(*),
               SUM(CASE WHEN embeddings_json!='[]' THEN 1 ELSE 0 END),
               SUM(CASE WHEN role_tag='家人' THEN 1 ELSE 0 END)
        FROM people
        """
    ).fetchone()
    turns_tot, turns_assets = c.execute("SELECT COUNT(*), COUNT(DISTINCT asset_id) FROM asset_turns").fetchone()

    self_row = c.execute("SELECT * FROM people WHERE is_self=1 LIMIT 1").fetchone()
    top_contacts = [
        dict(r) for r in c.execute(
            """
            SELECT id, display_name, role_tag, aliases_json, phones_json,
                   (embeddings_json!='[]') AS has_vp, sample_count, sample_duration_sec,
                   coherence, total_calls, total_duration_sec, self_talk_sec, other_talk_sec,
                   first_call_at, last_call_at
            FROM people
            WHERE is_self=0 AND total_calls > 0
            ORDER BY total_duration_sec DESC
            LIMIT 25
            """
        ).fetchall()
    ]
    top_by_calls = [
        dict(r) for r in c.execute(
            """
            SELECT id, display_name, role_tag, total_calls, total_duration_sec, self_talk_sec, other_talk_sec, coherence
            FROM people
            WHERE is_self=0 AND total_calls > 0
            ORDER BY total_calls DESC
            LIMIT 15
            """
        ).fetchall()
    ]
    # Role balance extremes among frequent contacts (>= 10 calls & >= 600s combined speech)
    listen_heavy = [
        dict(r) for r in c.execute(
            """
            SELECT display_name, total_calls, self_talk_sec, other_talk_sec,
                   ROUND(other_talk_sec / NULLIF(self_talk_sec + other_talk_sec, 0) * 100, 1) AS other_pct
            FROM people
            WHERE is_self=0 AND total_calls >= 10 AND (self_talk_sec + other_talk_sec) >= 600
            ORDER BY other_pct DESC LIMIT 8
            """
        ).fetchall()
    ]
    speak_heavy = [
        dict(r) for r in c.execute(
            """
            SELECT display_name, total_calls, self_talk_sec, other_talk_sec,
                   ROUND(self_talk_sec / NULLIF(self_talk_sec + other_talk_sec, 0) * 100, 1) AS self_pct
            FROM people
            WHERE is_self=0 AND total_calls >= 10 AND (self_talk_sec + other_talk_sec) >= 600
            ORDER BY self_pct DESC LIMIT 8
            """
        ).fetchall()
    ]

    # Multi-party / unnamed meetings identified
    mt_rows = c.execute(
        r"""
        SELECT m.id, m.filename, m.recorded_at, m.duration_sec, m.diarize_method,
               (SELECT COUNT(*) FROM asset_turns t WHERE t.asset_id=m.id) AS turns_count
        FROM media_assets m
        WHERE m.diarize_status='done'
          AND (m.filename LIKE '腾讯会议%' OR m.filename LIKE '微信录音 语音通话%' OR m.filename LIKE '微信录音\_%' ESCAPE '\' OR m.filename LIKE '标准录音%' OR m.filename LIKE '现场录音%')
        ORDER BY m.duration_sec DESC
        LIMIT 30
        """
    ).fetchall()
    meetings_sample = []
    meetings_with_known = 0
    all_mt_ids = [
        r[0] for r in c.execute(
            r"""
            SELECT m.id FROM media_assets m
            WHERE m.diarize_status='done'
              AND (m.filename LIKE '腾讯会议%' OR m.filename LIKE '微信录音 语音通话%' OR m.filename LIKE '微信录音\_%' ESCAPE '\' OR m.filename LIKE '标准录音%' OR m.filename LIKE '现场录音%')
            """
        ).fetchall()
    ]
    for mid in all_mt_ids:
        cnt_known = c.execute(
            "SELECT COUNT(*) FROM asset_speakers WHERE asset_id=? AND is_self=0 AND person_id NOT LIKE 'spk-unk%' AND person_id != 'spk-unknown'",
            (mid,),
        ).fetchone()[0]
        if cnt_known > 0:
            meetings_with_known += 1

    for mr in mt_rows[:15]:
        sps = [
            dict(s) for s in c.execute(
                "SELECT person_id, speaker_label, is_self, talk_sec, talk_ratio, avg_similarity FROM asset_speakers WHERE asset_id=? ORDER BY talk_sec DESC",
                (mr["id"],),
            ).fetchall()
        ]
        turns = [
            dict(t) for t in c.execute(
                "SELECT start_sec, end_sec, speaker_label, is_self, similarity, text FROM asset_turns WHERE asset_id=? AND length(text)>6 ORDER BY turn_idx ASC LIMIT 4",
                (mr["id"],),
            ).fetchall()
        ]
        meetings_sample.append({
            "asset_id": mr["id"], "filename": mr["filename"], "recorded_at": mr["recorded_at"],
            "duration_sec": mr["duration_sec"], "turns_count": mr["turns_count"],
            "speakers": sps, "sample_turns": turns,
        })

    todos_role = [
        dict(r) for r in c.execute(
            "SELECT COALESCE(NULLIF(owner_role,''), 'me') AS role, done, COUNT(*) AS cnt FROM todos GROUP BY role, done"
        ).fetchall()
    ]

    # Yearly communication & speaking balance trend
    by_year = [
        dict(r) for r in c.execute(
            """
            SELECT substr(m.recorded_at, 1, 4) AS yr,
                   COUNT(DISTINCT m.id) AS calls,
                   ROUND(SUM(COALESCE(m.duration_sec, 0)) / 3600.0, 1) AS audio_hours,
                   ROUND(COALESCE((
                       SELECT SUM(s.talk_sec) FROM asset_speakers s
                       JOIN media_assets m2 ON m2.id=s.asset_id
                       WHERE s.is_self=1 AND substr(m2.recorded_at,1,4)=substr(m.recorded_at,1,4)
                   ), 0) / 3600.0, 2) AS self_hours,
                   ROUND(COALESCE((
                       SELECT SUM(s.talk_sec) FROM asset_speakers s
                       JOIN media_assets m2 ON m2.id=s.asset_id
                       WHERE s.is_self=0 AND substr(m2.recorded_at,1,4)=substr(m.recorded_at,1,4)
                   ), 0) / 3600.0, 2) AS other_hours
            FROM media_assets m
            WHERE m.recorded_at >= '2018' AND m.recorded_at <= '2030'
            GROUP BY yr
            ORDER BY yr ASC
            """
        ).fetchall()
    ]

    # Channel breakdown (WeChat / Phone / Tencent Meeting / Field)
    by_channel = [
        dict(r) for r in c.execute(
            """
            SELECT CASE
                     WHEN m.filename LIKE '腾讯会议%' THEN '腾讯会议'
                     WHEN m.filename LIKE '微信录音%' OR m.filename LIKE '微信-%' THEN '微信通话'
                     WHEN m.filename LIKE '现场录音%' OR m.filename LIKE '标准录音%' OR m.filename LIKE 'mic-%' THEN '现场与标准录音'
                     ELSE '手机电话通话'
                   END AS channel,
                   COUNT(*) AS calls,
                   ROUND(SUM(COALESCE(m.duration_sec, 0)) / 3600.0, 1) AS audio_hours
            FROM media_assets m
            GROUP BY channel
            ORDER BY calls DESC
            """
        ).fetchall()
    ]

    # Tencent Meetings specifically where known colleagues were identified by voiceprint
    tm_rows = c.execute(
        """
        SELECT m.id, m.filename, m.recorded_at, m.duration_sec, m.diarize_method,
               (SELECT COUNT(*) FROM asset_turns t WHERE t.asset_id=m.id) AS turns_count
        FROM media_assets m
        WHERE m.diarize_status='done' AND m.filename LIKE '腾讯会议%'
        ORDER BY m.recorded_at DESC
        """
    ).fetchall()
    tencent_meetings_identified = []
    for mr in tm_rows:
        sps = [
            dict(s) for s in c.execute(
                "SELECT person_id, speaker_label, is_self, talk_sec, talk_ratio, avg_similarity FROM asset_speakers WHERE asset_id=? ORDER BY talk_sec DESC",
                (mr["id"],),
            ).fetchall()
        ]
        known_others = [s for s in sps if not s["is_self"] and not str(s["person_id"]).startswith("spk-unk")]
        if known_others:
            tencent_meetings_identified.append({
                "asset_id": mr["id"], "filename": mr["filename"], "recorded_at": mr["recorded_at"],
                "duration_sec": mr["duration_sec"], "method": mr["diarize_method"],
                "turns_count": mr["turns_count"], "speakers": sps,
            })

    # High-confidence voiceprint similarity discoveries (multi-sample named profiles >= 0.80)
    import math
    vp_rows = c.execute(
        "SELECT id, display_name, embeddings_json, sample_count FROM people WHERE is_self=0 AND embeddings_json!='[]' AND sample_count>=2"
    ).fetchall()
    norm_vecs = []
    for vr in vp_rows:
        try:
            embs = json.loads(vr["embeddings_json"] or "[]")
            if not embs:
                continue
            v = embs[0]["vec"] if isinstance(embs[0], dict) else embs[0]
            nm = math.sqrt(sum(float(x) * float(x) for x in v)) or 1.0
            norm_vecs.append((vr["display_name"], int(vr["sample_count"] or 0), [float(x) / nm for x in v]))
        except Exception:
            continue
    suggested_merges = []
    for i in range(len(norm_vecs)):
        n1, s1, v1 = norm_vecs[i]
        for j in range(i + 1, len(norm_vecs)):
            n2, s2, v2 = norm_vecs[j]
            dot = sum(a * b for a, b in zip(v1, v2))
            if dot >= 0.80:
                suggested_merges.append({"person_a": n1, "samples_a": s1, "person_b": n2, "samples_b": s2, "cosine": round(dot, 3)})
    suggested_merges.sort(key=lambda x: -x["cosine"])

    report = {
        "corpus": {
            "total_assets": tot_assets,
            "total_gb": round(tot_bytes / 1073741824.0, 2),
            "total_audio_hours": round(tot_dur / 3600.0, 1),
            "diarize_by_status": {r[0]: r[1] for r in diar_by_status},
            "diarize_by_method": {r[0]: r[1] for r in diar_by_method},
        },
        "voiceprints": {
            "people_total": p_tot,
            "enrolled_voiceprints": p_vp,
            "family_contacts": p_fam,
            "self": dict(self_row) if self_row else None,
            "turns_total": turns_tot,
            "turns_assets": turns_assets,
            "multiparty_total_diarized": len(all_mt_ids),
            "multiparty_with_identified_contacts": meetings_with_known,
            "tencent_meetings_total_diarized": len(tm_rows),
            "tencent_meetings_with_known_colleagues": len(tencent_meetings_identified),
        },
        "todos_by_role": todos_role,
        "by_year": by_year,
        "by_channel": by_channel,
        "top_contacts_by_duration": top_contacts,
        "top_contacts_by_calls": top_by_calls,
        "listen_heavy_contacts": listen_heavy,
        "speak_heavy_contacts": speak_heavy,
        "meetings_sample": meetings_sample,
        "tencent_meetings_identified": tencent_meetings_identified[:20],
        "suggested_merges": suggested_merges[:12],
    }
    if report["voiceprints"]["self"]:
        report["voiceprints"]["self"].pop("embeddings_json", None)
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
