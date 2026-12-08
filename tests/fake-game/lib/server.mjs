// One HTTP server on one port: the game's Socket.IO protocol at `socketPath`, the runtime
// endpoints (/healthz, /readyz, /version), and the built web UI for everything else. The event
// handling follows apps/game/src/socket.ts: the same payload checks, acknowledgements, error
// codes, rate limit, failed-join limit and one seat per connection.
import { createServer } from "node:http";
import { Server } from "socket.io";
import { GameError, ROOM_CODE, createEngine, suggestible } from "./game.mjs";
import { webHandler } from "./web.mjs";

const MAX_HTTP_BUFFER = 16 * 1024;
const MAX_FAILED_JOINS = 5;
const MAX_SUGGEST_LOOKUPS = 3;
// Reports per connection, as apps/game/src/reports.ts (ADR 0134): 3 tries in 10 minutes, the refused
// ones included; the same player again in the same room is acknowledged and costs nothing.
const MAX_REPORTS = 3;
const REPORT_WINDOW_MS = 10 * 60_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Payload checks, as the game's zod schemas: each returns the parsed payload or null.
const isObject = (p) => p !== null && typeof p === "object" && !Array.isArray(p);
const isString = (v, max, min = 0) => typeof v === "string" && v.length >= min && v.length <= max;
const isRound = (v) => Number.isInteger(v) && v >= 1 && v <= 100;
function roomCode(v) {
  if (!isString(v, 16)) return null;
  const code = v.trim().toUpperCase();
  return ROOM_CODE.test(code) ? code : null;
}
const schemas = {
  "room:create": (p) => (isString(p.nickname, 64) ? { nickname: p.nickname } : null),
  "room:join": (p) => {
    const code = roomCode(p.roomCode);
    return code && isString(p.nickname, 64) ? { roomCode: code, nickname: p.nickname } : null;
  },
  "quickplay:join": (p) => (isString(p.nickname, 64) ? { nickname: p.nickname } : null),
  "quickplay:bots": () => ({}),
  "room:resume": (p) => {
    const code = roomCode(p.roomCode);
    return code && typeof p.playerId === "string" && UUID.test(p.playerId) && isString(p.token, 64, 16)
      ? { roomCode: code, playerId: p.playerId, token: p.token }
      : null;
  },
  "game:start": () => ({}),
  "answer:submit": (p) => (isRound(p.round) && isString(p.answer, 256) ? { round: p.round, answer: p.answer } : null),
  "vote:cast": (p) =>
    isRound(p.round) && typeof p.playerId === "string" && UUID.test(p.playerId) && typeof p.accept === "boolean"
      ? { round: p.round, playerId: p.playerId, accept: p.accept }
      : null,
  "room:leave": () => ({}),
  "room:sync": () => ({}),
  "room:rematch": () => ({}),
  "player:report": (p) => (typeof p.playerId === "string" && UUID.test(p.playerId) ? { playerId: p.playerId } : null),
};

/** 10 events in a burst, then 5 a second, per connection. */
function bucket(capacity = 10, perSecond = 5) {
  let tokens = capacity;
  let at = Date.now();
  return () => {
    const t = Date.now();
    tokens = Math.min(capacity, tokens + ((t - at) / 1000) * perSecond);
    at = t;
    if (tokens < 1) return false;
    tokens -= 1;
    return true;
  };
}

/**
 * options: { categories, web (a directory or null), socketPath, allowedOrigins (null: any),
 *            game: the engine's config, log }
 */
