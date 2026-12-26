'use strict';
const path = require('node:path');
const crypto = require('node:crypto');
const { DatabaseSync } = require('node:sqlite');

let db = null;

function utcNow() {
  return new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
}

function fmtClock(sec) {
  const s = Math.max(0, Math.floor(Number(sec) || 0));
  if (s >= 3600) {
    return `${Math.floor(s / 3600)}:${String(Math.floor((s % 3600) / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`;
  }
  return `${String(Math.floor(s / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`;
}

function init(dataDir) {
  const dbPath = path.join(dataDir, 'vault-mirror.sqlite');
  db = new DatabaseSync(dbPath);
  db.exec(`
    PRAGMA journal_mode=WAL;
    CREATE TABLE IF NOT EXISTS mirror_assets (
      id TEXT PRIMARY KEY,
      sha256 TEXT,
      filename TEXT NOT NULL,
      size_bytes INTEGER DEFAULT 0,
      duration_sec REAL,
      device TEXT DEFAULT '',
      recorded_at TEXT,
      status TEXT DEFAULT 'ready',
      transcript TEXT DEFAULT '',
      summary TEXT DEFAULT '',
      worker_name TEXT DEFAULT '',
      updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS mirror_events (
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      project TEXT DEFAULT '',
      status TEXT DEFAULT 'active',
      consensus TEXT DEFAULT '',
      people_json TEXT DEFAULT '[]',
      created_at TEXT,
      updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS mirror_timeline (
      id TEXT PRIMARY KEY,
      event_id TEXT NOT NULL,
      asset_id TEXT,
      recording_title TEXT NOT NULL,
      device TEXT DEFAULT '',
      worker_name TEXT DEFAULT '',
      tag TEXT DEFAULT '最新口径',
      content TEXT NOT NULL,
      time_sec REAL DEFAULT 0,
      occurred_at TEXT,
      superseded INTEGER DEFAULT 0,
      superseded_by TEXT,
      override_note TEXT DEFAULT '',
      created_at TEXT
    );
    CREATE TABLE IF NOT EXISTS mirror_todos (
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
      done INTEGER DEFAULT 0,
      done_at TEXT,
      source_origin TEXT DEFAULT 'nas',
      created_at TEXT,
      updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS mirror_workers (
      worker_id TEXT PRIMARY KEY,
      host TEXT,
      gpu_name TEXT,
      vram_mb INTEGER DEFAULT 0,
      role TEXT DEFAULT 'primary',
      status TEXT DEFAULT 'idle',
      on_battery INTEGER DEFAULT 0,
      last_seen REAL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS mirror_meta (
      k TEXT PRIMARY KEY,
      v TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS mirror_people (
      id TEXT PRIMARY KEY,
      data_json TEXT NOT NULL,
      sort_calls INTEGER DEFAULT 0,
      is_self INTEGER DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS mirror_meetings (
      asset_id TEXT PRIMARY KEY,
      data_json TEXT NOT NULL,
      recorded_at TEXT DEFAULT ''
    );
    CREATE TABLE IF NOT EXISTS mirror_asset_turns (
      asset_id TEXT PRIMARY KEY,
      turns_json TEXT NOT NULL
    );
  `);
  for (const sql of [
    'ALTER TABLE mirror_assets ADD COLUMN polished INTEGER DEFAULT 0',
    "ALTER TABLE mirror_todos ADD COLUMN owner_role TEXT DEFAULT ''",
    "ALTER TABLE mirror_todos ADD COLUMN owner_person_id TEXT DEFAULT ''",
  ]) {
    try { db.exec(sql); } catch {}
  }
}

function setMeta(k, v) {
  db.prepare('INSERT OR REPLACE INTO mirror_meta(k, v) VALUES (?, ?)').run(k, String(v || ''));
}

function getMeta(k, def = '') {
  const r = db.prepare('SELECT v FROM mirror_meta WHERE k=?').get(k);
  return r ? r.v : def;
}

