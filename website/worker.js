// trykite.dev's Worker (wrangler.jsonc). Every request comes here first:
// - www.trykite.dev: a 301 to the same path on trykite.dev.
// - /download/apple-silicon and /download/intel: the newest DMG of each from R2 (DOWNLOADS), as
//   Kite.dmg / Kite-Intel.dmg. HEAD, Range (resumed downloads) and conditional requests work.
//   scripts/publish-release.sh uploads them as Kite.dmg and Kite-Intel.dmg.
// - Anything else: the static file (assets), with SECURITY_HEADERS.
// Nothing about visitors is logged or stored. Plain JavaScript, no build, no imports.

const SECURITY_HEADERS = {
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=(), usb=()",
  "Strict-Transport-Security": "max-age=31536000",
};

const SITE = "https://trykite.dev";

/** Each download's object in the bucket and the name it is saved as. */
const DMGS = {
  "apple-silicon": { key: "Kite.dmg", name: "Kite.dmg" },
  intel: { key: "Kite-Intel.dmg", name: "Kite-Intel.dmg" },
};

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.hostname === "www.trykite.dev" || (url.hostname === "trykite.dev" && url.protocol === "http:")) {
      return secured(new Response(null, { status: 301, headers: { Location: SITE + url.pathname + url.search, "Cache-Control": "public, max-age=86400" } }));
    }
    const match = /^\/download\/(apple-silicon|intel)\/?$/.exec(url.pathname);
    if (!match) return secured(await asset(request, env));
    if (request.method !== "GET" && request.method !== "HEAD") {
      return secured(new Response("Method not allowed\n", { status: 405, headers: { Allow: "GET, HEAD" } }));
    }
    return download(request, env, DMGS[match[1]]);
  },
};

/** A static file. Videos (the link-preview loop) also answer byte ranges: Safari and Messages only play an MP4
 *  whose server does. They are small, so the range is cut from the whole file. */
async function asset(request, env) {
  const response = await env.ASSETS.fetch(request);
  const type = response.headers.get("Content-Type") || "";
  if (response.status !== 200 || !type.startsWith("video/")) return response;
  const headers = new Headers(response.headers);
  headers.set("Accept-Ranges", "bytes");
  if (!request.headers.get("Range")) return new Response(response.body, { status: 200, headers });
  // A HEAD answer has no body to measure, so the range is worked out from the file itself.
  const body = request.method === "HEAD" ? await (await env.ASSETS.fetch(new Request(request.url))).arrayBuffer() : await response.arrayBuffer();
  const tag = (response.headers.get("ETag") || "").replace(/^W\//, "");
  const range = wantedRange(request.headers, { httpEtag: tag, uploaded: new Date(0) }, body.byteLength);
  if (range === "unsatisfiable") {
    headers.set("Content-Range", `bytes */${body.byteLength}`);
    headers.delete("Content-Length");
    return new Response(null, { status: 416, headers });
  }
  if (!range) return new Response(request.method === "HEAD" ? null : body, { status: 200, headers });
  headers.set("Content-Range", `bytes ${range.offset}-${range.offset + range.length - 1}/${body.byteLength}`);
  headers.set("Content-Length", String(range.length));
  const part = body.slice(range.offset, range.offset + range.length);
  return new Response(request.method === "HEAD" ? null : part, { status: 206, headers });
}

/** The response with the security headers (a copy: an asset's headers can't be changed). */
function secured(response) {
  const copy = new Response(response.body, response);
  for (const [name, value] of Object.entries(SECURITY_HEADERS)) copy.headers.set(name, value);
  return copy;
}

async function download(request, env, dmg, attempt = 0) {
  const object = await env.DOWNLOADS.head(dmg.key);
  if (!object) {
    return secured(new Response(`<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Download not available · Kite</title><body style="font:16px/1.5 -apple-system,system-ui,sans-serif;background:#0b0c10;color:#e8e8ec;padding:15vh 24px;text-align:center">
<h1 style="font-size:24px">Download not available</h1><p>Kite can't be downloaded right now. Please try again in a little while.</p>
<p><a style="color:#9db7ff" href="/">Back to trykite.dev</a></p>`, { status: 404, headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" } }));
  }
  const headers = new Headers({
    "Content-Type": "application/x-apple-diskimage",
    "Content-Disposition": `attachment; filename="${dmg.name}"`,
    "Accept-Ranges": "bytes",
    "Cache-Control": "public, max-age=300",
    ETag: object.httpEtag,
    "Last-Modified": object.uploaded.toUTCString(),
  });
  if (notModified(request.headers, object)) return secured(new Response(null, { status: 304, headers }));
  const size = object.size;
  const range = wantedRange(request.headers, object, size);
  if (range === "unsatisfiable") {
    headers.set("Content-Range", `bytes */${size}`);
    return secured(new Response(null, { status: 416, headers }));
  }
  headers.set("Content-Length", String(range ? range.length : size));
  if (range) headers.set("Content-Range", `bytes ${range.offset}-${range.offset + range.length - 1}/${size}`);
  const status = range ? 206 : 200;
  if (request.method === "HEAD") return secured(new Response(null, { status, headers }));
  // The same file the headers describe: a newer upload in between starts again (once).
  const body = await env.DOWNLOADS.get(dmg.key, { onlyIf: { etagMatches: object.etag }, ...(range ? { range } : {}) });
  if (!body || !("body" in body)) {
    if (attempt < 1) return download(request, env, dmg, attempt + 1);
    return secured(new Response("The download changed meanwhile. Please try again.\n", { status: 503, headers: { "Retry-After": "5" } }));
  }
  return secured(new Response(body.body, { status, headers }));
}

/** If-None-Match, or else If-Modified-Since, says the client has this file already. */
function notModified(headers, object) {
  const none = headers.get("If-None-Match");
  if (none !== null) {
    return none.trim() === "*" || none.split(",").some((tag) => tag.trim().replace(/^W\//, "") === object.httpEtag);
  }
  const since = Date.parse(headers.get("If-Modified-Since") || "");
  return !Number.isNaN(since) && Math.floor(object.uploaded.getTime() / 1000) * 1000 <= since;
}

/** One byte range as R2's {offset, length}; null for the whole file; "unsatisfiable" past the end. */
function wantedRange(headers, object, size) {
  const header = headers.get("Range");
  if (!header) return null;
  const ifRange = headers.get("If-Range");
  if (ifRange && ifRange.trim() !== object.httpEtag && ifRange.trim() !== object.uploaded.toUTCString()) return null;
  const match = /^\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*$/i.exec(header);
  if (!match || (match[1] === "" && match[2] === "")) return null;
  let start;
  let end;
  if (match[1] === "") {
    const suffix = Number(match[2]);
    if (suffix === 0 || size === 0) return "unsatisfiable";
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(match[1]);
    if (match[2] !== "" && Number(match[2]) < start) return null;
    if (start >= size) return "unsatisfiable";
    end = match[2] === "" ? size - 1 : Math.min(Number(match[2]), size - 1);
  }
  return { offset: start, length: end - start + 1 };
}
