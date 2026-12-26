#!/usr/bin/env python3
"""Reusable SHA-256 deduplicated importer for self-hosted Recording Helper Vault.

Supports three sources:
  1. --local-dir <dir>              : recursively import historical audio files from any PC/NAS folder
  2. --iphone-udid <udid>           : import audio from a USB-connected iPhone via macOS xcrun devicectl
  3. --adb-serial <id> --remote-dir : import valid audio from an Android device via ADB (newest-first,
                                      automatically skipping <8KB corrupted containers and active recordings)
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

AUDIO_EXTS = {".wav", ".m4a", ".mp3", ".aac", ".amr", ".ogg", ".flac", ".opus", ".mp4"}
CHUNK_SIZE = 8 * 1024 * 1024
MIN_BYTES = 8 * 1024


def sha256_file(path: Path) -> tuple[str, int]:
    h = hashlib.sha256()
    total = 0
    with path.open("rb") as f:
        while True:
            buf = f.read(1024 * 1024)
            if not buf:
                break
            h.update(buf)
            total += len(buf)
    return h.hexdigest(), total


def http_json(url: str, token: str, body: dict | None = None, method: str = "POST", timeout: int = 60) -> dict:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"X-Auth-Token": token, "Connection": "close"}
    if data is not None:
        headers["Content-Type"] = "application/json; charset=utf-8"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def pick_server(servers: list[str]) -> str:
    for s in servers:
        base = s.strip().rstrip("/")
        if not base:
            continue
        try:
            with urllib.request.urlopen(f"{base}/api/vault/health", timeout=4) as r:
                if r.status == 200:
                    return base
        except Exception:
            continue
    raise RuntimeError(f"No reachable rh-vault server among: {servers}")


def infer_recorded_at(path: Path, fallback_ts: float | None = None) -> str:
    name = path.name
    m = re.search(r"(20\d{2})[-_]?(\d{2})[-_]?(\d{2})[ _T-]?(\d{2})[:-]?(\d{2})[:-]?(\d{2})", name)
    if m:
        y, mo, d, H, M, S = [int(x) for x in m.groups()]
        try:
            dt = datetime.datetime(y, mo, d, H, M, S)
            return dt.strftime("%Y-%m-%dT%H:%M:%S+08:00")
        except ValueError:
            pass
    m2 = re.search(r"mic-(\d{10})-", name)
    if m2:
        try:
            ts = int(m2.group(1))
            return datetime.datetime.utcfromtimestamp(ts).strftime("%Y-%m-%dT%H:%M:%SZ")
        except Exception:
            pass
    ts = fallback_ts if fallback_ts is not None else path.stat().st_mtime
    return datetime.datetime.utcfromtimestamp(ts).strftime("%Y-%m-%dT%H:%M:%SZ")


def upload_file(server: str, token: str, path: Path, device: str, source: str, recorded_at: str | None = None) -> str:
    sha, size = sha256_file(path)
    if size < MIN_BYTES:
        return f"skip_small({size}B)"
    rec_at = recorded_at or infer_recorded_at(path)
    init = http_json(
        f"{server}/api/vault/uploads/init",
        token,
        {
            "sha256": sha,
            "filename": path.name,
            "sizeBytes": size,
            "chunkSize": CHUNK_SIZE,
            "device": device,
            "source": source,
            "recordedAt": rec_at,
        },
    )
    if init.get("dedup"):
        return f"dedup({init.get('assetId')})"
    uid = init["uploadId"]
    total_chunks = int(init["totalChunks"])
    csize = int(init.get("chunkSize") or CHUNK_SIZE)
    received = set(init.get("receivedChunks") or [])
    with path.open("rb") as f:
        for idx in range(total_chunks):
            if idx in received:
                continue
            f.seek(idx * csize)
            chunk = f.read(csize)
            req = urllib.request.Request(
                f"{server}/api/vault/uploads/{uid}/chunk/{idx}",
                data=chunk,
                headers={
                    "X-Auth-Token": token,
                    "Content-Type": "application/octet-stream",
                    "Connection": "close",
                },
                method="PUT",
            )
            with urllib.request.urlopen(req, timeout=180) as r:
                r.read()
    commit = http_json(f"{server}/api/vault/uploads/{uid}/commit", token, {})
    return f"uploaded({commit.get('assetId')},{size/1048576:.2f}MB)"


def import_iphone_usb(server: str, token: str, udid: str, bundle_id: str, device_label: str, dry_run: bool) -> dict:
    subdir = "Library/Application Support/RecordingHelper/Audio"
    res = subprocess.run(
        [
            "xcrun", "devicectl", "device", "info", "files",
            "--device", udid,
            "--domain-type", "appDataContainer",
            "--domain-identifier", bundle_id,
            "--subdirectory", subdir,
        ],
        capture_output=True, text=True, check=True,
    )
    names = []
    for line in res.stdout.splitlines():
        line = line.strip()
        if not line or line.startswith("Name") or line.startswith("---") or line.endswith("files:"):
            continue
        fname = line.split()[0]
        if Path(fname).suffix.lower() in AUDIO_EXTS:
            names.append(fname)
    stats = {"found": len(names), "uploaded": 0, "dedup": 0, "skipped": 0, "failed": 0, "items": []}
    with tempfile.TemporaryDirectory(prefix="rh-iphone-usb-") as td:
        for fname in sorted(names):
            if dry_run:
                print(f"[DRY-RUN iPhone USB] {fname}")
                continue
            dst = Path(td) / fname
            try:
                subprocess.run(
                    [
                        "xcrun", "devicectl", "device", "copy", "from",
                        "--device", udid,
                        "--domain-type", "appDataContainer",
                        "--domain-identifier", bundle_id,
                        "--source", f"{subdir}/{fname}",
                        "--destination", str(dst),
                    ],
                    capture_output=True, text=True, check=True,
                )
                status = upload_file(server, token, dst, device_label, "iphone-usb")
                print(f"[iPhone USB] {fname} -> {status}", flush=True)
                stats["items"].append({"file": fname, "result": status})
                if status.startswith("uploaded"):
                    stats["uploaded"] += 1
                elif status.startswith("dedup"):
                    stats["dedup"] += 1
                else:
                    stats["skipped"] += 1
            except Exception as e:
                print(f"[iPhone USB ERROR] {fname}: {e}", flush=True)
                stats["failed"] += 1
            finally:
                dst.unlink(missing_ok=True)
    return stats


def import_adb_dir(
    server: str,
    token: str,
    adb_bin: str,
    serial: str,
    remote_dir: str,
    device_label: str,
    limit: int,
    since_days: int,
    max_mb: int,
    dry_run: bool,
) -> dict:
    # List files with mtime epoch and size using Android toybox stat/find
    cmd = (
        f'find "{remote_dir}" -type f -size +{MIN_BYTES}c '
        r'-exec stat -c "%Y %s %n" {} + 2>/dev/null | sort -rn'
    )
    res = subprocess.run([adb_bin, "-s", serial, "shell", cmd], capture_output=True, text=True, check=True)
    now = time.time()
    cutoff = now - since_days * 86400 if since_days > 0 else 0
    max_bytes = max_mb * 1024 * 1024 if max_mb > 0 else 0
    candidates = []
    for line in res.stdout.splitlines():
        parts = line.strip().split(" ", 2)
        if len(parts) < 3:
            continue
        try:
            mtime = int(parts[0])
            size = int(parts[1])
            rpath = parts[2].strip()
        except ValueError:
            continue
        if Path(rpath).suffix.lower() not in AUDIO_EXTS:
            continue
        if now - mtime < 60:
            # Skip actively written / stuck recorder files
            print(f"[ADB SKIP ACTIVE] {rpath} (mtime {int(now - mtime)}s ago, {size/1048576:.1f}MB)", flush=True)
            continue
        if max_bytes and size > max_bytes:
            print(f"[ADB SKIP TOO LARGE] {rpath} ({size/1048576:.1f}MB > {max_mb}MB)", flush=True)
            continue
        if cutoff and mtime < cutoff:
            continue
        candidates.append((mtime, size, rpath))
    if limit > 0:
        candidates = candidates[:limit]

    stats = {"found": len(candidates), "uploaded": 0, "dedup": 0, "skipped": 0, "failed": 0, "items": []}
    with tempfile.TemporaryDirectory(prefix="rh-adb-import-") as td:
        for mtime, size, rpath in candidates:
            fname = Path(rpath).name
            if dry_run:
                print(f"[DRY-RUN ADB] {fname} ({size/1048576:.2f}MB)")
                continue
            dst = Path(td) / fname
            try:
                subprocess.run([adb_bin, "-s", serial, "pull", rpath, str(dst)], capture_output=True, text=True, check=True)
                rec_at = infer_recorded_at(dst, fallback_ts=float(mtime))
                status = upload_file(server, token, dst, device_label, "adb-history", recorded_at=rec_at)
                print(f"[ADB {device_label}] {fname} ({size/1048576:.2f}MB) -> {status}", flush=True)
                stats["items"].append({"file": fname, "result": status})
                if status.startswith("uploaded"):
                    stats["uploaded"] += 1
                elif status.startswith("dedup"):
                    stats["dedup"] += 1
                else:
                    stats["skipped"] += 1
            except Exception as e:
                print(f"[ADB ERROR] {fname}: {e}", flush=True)
                stats["failed"] += 1
            finally:
                dst.unlink(missing_ok=True)
    return stats


def import_local_dir(server: str, token: str, local_dir: Path, device_label: str, limit: int, since_days: int, dry_run: bool) -> dict:
    now = time.time()
    cutoff = now - since_days * 86400 if since_days > 0 else 0
    files = []
    for p in local_dir.rglob("*"):
        if not p.is_file() or p.suffix.lower() not in AUDIO_EXTS:
            continue
        st = p.stat()
        if st.st_size < MIN_BYTES or (now - st.st_mtime < 30):
            continue
        if cutoff and st.st_mtime < cutoff:
            continue
        files.append((st.st_mtime, p))
    files.sort(key=lambda x: x[0], reverse=True)
    if limit > 0:
        files = files[:limit]
    stats = {"found": len(files), "uploaded": 0, "dedup": 0, "skipped": 0, "failed": 0, "items": []}
    for _, p in files:
        if dry_run:
            print(f"[DRY-RUN LOCAL] {p}")
            continue
        try:
            status = upload_file(server, token, p, device_label, "local-history")
            print(f"[LOCAL] {p.name} -> {status}", flush=True)
            stats["items"].append({"file": p.name, "result": status})
            if status.startswith("uploaded"):
                stats["uploaded"] += 1
            elif status.startswith("dedup"):
                stats["dedup"] += 1
            else:
                stats["skipped"] += 1
        except Exception as e:
            print(f"[LOCAL ERROR] {p.name}: {e}", flush=True)
            stats["failed"] += 1
    return stats


def main() -> None:
    ap = argparse.ArgumentParser(description="Import historical recordings into self-hosted Recording Helper Vault")
    ap.add_argument("--server", default=os.environ.get("RH_VAULT_SERVER", "http://127.0.0.1:8792"))
    ap.add_argument("--fallback-server", default=os.environ.get("RH_VAULT_FALLBACK", ""))
    ap.add_argument("--token", default=os.environ.get("RH_VAULT_TOKEN", ""))
    ap.add_argument("--token-file", default=os.environ.get("RH_VAULT_TOKEN_FILE", ""))
    ap.add_argument("--device-label", default="")
    ap.add_argument("--iphone-udid", default="")
    ap.add_argument("--bundle-id", default=os.environ.get("RH_IOS_BUNDLE_ID", "com.example.recordinghelper"))
    ap.add_argument("--adb-bin", default=os.environ.get("ADB_BIN") or shutil.which("adb") or "adb")
    ap.add_argument("--adb-serial", default="")
    ap.add_argument("--remote-dir", default="")
    ap.add_argument("--local-dir", default="")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--since-days", type=int, default=0)
    ap.add_argument("--max-mb", type=int, default=350)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    token = args.token.strip()
    if not token and args.token_file:
        token = Path(args.token_file).read_text(encoding="utf-8").strip()
    if not token and not args.dry_run:
        ap.error("Provide --token or --token-file")

    server = args.server.rstrip("/") if args.dry_run else pick_server([args.server, args.fallback_server])
    print(f"[importer] server={server}", flush=True)

    if args.iphone_udid:
        res = import_iphone_usb(server, token, args.iphone_udid, args.bundle_id, args.device_label or "iPhone-17-Pro-Max", args.dry_run)
    elif args.adb_serial and args.remote_dir:
        res = import_adb_dir(
            server, token, args.adb_bin, args.adb_serial, args.remote_dir,
            args.device_label or f"Android-{args.adb_serial}", args.limit, args.since_days, args.max_mb, args.dry_run,
        )
    elif args.local_dir:
        res = import_local_dir(server, token, Path(args.local_dir), args.device_label or "Local-Archive", args.limit, args.since_days, args.dry_run)
    else:
        ap.error("Specify one of: --iphone-udid, --adb-serial + --remote-dir, or --local-dir")

    print("SUMMARY:", json.dumps({k: v for k, v in res.items() if k != "items"}, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