export function createFakeGame(options) {
  const log = options.log ?? (() => {});
  let closing = false;
  const http = createServer();
  http.headersTimeout = 5000;
  http.requestTimeout = 10_000;
  const socketPrefix = `${options.socketPath.replace(/\/+$/, "")}/`;

  const io = new Server(http, {
    path: options.socketPath,
    transports: ["websocket"],
    serveClient: false,
    maxHttpBufferSize: MAX_HTTP_BUFFER,
    pingInterval: 10_000,
    pingTimeout: 5_000,
    allowRequest: (req, callback) => {
      if (closing) return callback("not ready", false);
      const origin = req.headers.origin;
      const allowed = options.allowedOrigins === null || (origin !== undefined && options.allowedOrigins.includes(origin));
      callback(allowed ? null : "origin not allowed", allowed);
    },
  });

  const engine = createEngine({
    categories: options.categories,
    config: options.game,
    emit: (room, event, payload) => io.to(room).emit(event, payload),
  });

  io.on("connection", (socket) => {
    const data = socket.data;
    const take = bucket();
    let failedJoins = 0;

    function bound() {
      if (!data.roomCode || !data.playerId) throw new GameError("not_in_room");
      return { code: data.roomCode, playerId: data.playerId };
    }

    function guarded(work) {
      try {
        return work();
      } catch (err) {
        if (err instanceof GameError && (err.code === "not_found" || err.code === "bad_token") && ++failedJoins >= MAX_FAILED_JOINS) {
          setTimeout(() => socket.disconnect(true), 0); // after the reply goes out
        }
        throw err;
      }
    }

    /** One seat per connection: the seat held before is left once the new one is taken. */
    function bind(code, playerId, leavePrevious = true) {
      const prev = data.roomCode && data.playerId ? { code: data.roomCode, playerId: data.playerId } : null;
      data.roomCode = code;
      data.playerId = playerId;
      socket.join(code);
      if (!prev || (prev.code === code && prev.playerId === playerId)) return;
      if (prev.code !== code) socket.leave(prev.code);
      if (leavePrevious) engine.leave(prev.code, prev.playerId); // a rematch keeps the ended room's seat (ADR 0123)
    }

    function seat(j, leavePrevious = true) {
      bind(j.room.code, j.player.id, leavePrevious);
      return { roomCode: j.room.code, playerId: j.player.id, token: j.token, state: engine.snapshot(j.room) };
    }

    function on(event, handler) {
      socket.on(event, (payload, ack) => {
        if (typeof ack !== "function") return;
        if (!take()) return ack({ ok: false, error: "rate_limited" });
        const raw = payload ?? {};
        const parsed = isObject(raw) ? schemas[event](raw) : null;
        if (!parsed) return ack({ ok: false, error: "bad_request" });
        try {
          ack({ ok: true, ...(handler(parsed) ?? {}) });
        } catch (err) {
          if (err instanceof GameError) return ack({ ok: false, error: err.code });
          log("error", { msg: "event failed", event, err: String(err) });
          ack({ ok: false, error: "unavailable" });
        }
      });
    }

    const notClosing = () => {
      if (closing) throw new GameError("draining");
    };

    on("room:create", ({ nickname }) => {
      notClosing();
      return seat(engine.createPrivate(nickname, socket.id));
    });
    on("room:join", ({ roomCode: code, nickname }) => {
      notClosing();
      return seat(guarded(() => engine.joinPrivate(code, nickname, socket.id)));
    });
    on("quickplay:join", ({ nickname }) => {
      notClosing();
      return seat(engine.joinQuickplay(nickname, socket.id));
    });
    // Quick play now: bots take the free seats and round 1 starts (ADR 0127); the room:state that follows shows them.
    on("quickplay:bots", () => {
      notClosing();
      const { code, playerId } = bound();
      engine.addBots(code, playerId);
    });
    on("room:resume", ({ roomCode: code, playerId, token }) => {
      notClosing();
      const resumed = guarded(() => engine.resume(code, playerId, token, socket.id));
      bind(code, playerId);
      // The seat's older connection (another tab, or a dead socket not yet noticed) is closed.
      if (resumed.previousConn) io.sockets.sockets.get(resumed.previousConn)?.disconnect(true);
      return { token: resumed.token, state: resumed.state, myAnswer: engine.lockedAnswer(code, playerId) };
    });
    on("game:start", () => {
      const { code, playerId } = bound();
      engine.start(code, playerId);
    });
    on("answer:submit", ({ round, answer }) => {
      const { code, playerId } = bound();
      const stored = engine.answer(code, playerId, round, answer);
      // Acknowledged first, with the answer as stored; "did you mean …?" follows as its own event, to
      // this player only, for that same text.
      setImmediate(() => offerSuggestion(code, round, stored));
      return { answer: stored };
    });
    on("vote:cast", ({ round, playerId: owner, accept }) => {
      const { code, playerId } = bound();
      engine.vote(code, playerId, round, owner, accept);
    });
    on("room:leave", () => {
      const { code, playerId } = bound();
      engine.leave(code, playerId);
      socket.leave(code);
      delete data.roomCode;
      delete data.playerId;
    });
    on("room:rematch", () => {
      notClosing();
      const { code, playerId } = bound();
      return seat(engine.rematch(code, playerId, socket.id), false);
    });
    on("room:sync", () => {
      const { code, playerId } = bound();
      return { state: engine.sync(code), myAnswer: engine.lockedAnswer(code, playerId) };
    });
    on("player:report", ({ playerId: target }) => {
      const { code, playerId } = bound();
      const t = Date.now();
      const r = data.reports?.room === code ? data.reports : { room: code, ids: [], at: data.reports?.at ?? [] };
      r.at = r.at.filter((at) => t - at < REPORT_WINDOW_MS);
      data.reports = r;
      if (r.ids.includes(target)) return;
      if (r.at.length >= MAX_REPORTS) throw new GameError("too_many_reports");
      r.at.push(t);
      const names = engine.report(code, playerId, target);
      r.ids.push(target);
      log("info", { msg: "player reported", room_id: code, reporter_id: playerId, reported_id: target, ...names });
    });

    /** At most one suggestion a round per connection, after at most MAX_SUGGEST_LOOKUPS lookups. */
    function offerSuggestion(code, round, answer) {
      if (!suggestible(answer)) return; // short: no lookup, and none spent
      const key = `${code}:${round}`;
      if (data.suggest?.key !== key) data.suggest = { key, lookups: 0, shown: false };
      const s = data.suggest;
      if (s.shown || s.lookups >= MAX_SUGGEST_LOOKUPS || !socket.connected) return;
      s.lookups++;
      const word = engine.suggest(code, round, answer);
      if (!word) return;
      s.shown = true;
      socket.emit("answer:suggest", { round, answer, suggestion: word });
    }

    socket.on("disconnect", () => {
      if (data.roomCode && data.playerId) engine.disconnected(data.roomCode, data.playerId, socket.id);
    });
  });

  const web = options.web ? webHandler(options.web) : null;

  // Socket.IO answers its own path before this handler sees it.
  http.on("request", (req, res) => {
    const url = req.url ?? "/";
    if (url.startsWith(socketPrefix)) return;
    const send = (code, body) => {
      res.writeHead(code, { "Content-Type": "application/json" });
      res.end(req.method === "HEAD" ? undefined : JSON.stringify(body));
    };
    if (req.method !== "GET" && req.method !== "HEAD") return send(405, { error: "method_not_allowed" });
    const q = url.indexOf("?");
    const pathname = q === -1 ? url : url.slice(0, q);
    switch (pathname) {
      case "/healthz":
        return send(200, { status: "ok" });
      case "/readyz":
        return closing ? send(503, { status: "draining" }) : send(200, { status: "ready" });
      case "/version":
        return send(200, { version: "fake", node: process.version });
    }
    if (!web) return send(404, { error: "not_found" });
    web(req, res, pathname).catch((err) => {
      log("error", { msg: "serving a file failed", err: String(err) });
      if (!res.headersSent) send(500, { error: "internal" });
      else res.destroy();
    });
  });

  return {
    http,
    io,
    engine,

    /** Listens; resolves with the port (0 picks a free one). */
    start(port, host) {
      return new Promise((resolve, reject) => {
        http.once("error", reject);
        http.listen(port, host, () => {
          http.off("error", reject);
          resolve(http.address().port);
        });
      });
    },

    /** Refuses new connections, disconnects every player, stops the timers and closes the port. */
    close() {
      if (closing) return Promise.resolve();
      closing = true;
      engine.close();
      return new Promise((resolve) => {
        io.close(() => resolve()); // closes the HTTP server too
        http.closeAllConnections();
      });
    },
  };
}