function applyPush(body) {
  const assets = Array.isArray(body.assets) ? body.assets : [];
  const events = Array.isArray(body.events) ? body.events : [];
  const timeline = Array.isArray(body.timeline) ? body.timeline : [];
  const todos = Array.isArray(body.todos) ? body.todos : [];
  const workers = Array.isArray(body.workers) ? body.workers : [];

  const upAsset = db.prepare(`
    INSERT OR REPLACE INTO mirror_assets(id, sha256, filename, size_bytes, duration_sec, device, recorded_at, status, transcript, summary, worker_name, updated_at, polished)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `);
  const upEvent = db.prepare(`
    INSERT OR REPLACE INTO mirror_events(id, title, project, status, consensus, people_json, created_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `);
  const upTl = db.prepare(`
    INSERT OR REPLACE INTO mirror_timeline(id, event_id, asset_id, recording_title, device, worker_name, tag, content, time_sec, occurred_at, superseded, superseded_by, override_note, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `);
  const getTodo = db.prepare('SELECT source_origin, updated_at FROM mirror_todos WHERE id=?');
  const upTodo = db.prepare(`
    INSERT OR REPLACE INTO mirror_todos(id, event_id, asset_id, title, owner, owner_role, owner_person_id, due, quote, time_sec, anchor, category, done, done_at, source_origin, created_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `);
  const upWorker = db.prepare(`
    INSERT OR REPLACE INTO mirror_workers(worker_id, host, gpu_name, vram_mb, role, status, on_battery, last_seen)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `);

  const now = utcNow();
  db.exec('BEGIN');
  try {
    for (const a of assets) {
      upAsset.run(
        a.id, a.sha256 || '', a.filename || '', Number(a.sizeBytes ?? a.size_bytes ?? 0), (a.durationSec ?? a.duration_sec ?? null),
        a.device || '', (a.recordedAt ?? a.recorded_at ?? null), a.status || 'ready', a.transcript || '', a.summary || '',
        (a.workerName ?? a.worker_name ?? ''), (a.updatedAt ?? a.updated_at ?? now), a.polished ? 1 : 0
      );
    }
    for (const e of events) {
      upEvent.run(
        e.id, e.title || '', e.project || '', e.status || 'active', e.consensus || '',
        e.people_json || '[]', e.created_at || now, e.updated_at || now
      );
    }
    for (const t of timeline) {
      upTl.run(
        t.id, t.event_id || '', t.asset_id || null, t.recording_title || '', t.device || '',
        t.worker_name || '', t.tag || '最新口径', t.content || '', Number(t.time_sec || 0),
        t.occurred_at || now, t.superseded ? 1 : 0, t.superseded_by || null, t.override_note || '', t.created_at || now
      );
    }
    for (const td of todos) {
      const existing = getTodo.get(td.id);
      if (existing && existing.source_origin === 'ecs' && String(existing.updated_at || '') > String(td.updated_at || '')) {
        continue;
      }
      upTodo.run(
        td.id, td.event_id || null, td.asset_id || null, td.title || '', td.owner || '本人',
        td.owner_role || '', td.owner_person_id || '',
        td.due || '', td.quote || '', Number(td.time_sec || 0), td.anchor || '', td.category || '',
        td.done ? 1 : 0, td.done_at || null, td.source_origin || 'nas', td.created_at || now, td.updated_at || now
      );
    }
    for (const w of workers) {
      upWorker.run(
        w.worker_id, w.host || '', w.gpu_name || '', Number(w.vram_mb || 0),
        w.role || 'primary', w.status || 'idle', w.on_battery ? 1 : 0, Number(w.last_seen || 0)
      );
    }

    // Authoritative snapshot pruning: drop rows removed or reset on NAS (preserve ECS-origin manual todos)
    const pruneTable = (table, idCol, ids, extraWhere = '') => {
      if (ids.length === 0) {
        db.exec(`DELETE FROM ${table}${extraWhere ? ' WHERE ' + extraWhere : ''}`);
        return;
      }
      const keep = new Set(ids);
      const existingRows = db.prepare(`SELECT ${idCol} AS id FROM ${table}${extraWhere ? ' WHERE ' + extraWhere : ''}`).all();
      const del = db.prepare(`DELETE FROM ${table} WHERE ${idCol}=?`);
      for (const r of existingRows) {
        if (!keep.has(r.id)) del.run(r.id);
      }
    };
    pruneTable('mirror_assets', 'id', assets.map(x => x.id));
    pruneTable('mirror_events', 'id', events.map(x => x.id));
    pruneTable('mirror_timeline', 'id', timeline.map(x => x.id));
    pruneTable('mirror_todos', 'id', todos.map(x => x.id), "source_origin != 'ecs'");

    setMeta('last_push', now);
    if (body.nasStats && typeof body.nasStats === 'object') setMeta('nas_stats', JSON.stringify(body.nasStats));
    if (body.voiceprintStats && typeof body.voiceprintStats === 'object') setMeta('voiceprint_stats', JSON.stringify(body.voiceprintStats));
    if (Array.isArray(body.people)) {
      db.exec('DELETE FROM mirror_people');
      const upP = db.prepare('INSERT OR REPLACE INTO mirror_people(id, data_json, sort_calls, is_self) VALUES (?, ?, ?, ?)');
      for (const p of body.people) {
        if (!p || !p.id) continue;
        const clean = Object.assign({}, p);
        delete clean.embeddings;
        delete clean.embeddings_json;
        upP.run(p.id, JSON.stringify(clean), Number(p.totalCalls || 0), p.isSelf ? 1 : 0);
      }
    }
    if (Array.isArray(body.meetings)) {
      db.exec('DELETE FROM mirror_meetings');
      const upM = db.prepare('INSERT OR REPLACE INTO mirror_meetings(asset_id, data_json, recorded_at) VALUES (?, ?, ?)');
      for (const m of body.meetings) {
        if (!m || !m.assetId) continue;
        const clean = Object.assign({}, m, { audioUrl: null });
        upM.run(m.assetId, JSON.stringify(clean), m.recordedAt || '');
      }
    }
    if (body.assetTurns && typeof body.assetTurns === 'object') {
      const upT = db.prepare('INSERT OR REPLACE INTO mirror_asset_turns(asset_id, turns_json) VALUES (?, ?)');
      for (const [aid, turns] of Object.entries(body.assetTurns)) {
        if (Array.isArray(turns)) upT.run(aid, JSON.stringify(turns));
      }
    }
    db.exec('COMMIT');
  } catch (err) {
    db.exec('ROLLBACK');
    throw err;
  }
  return {
    ok: true,
    counts: { assets: assets.length, events: events.length, timeline: timeline.length, todos: todos.length },
  };
}

