// Kite's opt-in "Help improve Kite" endpoint (docs/telemetry.md).
//
// Receives, only from Macs, iPhones and iPads whose owner switched it on:
//   POST   /v1/usage                one daily usage & health report (JSON, counters only)
//   POST   /v1/models/<name>        one trained prediction net (raw bytes, as Kite stores it)
//   POST   /v1/samples/<name>       compressed anonymous mouse/link kinematic samples or diagnostic logs
//   DELETE /v1/installs/<id>        erase everything received from that install
//   GET    /v1/health
//
// Every request names its install with a random id the device made (header X-Kite-Install)
// and, from iPhone and iPad, its platform (X-Kite-Platform: iOS | iPadOS; none means macOS).
// Nothing here stores IP addresses, user agents or anything else about the sender.
// Everything is deleted automatically 24 months after it arrived (a daily cron, see the privacy notice).

const RETENTION_MS = 730 * 24 * 60 * 60 * 1000;
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const NAME = /^[a-z][a-z0-9-]{0,31}$/;
const VERSION = /^[0-9A-Za-z.+-]{1,32}$/;
const MAX_USAGE_BYTES = 128 * 1024;
const MAX_MODEL_BYTES = 512 * 1024;
const MAX_SAMPLE_BYTES = 1_980_000; // D1 limits the entire row, including metadata, to 2,000,000 bytes.
const SAMPLE_NAMES = new Set(['pointer', 'links', 'logs']);
const PLATFORMS = new Set(['macOS', 'iOS', 'iPadOS']);
const USAGE_PER_DAY = 6;
const MODELS_PER_DAY = 60;
const SAMPLES_PER_DAY = 12;
const SAMPLE_BYTES_PER_DAY = 5 * 1024 * 1024;
// The install id is made by the sender, so the per-install limits above stop only honest
// clients: anyone can invent ids and fill D1. These caps bound what all
// installs together may add in a day. Raise them when real installs grow near them.
const USAGE_ALL_PER_DAY = 5000;
const MODELS_ALL_PER_DAY = 500;
const SAMPLES_ALL_PER_DAY = 1000;
const DAY_MS = 24 * 3600 * 1000;

const json = (body, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });
const fail = (status, error) => json({ ok: false, error }, status);

async function readLimited(request, limit) {
  const declared = Number(request.headers.get('content-length') || 0);
  if (declared > limit) return null;
  if (!request.body) return new ArrayBuffer(0);
  // Read as a stream and stop at the limit: a chunked body (no Content-Length) would
  // otherwise be buffered whole, however large, before its size is checked.
  const reader = request.body.getReader();
  const chunks = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      try { await reader.cancel(); } catch {}
      return null;
    }
    chunks.push(value);
  }
  const out = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out.buffer;
}

