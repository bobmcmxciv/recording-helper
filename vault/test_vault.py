#!/usr/bin/env python3
"""Contract tests for vault/server.py: chunked upload, SHA-256 verification, dedup,
lease expiry reclaim, primary/secondary GPU priority scheduling, and event/todo lifecycle."""
import hashlib
import io
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import server as vs


class VaultServerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = vs.VaultDB(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def test_chunked_upload_dedup_and_sha_check(self):
        payload = b"RIFF" + b"A" * 600_000
        sha = hashlib.sha256(payload).hexdigest()
        init = self.db.init_chunked_upload({
            "sha256": sha, "filename": "meeting.wav", "sizeBytes": len(payload),
            "chunkSize": 300_000, "device": "OPPO-X9",
        })
        self.assertFalse(init["dedup"])
        uid = init["uploadId"]
        self.assertEqual(init["totalChunks"], 3)

        # Upload chunks out of order and verify resume state
        self.db.write_chunk(uid, 2, io.BytesIO(payload[600_000:]), len(payload) - 600_000)
        self.db.write_chunk(uid, 0, io.BytesIO(payload[:300_000]), 300_000)
        resumed = self.db.init_chunked_upload({
            "sha256": sha, "filename": "meeting.wav", "sizeBytes": len(payload),
            "chunkSize": 300_000, "device": "OPPO-X9",
        })
        self.assertEqual(resumed["uploadId"], uid)
        self.assertEqual(resumed["receivedChunks"], [0, 2])

        self.db.write_chunk(uid, 1, io.BytesIO(payload[300_000:600_000]), 300_000)
        committed = self.db.commit_chunked_upload(uid)
        self.assertFalse(committed["dedup"])
        self.assertTrue(committed["assetId"].startswith("ast-"))

        # Second init must dedup immediately
        dup = self.db.init_chunked_upload({
            "sha256": sha, "filename": "meeting.wav", "sizeBytes": len(payload), "device": "OPPO-X9",
        })
        self.assertTrue(dup["dedup"])
        self.assertEqual(dup["assetId"], committed["assetId"])

    def test_primary_secondary_priority_and_lease_reclaim(self):
        # Register healthy idle primary (gpu-primary)
        self.db.worker_heartbeat({
            "workerId": "primary@gpu-primary", "host": "gpu-primary", "gpuName": "RTX 3080",
            "vramMb": 20480, "role": "primary", "status": "idle",
        })
        # Upload one audio file
        raw = b"test-audio-bytes-for-scheduling"
        tmpf = Path(self.tmp.name) / "a.m4a"
        tmpf.write_bytes(raw)
        self.db.register_audio_file(tmpf, hashlib.sha256(raw).hexdigest(), "a.m4a", len(raw), "iPhone")

        # Secondary (gpu-secondary) must defer when healthy primary is idle and only 1 fresh job exists
        sec_claim = self.db.claim_job({
            "workerId": "secondary@gpu-secondary", "host": "gpu-secondary", "gpuName": "RTX 4070", "role": "secondary",
        })
        self.assertIsNone(sec_claim["job"])
        self.assertEqual(sec_claim.get("reason"), "primary_available")

        # Primary (gpu-primary) claims the job
        pri_claim = self.db.claim_job({
            "workerId": "primary@gpu-primary", "host": "gpu-primary", "gpuName": "RTX 3080", "role": "primary", "leaseSeconds": 60,
        })
        self.assertIsNotNone(pri_claim["job"])
        jid = pri_claim["job"]["jobId"]

        # Simulate expired lease -> secondary can reclaim
        with self.db.lock:
            conn = self.db._connect()
            conn.execute("UPDATE gpu_jobs SET lease_until=?, created_at=? WHERE id=?", (time.time() - 10, time.time() - 120, jid))
            conn.execute("UPDATE workers SET last_seen=? WHERE worker_id='primary@gpu-primary'", (time.time() - 120,))
            conn.commit()
            conn.close()

        reclaimed = self.db.claim_job({
            "workerId": "secondary@gpu-secondary", "host": "gpu-secondary", "gpuName": "RTX 4070", "role": "secondary",
        })
        self.assertIsNotNone(reclaimed["job"])
        self.assertEqual(reclaimed["job"]["jobId"], jid)

        # Complete job & verify superseding + todo toggle + ECS pull
        res = self.db.complete_job(jid, {
            "workerId": "secondary@gpu-secondary",
            "text": "æˆ‘ä»¬æŠŠä¸Šçº¿æ”¹æœŸåˆ°ä¸‹å‘¨äºŒã€‚",
            "summary": "ä¸Šçº¿æ”¹æœŸåˆ°ä¸‹å‘¨äºŒ",
            "event": {"title": "ä¸Šçº¿æŽ’æœŸ", "consensus": "æ”¹æœŸåˆ°ä¸‹å‘¨äºŒ", "people": ["王工"], "timeSec": 12.5},
            "todos": [{"title": "å‡†å¤‡ä¸‹å‘¨äºŒä¸Šçº¿æ¸…å•", "owner": "æœ¬äºº", "due": "å‘¨ä¸€", "quote": "ä¸‹å‘¨äºŒä¸Šçº¿", "timeSec": 12.5}],
        })
        self.assertTrue(res["ok"])
        state = self.db.workbench_state()
        self.assertEqual(len(state["events"]), 1)
        tid = state["events"][0]["todos"][0]["id"]
        self.db.toggle_todo(tid, True)
        self.assertTrue(self.db.workbench_state()["events"][0]["todos"][0]["done"])



    def test_repolish_uses_transcript_when_raw_empty_and_delete_cleans_event(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            db = vs.VaultDB(Path(td))
            tmp = Path(td) / "a.wav"
            tmp.write_bytes(b"RIFF" + b"0" * 10000)
            reg = db.register_audio_file(
                temp_path=tmp, sha256=hashlib.sha256(b"RIFF" + b"0" * 10000).hexdigest(),
                filename="test_meeting.wav", size_bytes=10004, device="OPPO", source="auto",
            )
            aid = reg["assetId"]
            job = db.claim_job({"workerId": "primary@gpu-primary", "host": "gpu-primary", "gpuName": "RTX 3080", "role": "primary"})["job"]
            db.complete_job(job["jobId"], {
                "workerId": "primary@gpu-primary",
                "text": "通过三个月试运行完成最终验收。",
                "summary": "试运行验收",
                "event": {"title": "试运行验收", "consensus": "三个月后验收", "people": ["本人"]},
                "todos": [{"title": "准备验收材料", "owner": "本人"}],
            })
            # Simulate legacy row where raw_transcript is empty string ''
            conn = db._connect()
            conn.execute("UPDATE media_assets SET raw_transcript='' WHERE id=?", (aid,))
            conn.commit()
            conn.close()

            rep = db.repolish_assets(reset_events=True)
            self.assertEqual(rep["queuedCount"], 1)
            rep_job = db.claim_job({"workerId": "primary@gpu-primary", "host": "gpu-primary", "gpuName": "RTX 3080", "role": "primary"})["job"]
            self.assertEqual(rep_job["jobType"], "repolish")
            self.assertIn("试运行", rep_job["existingTranscript"])

            db.complete_job(rep_job["jobId"], {
                "workerId": "primary@gpu-primary",
                "text": "通过三个月试运行，完成最终验收。",
                "rawText": rep_job["existingTranscript"],
                "polished": True,
                "summary": "三个月试运行后完成最终验收",
                "event": {"title": "系统试运行与验收", "consensus": "三个月试运行后完成验收", "people": ["本人"]},
                "todos": [{"title": "准备最终验收材料", "owner": "本人"}],
            })
            st = db.workbench_state()
            self.assertEqual(len(st["events"]), 1)
            self.assertTrue(st["events"][0]["timeline"][0]["polished"])

            db.delete_asset(aid)
            st2 = db.workbench_state()
            self.assertEqual(len(st2["events"]), 0)


    def test_bulk_tar_ingest_and_dedup(self) -> None:
        import io, tarfile
        with tempfile.TemporaryDirectory() as td:
            from server import VaultDB
            db = VaultDB(Path(td))
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w") as tf:
                payload = b"RIFF" + b"0" * 512
                info = tarfile.TarInfo("rec_20261201_090203.wav")
                info.size = len(payload)
                tf.addfile(info, io.BytesIO(payload))
                bad = tarfile.TarInfo("empty.m4a")
                bad.size = 4824
                tf.addfile(bad, io.BytesIO(b"x" * 4824))
            buf.seek(0)
            r1 = db.ingest_tar_stream(buf, device="TestPhone", source="bulk-tar")
            self.assertEqual(r1["uploaded"], 1)
            self.assertEqual(r1["skipped"], 1)
            buf.seek(0)
            r2 = db.ingest_tar_stream(buf, device="TestPhone", source="bulk-tar")
            self.assertEqual(r2["uploaded"], 0)
            self.assertEqual(r2["dedup"], 1)

    def test_voiceprint_people_diarization_and_ecs_privacy(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            db = vs.VaultDB(Path(td))
            tmp = Path(td) / "wx.aac"
            tmp.write_bytes(b"ADIF" + b"1" * 4096)
            reg = db.register_audio_file(
                temp_path=tmp, sha256=hashlib.sha256(b"ADIF" + b"1" * 4096).hexdigest(),
                filename="微信录音 李华_20261201100000.aac", size_bytes=4100, device="Redmi", source="auto",
            )
            aid = reg["assetId"]
            job = db.claim_job({"workerId": "secondary@gpu-secondary", "host": "gpu-secondary", "gpuName": "RTX 2060", "role": "secondary"})["job"]
            db.complete_job(job["jobId"], {
                "workerId": "secondary@gpu-secondary",
                "text": "我明天把报价发给你，你周三前把方案发给我。",
                "summary": "确认报价和方案交付节点",
                "durationSec": 120.0,
                "event": {"title": "报价与方案对齐", "consensus": "明天发报价，周三收方案", "people": ["李华", "本人"]},
                "todos": [
                    {"title": "明天把报价发给李华", "owner": "本人"},
                    {"title": "请李华周三前把方案发给我", "owner": "本人", "quote": "你周三前把方案发给我"},
                ],
            })
            vec_me = [0.1] * 192
            vec_wx = [0.2] * 192
            up = db.upsert_people_batch([
                {"id": "spk-me", "displayName": "张明", "isSelf": True, "roleTag": "本人", "embeddings": [{"channel": "wechat", "vec": vec_me}], "sampleCount": 20, "sampleDurationSec": 300.0},
                {"id": "spk-wxl", "displayName": "李华", "isSelf": False, "aliases": ["李华(01000009)"], "phones": ["01000009"], "embeddings": [{"channel": "wechat", "vec": vec_wx}], "sampleCount": 12, "sampleDurationSec": 180.0},
            ])
            self.assertEqual(up["upserted"], 2)
            di = db.upsert_diarization_batch([{
                "assetId": aid,
                "method": "stereo-split",
                "durationSec": 120.0,
                "speakers": [
                    {"personId": "spk-me", "label": "张明", "isSelf": True, "channel": "R", "talkSec": 50.0, "turnCount": 5, "talkRatio": 0.45, "avgSimilarity": 0.88},
                    {"personId": "spk-wxl", "label": "李华", "isSelf": False, "channel": "L", "talkSec": 60.0, "turnCount": 6, "talkRatio": 0.55, "avgSimilarity": 0.84},
                ],
                "turns": [
                    {"startSec": 0.0, "endSec": 12.0, "personId": "spk-me", "label": "张明", "isSelf": True, "similarity": 0.88, "text": "我明天把报价发给你"},
                    {"startSec": 12.5, "endSec": 25.0, "personId": "spk-wxl", "label": "李华", "isSelf": False, "similarity": 0.84, "text": "好，我周三前把方案发给你"},
                ],
            }])
            self.assertEqual(di["updated"], 1)
            self.assertEqual(di["turnsSaved"], 2)
            rec = db.recompute_people_stats()
            self.assertEqual(rec["myTodos"], 1)
            self.assertEqual(rec["otherTodos"], 1)

            # Verify ECS push never leaks raw voiceprint embeddings and named WeChat call is NOT misclassified as unnamed meeting
            push = db.build_ecs_push_payload()
            self.assertEqual(push["voiceprintStats"]["enrolledVoiceprints"], 2)
            self.assertEqual(push["voiceprintStats"]["diarizedAssets"], 1)
            self.assertEqual(push["voiceprintStats"]["meetingsIdentified"], 0)
            self.assertEqual(len(push["meetings"]), 0)
            for p in push["people"]:
                self.assertNotIn("embeddings", p)
                self.assertNotIn("embeddings_json", p)
            # Verify unnamed WeChat call IS classified into meetings
            tmp2 = Path(td) / "wx_unnamed.aac"
            tmp2.write_bytes(b"ADIF" + b"2" * 4096)
            reg2 = db.register_audio_file(
                temp_path=tmp2, sha256=hashlib.sha256(b"ADIF" + b"2" * 4096).hexdigest(),
                filename="微信录音_20261201110000.aac", size_bytes=4100, device="Redmi", source="auto",
            )
            db.upsert_diarization_batch([{
                "assetId": reg2["assetId"],
                "method": "multiparty-cluster",
                "durationSec": 60.0,
                "speakers": [
                    {"personId": "spk-me", "label": "张明", "isSelf": True, "talkSec": 30.0, "talkRatio": 0.5, "avgSimilarity": 0.85},
                    {"personId": "spk-wxl", "label": "李华", "isSelf": False, "talkSec": 30.0, "talkRatio": 0.5, "avgSimilarity": 0.78},
                ],
            }])
            st_after = db.workbench_state()
            self.assertEqual(st_after["voiceprintStats"]["meetingsIdentified"], 1)
            self.assertEqual(len(st_after["meetings"]), 1)
            # Verify Android-compatible export contains vectors
            exp = db.get_voiceprints_export()
            self.assertEqual(exp["count"], 2)
            self.assertEqual(len(exp["library"]["李华"][0]), 192)
            # Verify person detail & turns API
            det = db.get_person_detail("spk-wxl")
            self.assertEqual(det["person"]["totalCalls"], 1)
            self.assertAlmostEqual(det["person"]["selfTalkSec"], 50.0, places=1)
            self.assertAlmostEqual(det["person"]["otherTalkSec"], 60.0, places=1)
            turns = db.get_asset_turns(aid)
            self.assertEqual(len(turns["turns"]), 2)



    def test_init_chunked_upload_dedups_oversized_archived_asset_before_size_limit(self) -> None:
        raw = b"ID3" + b"X" * 8192
        sha = hashlib.sha256(raw).hexdigest()
        tmp = Path(self.tmp.name) / "oversized_call.mp3"
        tmp.write_bytes(raw)
        oversized = 3_381_639_587  # > MAX_SINGLE_UPLOAD (2 GiB), archived earlier via bulk-tar
        reg = self.db.register_audio_file(
            temp_path=tmp, sha256=sha, filename="call_20261202153934.mp3",
            size_bytes=oversized, device="Android-Device", source="adb-bulk-tar",
        )
        # Already-archived >2 GiB recording must return dedup=True instead of raising invalid sizeBytes (HTTP 400)
        res = self.db.init_chunked_upload({
            "sha256": sha,
            "filename": "call_20261202153934.mp3",
            "sizeBytes": oversized,
            "chunkSize": vs.DEFAULT_CHUNK_SIZE,
            "device": "Android-Device",
            "source": "auto-scan",
        })
        self.assertTrue(res["dedup"])
        self.assertEqual(res["assetId"], reg["assetId"])

        # Unarchived >2 GiB upload must still be rejected by MAX_SINGLE_UPLOAD
        unarchived_sha = "f" * 64
        with self.assertRaisesRegex(ValueError, "invalid sizeBytes"):
            self.db.init_chunked_upload({
                "sha256": unarchived_sha,
                "filename": "unarchived_huge.wav",
                "sizeBytes": oversized,
                "device": "Android-Device",
            })

if __name__ == "__main__":
    unittest.main()