function getPull(since) {
  const rows = since
    ? db.prepare('SELECT id, done, done_at, updated_at FROM mirror_todos WHERE updated_at > ? ORDER BY updated_at ASC').all(since)
    : db.prepare('SELECT id, done, done_at, updated_at FROM mirror_todos WHERE source_origin = ? ORDER BY updated_at ASC').all('ecs');
  return {
    serverTime: utcNow(),
    todoUpdates: rows.map(r => ({
      id: r.id,
      done: Boolean(r.done),
      doneAt: r.done_at || null,
      updatedAt: r.updated_at,
    })),
  };
}

function toggleTodo(id, done) {
  const row = db.prepare('SELECT id FROM mirror_todos WHERE id=?').get(id);
  if (!row) return null;
  const now = utcNow();
  db.prepare('UPDATE mirror_todos SET done=?, done_at=?, source_origin=?, updated_at=? WHERE id=?')
    .run(done ? 1 : 0, done ? now : null, 'ecs', now, id);
  return { ok: true, id, done: Boolean(done), updatedAt: now };
}

function createTodo(body) {
  const title = String(body.title || '').trim().slice(0, 300);
  if (!title) throw new Error('missing title');
  const id = 'todo-' + crypto.randomBytes(6).toString('hex');
  const now = utcNow();
  db.prepare(`
    INSERT INTO mirror_todos(id, event_id, asset_id, title, owner, due, quote, time_sec, anchor, category, done, source_origin, created_at, updated_at)
    VALUES (?, ?, NULL, ?, ?, ?, '', 0, 'ECS 手动添加', '', 0, 'ecs', ?, ?)
  `).run(id, body.eventId || null, title, String(body.owner || '本人').slice(0, 60), String(body.due || '').slice(0, 60), now, now);
  return { ok: true, id };
}