async function hex(buffer) {
  const digest = await crypto.subtle.digest('SHA-256', buffer);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

async function countSince(db, table, install, since) {
  const row = await db.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE install = ? AND received_at > ?`).bind(install, since).first();
  return row ? row.n : 0;
}

// Check the count and payload budget in the INSERT itself. Concurrent requests
// cannot both claim the last space. Table and column names are constants below.
async function insertLimited(db, table, columns, values, now, maxRows, maxBytes) {
  const size = table === 'usage' ? 'length(CAST(report AS BLOB))' : 'length(bytes)';
  const payload = values[values.length - 1];
  const bytes = typeof payload === 'string' ? new TextEncoder().encode(payload).length : payload.byteLength;
  const result = await db.prepare(
    `INSERT INTO ${table} (${columns}) SELECT ${values.map(() => '?').join(', ')}
     WHERE (SELECT COUNT(*) < ? AND COALESCE(SUM(${size}), 0) + ? <= ?
            FROM ${table} WHERE received_at > ?)`
  ).bind(...values, maxRows, bytes, maxBytes, now - DAY_MS).run();
  return result.meta.changes === 1 ? json({ ok: true }) : fail(429, 'daily limit');
}

function header(request) {
  const install = (request.headers.get('x-kite-install') || '').toLowerCase();
  const app = request.headers.get('x-kite-version') || '';
  const channel = request.headers.get('x-kite-channel') || '';
  const platform = request.headers.get('x-kite-platform') || 'macOS';
  if (!ID.test(install)) return { error: 'install id' };
  if (!VERSION.test(app)) return { error: 'version' };
  if (channel !== 'stable' && channel !== 'beta') return { error: 'channel' };
  if (!PLATFORMS.has(platform)) return { error: 'platform' };
  return { install, app, channel, platform };
}

async function usage(request, env) {
  const h = header(request);
  if (h.error) return fail(400, h.error);
  const buffer = await readLimited(request, MAX_USAGE_BYTES);
  if (!buffer) return fail(413, 'too large');
  let report;
  try {
    report = JSON.parse(new TextDecoder().decode(buffer));
  } catch {
    return fail(400, 'json');
  }
  if (!report || typeof report !== 'object' || Array.isArray(report) || report.v !== 1) return fail(400, 'report');
  const now = Date.now();
  if ((await countSince(env.DB, 'usage', h.install, now - DAY_MS)) >= USAGE_PER_DAY) return fail(429, 'daily limit');
  return insertLimited(env.DB, 'usage', 'install, received_at, app, channel, platform, report',
    [h.install, now, h.app, h.channel, h.platform, JSON.stringify(report)], now, USAGE_ALL_PER_DAY, 2 * 1024 * 1024);
}

async function model(request, env, name) {
  const h = header(request);
  if (h.error) return fail(400, h.error);
  if (!NAME.test(name)) return fail(400, 'name');
  const schema = Number(request.headers.get('x-kite-schema') || 0);
  if (!Number.isInteger(schema) || schema < 0 || schema > 1000) return fail(400, 'schema');
  const buffer = await readLimited(request, MAX_MODEL_BYTES);
  if (!buffer || buffer.byteLength === 0) return fail(buffer ? 400 : 413, buffer ? 'empty' : 'too large');
  const sha = await hex(buffer);
  const known = await env.DB.prepare('SELECT 1 FROM models WHERE install = ? AND name = ? AND sha256 = ?').bind(h.install, name, sha).first();
  if (known) return json({ ok: true, duplicate: true });
  const now = Date.now();
  if ((await countSince(env.DB, 'models', h.install, now - DAY_MS)) >= MODELS_PER_DAY) return fail(429, 'daily limit');
  let meta = request.headers.get('x-kite-meta') || '{}';
  try {
    const parsed = JSON.parse(meta);
    meta = parsed && typeof parsed === 'object' && !Array.isArray(parsed) && meta.length <= 2048 ? JSON.stringify(parsed) : '{}';
  } catch {
    meta = '{}';
  }
  return insertLimited(env.DB, 'models', 'install, name, schema, sha256, received_at, app, channel, platform, meta, bytes',
    [h.install, name, schema, sha, now, h.app, h.channel, h.platform, meta, buffer], now, MODELS_ALL_PER_DAY, 3 * 1024 * 1024);
}

async function sample(request, env, name) {
  const h = header(request);
  if (h.error) return fail(400, h.error);
  if (!SAMPLE_NAMES.has(name)) return fail(400, 'name');
  const encoding = request.headers.get('x-kite-encoding') || 'raw';
  if (encoding !== 'zlib' && encoding !== 'raw') return fail(400, 'encoding');
  const buffer = await readLimited(request, MAX_SAMPLE_BYTES);
  if (!buffer || buffer.byteLength === 0) return fail(buffer ? 400 : 413, buffer ? 'empty' : 'too large');
  const sha = await hex(buffer);
  const known = await env.DB.prepare('SELECT 1 FROM samples WHERE install = ? AND name = ? AND sha256 = ?').bind(h.install, name, sha).first();
  if (known) return json({ ok: true, duplicate: true });
  const now = Date.now();
  const since = now - DAY_MS;
  if ((await countSince(env.DB, 'samples', h.install, since)) >= SAMPLES_PER_DAY) return fail(429, 'daily limit');
  const used = await env.DB.prepare('SELECT COALESCE(SUM(LENGTH(bytes)), 0) AS total FROM samples WHERE install = ? AND received_at > ?')
    .bind(h.install, since).first();
  if (((used && used.total) || 0) + buffer.byteLength > SAMPLE_BYTES_PER_DAY) return fail(429, 'daily byte limit');
  let meta = request.headers.get('x-kite-meta') || '{}';
  try {
    const parsed = JSON.parse(meta);
    meta = parsed && typeof parsed === 'object' && !Array.isArray(parsed) && meta.length <= 2048 ? JSON.stringify(parsed) : '{}';
  } catch {
    meta = '{}';
  }
  return insertLimited(env.DB, 'samples', 'install, name, encoding, sha256, received_at, app, channel, platform, meta, bytes',
    [h.install, name, encoding, sha, now, h.app, h.channel, h.platform, meta, buffer], now, SAMPLES_ALL_PER_DAY, 6 * 1024 * 1024);
}

async function erase(request, env, id) {
  id = id.toLowerCase();
  // Only the device that made the id knows it; it must name itself the same way to erase.
  if (!ID.test(id) || (request.headers.get('x-kite-install') || '').toLowerCase() !== id) return fail(400, 'install id');
  const results = await env.DB.batch([
    env.DB.prepare('DELETE FROM usage WHERE install = ?').bind(id),
    env.DB.prepare('DELETE FROM models WHERE install = ?').bind(id),
    env.DB.prepare('DELETE FROM samples WHERE install = ?').bind(id)
  ]);
  const removed = results.reduce((n, r) => n + (r.meta?.changes || 0), 0);
  return json({ ok: true, removed });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const parts = url.pathname.split('/').filter(Boolean);
    try {
      if (request.method === 'GET' && url.pathname === '/v1/health') return json({ ok: true });
      if (request.method === 'POST' && url.pathname === '/v1/usage') return await usage(request, env);
      if (request.method === 'POST' && parts.length === 3 && parts[0] === 'v1' && parts[1] === 'models') return await model(request, env, parts[2]);
      if (request.method === 'POST' && parts.length === 3 && parts[0] === 'v1' && parts[1] === 'samples') return await sample(request, env, parts[2]);
      if (request.method === 'DELETE' && parts.length === 3 && parts[0] === 'v1' && parts[1] === 'installs') return await erase(request, env, parts[2]);
      return fail(404, 'not found');
    } catch (e) {
      return fail(500, 'server');
    }
  },
  // Daily: delete whatever arrived more than 24 months ago.
  async scheduled(event, env) {
    const cutoff = Date.now() - RETENTION_MS;
    await env.DB.batch([
      env.DB.prepare('DELETE FROM usage WHERE received_at < ?').bind(cutoff),
      env.DB.prepare('DELETE FROM models WHERE received_at < ?').bind(cutoff),
      env.DB.prepare('DELETE FROM samples WHERE received_at < ?').bind(cutoff)
    ]);
  }
};
