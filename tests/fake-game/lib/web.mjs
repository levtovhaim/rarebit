// The built web UI (apps/web/dist), served the way apps/web/nginx.conf serves it: the page at any
// path that ends in "/", the hashed assets under any prefix (a missing one's 404 never stored), the
// page's recover.js under any prefix (ADR 0147), a prefix without its slash redirected to it, and 404
// for anything else. The same security headers, so a page that breaks the
// Content-Security-Policy breaks here too (test/web.test.mjs compares them with nginx.conf).
import { readFile, stat } from "node:fs/promises";
import { extname, join, resolve, sep } from "node:path";

export const SECURITY_HEADERS = {
  "Content-Security-Policy":
    "default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=(), usb=()",
  "Cross-Origin-Opener-Policy": "same-origin",
};

const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".map": "application/json; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".webmanifest": "application/manifest+json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".ico": "image/x-icon",
  ".woff2": "font/woff2",
  ".woff": "font/woff",
  ".txt": "text/plain; charset=utf-8",
  ".gz": "application/gzip",
};

// The same path shapes as nginx.conf's locations.
const ASSET = /^(?:\/[A-Za-z0-9_.~-]+)*\/assets\/([A-Za-z0-9_.-]+)$/;
const RECOVER = /^(?:\/[A-Za-z0-9_.~-]+)*\/recover\.js$/;
const PAGE = /^(?:\/[A-Za-z0-9_.~-]+)*\/$/;
const NO_SLASH = /^(?:\/[A-Za-z0-9_.~-]+)*\/[A-Za-z0-9_~-]+$/;
// nginx resolves "." and ".." before matching; here such a path is simply refused.
const DOT_SEGMENT = /(?:^|\/)\.{1,2}(?:\/|$)/;

/** A request handler for the files in `dir`; it answers every request it's given. */
export function webHandler(dir) {
  const root = resolve(dir);
  const assets = join(root, "assets");

  async function file(path) {
    try {
      const s = await stat(path);
      return s.isFile() ? await readFile(path) : null;
    } catch {
      return null;
    }
  }

  return async function serve(req, res, pathname) {
    const send = (code, headers, body) => {
      res.writeHead(code, { ...SECURITY_HEADERS, ...headers });
      res.end(req.method === "HEAD" ? undefined : body);
    };
    const notFound = () => send(404, { "Content-Type": "text/plain; charset=utf-8" }, "not found\n");
    if (DOT_SEGMENT.test(pathname)) return notFound();

    const asset = ASSET.exec(pathname);
    if (asset) {
      const path = join(assets, asset[1]);
      if (!path.startsWith(assets + sep)) return notFound();
      const body = await file(path);
      // nginx.conf's @missing_asset: never stored, so a reload asks again (ADR 0147).
      if (!body) return send(404, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" }, "not found\n");
      return send(
        200,
        { "Content-Type": TYPES[extname(path)] ?? "application/octet-stream", "Cache-Control": "public, max-age=31536000, immutable" },
        body,
      );
    }
    if (RECOVER.test(pathname)) {
      const body = await file(join(root, "recover.js"));
      if (!body) return notFound();
      return send(200, { "Content-Type": TYPES[".js"], "Cache-Control": "no-cache" }, body);
    }
    if (PAGE.test(pathname)) {
      const body = await file(join(root, "index.html"));
      if (!body) return notFound();
      return send(200, { "Content-Type": TYPES[".html"], "Cache-Control": "no-cache" }, body);
    }
    // nginx's `return 301 $uri/` drops the query string; so does this.
    if (NO_SLASH.test(pathname)) return send(301, { Location: `${pathname}/` }, "");
    return notFound();
  };
}