function workbenchState() {
  const nowSec = Date.now() / 1000;
  const eventsRows = db.prepare('SELECT * FROM mirror_events ORDER BY updated_at DESC LIMIT 120').all();
  const tlRows = db.prepare('SELECT t.*, COALESCE(a.polished, 0) AS asset_polished, COALESCE(a.transcript, \'\') AS asset_transcript FROM mirror_timeline t LEFT JOIN mirror_assets a ON a.id = t.asset_id ORDER BY t.occurred_at DESC, t.created_at DESC').all();
  const todoRows = db.prepare('SELECT * FROM mirror_todos ORDER BY done ASC, updated_at DESC').all();
  const workerRows = db.prepare('SELECT * FROM mirror_workers ORDER BY role ASC, last_seen DESC').all();
  const assetStats = db.prepare('SELECT COUNT(*) AS total, COALESCE(SUM(size_bytes), 0) AS bytes FROM mirror_assets').get();
  const deviceRows = db.prepare("SELECT DISTINCT device FROM mirror_assets WHERE device != '' ORDER BY updated_at DESC LIMIT 10").all();
  const assetRows = db.prepare('SELECT * FROM mirror_assets ORDER BY updated_at DESC LIMIT 40').all();

  const tlByEv = {};
  for (const r of tlRows) {
    (tlByEv[r.event_id] ||= []).push({
      id: r.id,
      assetId: r.asset_id,
      rec: r.recording_title,
      device: r.device,
      worker: r.worker_name,
      tag: r.tag,
      latest: r.tag === '最新口径' && !r.superseded,
      superseded: Boolean(r.superseded),
      overrideNote: r.override_note,
      timeSec: Number(r.time_sec || 0),
      time: fmtClock(r.time_sec),
      occurredAt: r.occurred_at,
      text: r.content,
      polished: Boolean(r.asset_polished),
      transcript: String(r.asset_transcript || '').slice(0, 6000),
      audioUrl: null,
    });
  }

  const todosByEv = {};
  for (const r of todoRows) {
    const ownerVal = r.owner || '本人';
    const selfName = (process.env.RH_OWNER_NAME || '本人').trim();
    const ownerRole = r.owner_role || ((ownerVal === '本人' || ownerVal === '我' || ownerVal === selfName || ownerVal === '') ? 'me' : 'other');
    (todosByEv[r.event_id || ''] ||= []).push({
      id: r.id,
      eventId: r.event_id,
      assetId: r.asset_id,
      title: r.title,
      owner: ownerVal,
      ownerRole,
      ownerPersonId: r.owner_person_id || '',
      due: r.due,
      quote: r.quote,
      timeSec: Number(r.time_sec || 0),
      anchor: r.anchor,
      done: Boolean(r.done),
      updatedAt: r.updated_at,
      audioUrl: null,
    });
  }

  const events = eventsRows.map(e => {
    const tl = tlByEv[e.id] || [];
    const td = todosByEv[e.id] || [];
    let people = [];
    try { people = JSON.parse(e.people_json || '[]'); } catch {}
    return {
      id: e.id,
      title: e.title,
      project: e.project,
      status: e.status,
      consensus: e.consensus,
      people,
      updated: e.updated_at,
      recordings: tl.length,
      timeline: tl,
      todos: td,
    };
  });

  const workers = workerRows.map(w => {
    const online = (nowSec - Number(w.last_seen || 0)) < 180;
    return {
      workerId: w.worker_id,
      host: w.host,
      gpuName: w.gpu_name,
      vramMb: w.vram_mb,
      role: w.role,
      status: online ? w.status : 'offline',
      online,
      onBattery: Boolean(w.on_battery),
      lastSeen: w.last_seen,
    };
  });

  const queue = assetRows.map(a => ({
    jobId: a.id,
    assetId: a.id,
    file: a.filename,
    sizeBytes: a.size_bytes,
    device: a.device,
    upload: '原音在 NAS',
    node: a.worker_name || 'GPU',
    stage: a.status === 'ready' ? '已同步到 ECS' : a.status,
    status: a.status,
    pct: a.status === 'ready' ? 100 : 50,
    error: '',
  }));

  let voiceprintStats = null;
  try { const raw = getMeta('voiceprint_stats', ''); if (raw) voiceprintStats = JSON.parse(raw); } catch {}
  const people = db.prepare('SELECT data_json FROM mirror_people ORDER BY is_self DESC, sort_calls DESC LIMIT 160').all().map(r => {
    try { return JSON.parse(r.data_json); } catch { return null; }
  }).filter(Boolean);
  const meetings = db.prepare('SELECT data_json FROM mirror_meetings ORDER BY recorded_at DESC LIMIT 80').all().map(r => {
    try { return JSON.parse(r.data_json); } catch { return null; }
  }).filter(Boolean);

  return {
    mode: 'ecs',
    audioAvailable: false,
    stats: (() => {
      let ns = null;
      try { const raw = getMeta('nas_stats', ''); if (raw) ns = JSON.parse(raw); } catch {}
      return {
        assets: Number((ns && ns.assets) || assetStats.total || 0),
        audioBytes: Number((ns && ns.audioBytes) || assetStats.bytes || 0),
        events: events.length,
        openTodos: todoRows.filter(r => !r.done).length,
        devices: (ns && Array.isArray(ns.devices) && ns.devices.length) ? ns.devices : deviceRows.map(r => r.device),
      };
    })(),
    voiceprintStats: voiceprintStats || {
      peopleCount: people.length,
      enrolledVoiceprints: people.filter(p => p.hasVoiceprint).length,
      diarizedAssets: 0,
      totalAssets: Number(assetStats.total || 0),
      turnsCount: 0,
      turnsAssets: 0,
      meetingsIdentified: meetings.length,
      myOpenTodos: todoRows.filter(r => !r.done && (r.owner_role || 'me') === 'me').length,
      otherOpenTodos: todoRows.filter(r => !r.done && r.owner_role === 'other').length,
    },
    people,
    meetings,
    workers,
    events,
    queue,
    sync: {
      ecsUrl: 'self',
      lastPush: getMeta('last_push', ''),
      lastPull: '',
      lastError: '',
    },
  };
}

function getAssetTurns(assetId) {
  const row = db.prepare('SELECT turns_json FROM mirror_asset_turns WHERE asset_id=?').get(assetId);
  const asset = db.prepare('SELECT id, filename, device, recorded_at, duration_sec, summary FROM mirror_assets WHERE id=?').get(assetId);
  const mt = db.prepare('SELECT data_json FROM mirror_meetings WHERE asset_id=?').get(assetId);
  let speakers = [];
  let meta = asset || {};
  if (mt) {
    try {
      const m = JSON.parse(mt.data_json);
      speakers = m.speakers || [];
      if (!meta.filename) meta = m;
    } catch {}
  }
  return {
    assetId,
    filename: meta.filename || assetId,
    device: meta.device || '',
    recordedAt: meta.recorded_at || meta.recordedAt || '',
    durationSec: Number(meta.duration_sec || meta.durationSec || 0),
    summary: meta.summary || '',
    speakers,
    turns: row ? JSON.parse(row.turns_json || '[]') : [],
    audioUrl: null,
  };
}

module.exports = { init, applyPush, getPull, toggleTodo, createTodo, workbenchState, getAssetTurns };
