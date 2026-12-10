import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { request } from "node:http";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { createFakeGame } from "../lib/server.mjs";
import { SECURITY_HEADERS } from "../lib/web.mjs";
import { loadCategories } from "../lib/words.mjs";
import { connect, webDir, wordsDir } from "./helpers.mjs";

const repo = fileURLToPath(new URL("../../../", import.meta.url));
const game = {
  roundSeconds: 3,
  voteSeconds: 2,
  resultsSeconds: 1,
  maxRounds: 1,
  maxStrikes: 3,
  seed: 1,
  quickplayMinPlayers: 3,
  quickplayCountdownSeconds: 15,
};

let app;
let base;
const logs = [];
before(async () => {
  app = createFakeGame({ categories: loadCategories(wordsDir()), web: webDir(), socketPath: "/socket.io", allowedOrigins: null, game, log: (_level, line) => logs.push(line) });
  base = `http://127.0.0.1:${await app.start(0, "127.0.0.1")}`;
});
after(() => app.close());

const get = (path, init) => fetch(`${base}${path}`, { redirect: "manual", ...init });
/** The path exactly as given: fetch would resolve "." and ".." segments (%2e included) first. */
const rawStatus = (path) =>
  new Promise((resolve, reject) => {
    const req = request(`${base}/`, { path }, (res) => {
      res.resume();
      resolve(res.statusCode);
    });
    req.on("error", reject);
    req.end();
  });

test("runtime endpoints", async () => {
  assert.deepEqual(await (await get("/healthz")).json(), { status: "ok" });
  assert.deepEqual(await (await get("/readyz")).json(), { status: "ready" });
  assert.equal((await (await get("/version")).json()).version, "fake");
  assert.equal((await get("/healthz", { method: "POST" })).status, 405);
});

test("the web UI: the page at any prefix, assets under any prefix, a redirect, 404s", async () => {
  for (const path of ["/", "/pr-12/", "/a/b/", "/?room=ABC234"]) {
    const res = await get(path);
    assert.equal(res.status, 200, path);
    assert.equal(res.headers.get("content-type"), "text/html; charset=utf-8");
    assert.equal(res.headers.get("cache-control"), "no-cache");
    assert.match(await res.text(), /<!doctype html>/);
  }
  for (const path of ["/assets/index-Ab12.js", "/pr-12/assets/index-Ab12.js"]) {
    const res = await get(path);
    assert.equal(res.status, 200, path);
    assert.equal(res.headers.get("content-type"), "text/javascript; charset=utf-8");
    assert.equal(res.headers.get("cache-control"), "public, max-age=31536000, immutable");
    assert.equal(await res.text(), "console.log(1)");
  }
  assert.equal((await get("/assets/font-Cd34.woff2")).headers.get("content-type"), "font/woff2");
  for (const path of ["/recover.js", "/pr-12/recover.js"]) {
    const res = await get(path);
    assert.equal(res.status, 200, path);
    assert.equal(res.headers.get("content-type"), "text/javascript; charset=utf-8");
    assert.equal(res.headers.get("cache-control"), "no-cache", `${path}: its name never changes, so it's revalidated`);
    assert.equal(await res.text(), "void 0");
  }
  const redirect = await get("/pr-12?room=ABC234");
  assert.equal(redirect.status, 301);
  assert.equal(redirect.headers.get("location"), "/pr-12/");
  for (const path of ["/assets/missing.js", "/pr-12/assets/missing.css"]) {
    const res = await get(path);
    assert.equal(res.status, 404, path);
    assert.equal(res.headers.get("cache-control"), "no-store", `${path}: a missing asset's 404 is never stored (ADR 0147)`);
  }
  for (const path of ["/secret.txt", "/index.html", "/recover.json", "/assets/recover.js"]) {
    const res = await get(path);
    assert.equal(res.status, 404, path);
    assert.notEqual(res.headers.get("cache-control"), "no-cache", `${path}: not the page's guard`);
    if (!path.startsWith("/assets/")) assert.equal(res.headers.get("cache-control"), null, `${path}: a 404 isn't cached`);
  }
  for (const path of ["/assets/..", "/assets/../secret.txt", "/x/../secret.txt", "/assets/%2e%2e", "/../secret.txt"]) {
    assert.equal(await rawStatus(path), 404, path);
  }
  const head = await get("/", { method: "HEAD" });
  assert.equal(head.status, 200);
  assert.equal(await head.text(), "");
});

test("the web UI's security headers are nginx.conf's, on every response", async () => {
  const conf = readFileSync(`${repo}apps/web/nginx.conf`, "utf8");
  const fromNginx = {};
  // Every header nginx adds `always`, but Cache-Control: that one is per location, checked above.
  for (const m of conf.matchAll(/^\s*add_header\s+([A-Za-z-]+)\s+(?:"([^"]*)"|(\S+))\s+always;/gm)) {
    if (m[1] !== "Cache-Control") fromNginx[m[1]] = m[2] ?? m[3];
  }
  assert.deepEqual(SECURITY_HEADERS, fromNginx);
  for (const path of ["/", "/assets/index-Ab12.js", "/assets/missing.js", "/recover.js", "/missing.txt", "/pr-12"]) {
    const res = await get(path);
    for (const [name, value] of Object.entries(fromNginx)) assert.equal(res.headers.get(name), value, `${path}: ${name}`);
  }
});

test("the protocol over a WebSocket: create, join, start, answer, results, the end", async () => {
  const host = connect(base);
  const guest = connect(base);
  await Promise.all([host.ready, guest.ready]);
  const created = await host.emit("room:create", { nickname: "דנה" });
  assert.equal(created.ok, true);
  assert.deepEqual(Object.keys(created).sort(), ["ok", "playerId", "roomCode", "state", "token"]);
  const hostSees = host.next("room:state", (s) => s.players.length === 2); // the join, pushed to the host
  const joined = await guest.emit("room:join", { roomCode: ` ${created.roomCode.toLowerCase()} `, nickname: "אבי" });
  assert.equal(joined.ok, true);
  assert.equal(joined.roomCode, created.roomCode);
  await hostSees;

  assert.deepEqual(await guest.emit("game:start", {}), { ok: false, error: "not_host" });
  const roundStart = host.next("round:start");
  assert.deepEqual(await host.emit("game:start", {}), { ok: true });
  const r = await roundStart;
  assert.equal(r.letter, "א");
  // Acknowledged with the answer as stored, and handed back by room:sync while the round runs (ADR 0122).
  assert.deepEqual(await host.emit("answer:submit", { round: r.round, answer: "  אריה " }), { ok: true, answer: "אריה" });
  assert.deepEqual((await host.emit("room:sync", {})).myAnswer, { round: 1, answer: "אריה" });
  assert.equal((await guest.emit("room:sync", {})).myAnswer, null);
  const offered = guest.next("answer:suggest");
  assert.deepEqual(await guest.emit("answer:submit", { round: r.round, answer: "אלפקקה" }), { ok: true, answer: "אלפקקה" });
  const suggestion = await offered;
  assert.deepEqual(suggestion, { round: 1, answer: "אלפקקה", suggestion: "אלפקה" });
  assert.deepEqual(await guest.emit("answer:submit", { round: r.round, answer: "ארנב" }), { ok: true, answer: "ארנב" });

  const [results, end] = await Promise.all([guest.next("round:results", () => true, 6000), guest.next("game:end", () => true, 6000)]);
  assert.equal(guest.of("answer:suggest").length, 1, "one suggestion a round");
  assert.deepEqual(results.answers.map((a) => [a.nickname, a.verdict, a.points]), [
    ["דנה", "valid", 10],
    ["אבי", "valid", 10],
  ]);
  assert.equal(end.winners.length, 2);
  const synced = await host.emit("room:sync", {});
  assert.equal(synced.state.phase, "ended");
  assert.equal(synced.myAnswer, null, "no locked answer once the round is over");
  await Promise.all([host.close(), guest.close()]);
});

test("a rematch over the WebSocket: both players into one new room, seated like a create (ADR 0123)", async () => {
  const host = connect(base);
  const guest = connect(base);
  await Promise.all([host.ready, guest.ready]);
  const created = await host.emit("room:create", { nickname: "דנה" });
  await guest.emit("room:join", { roomCode: created.roomCode, nickname: "אבי" });
  assert.deepEqual(await host.emit("room:rematch", {}), { ok: false, error: "not_allowed" }); // the game hasn't ended
  const end = guest.next("game:end", () => true, 8000);
  await host.emit("game:start", {});
  await end;

  const seeWaiting = host.next("room:state", (st) => st.rematch?.players.length === 1);
  const g = await guest.emit("room:rematch", {});
  assert.equal(g.ok, true);
  assert.deepEqual(Object.keys(g).sort(), ["ok", "playerId", "roomCode", "state", "token"]);
  assert.notEqual(g.roomCode, created.roomCode);
  assert.equal(g.state.phase, "lobby");
  assert.equal(g.state.hostId, g.playerId);
  // The host, still on the final ranking, sees who's waiting.
  const ranking = await seeWaiting;
  assert.equal(ranking.phase, "ended");
  assert.equal(ranking.players.find((p) => p.id === ranking.rematch.players[0]).nickname, "אבי");

  const h = await host.emit("room:rematch", {});
  assert.equal(h.roomCode, g.roomCode);
  assert.deepEqual(h.state.players.map((p) => p.nickname), ["אבי", "דנה"]);
  // Both sockets are in the new room: its host starts it, and both get the round.
  const starts = Promise.all([host.next("round:start"), guest.next("round:start")]);
  assert.deepEqual(await guest.emit("game:start", {}), { ok: true });
  await starts;
  await Promise.all([host.close(), guest.close()]);
});

test("quick play against bots over the WebSocket (ADR 0127)", async () => {
  const c = connect(base);
  await c.ready;
  assert.deepEqual(await c.emit("quickplay:bots", {}), { ok: false, error: "not_in_room" });
  const created = await c.emit("room:create", { nickname: "דנה" });
  assert.deepEqual(await c.emit("quickplay:bots", {}), { ok: false, error: "not_allowed" }); // a private room
  await c.emit("room:leave", {});
  const joined = await c.emit("quickplay:join", { nickname: "דנה" });
  assert.equal(joined.ok, true);
  assert.notEqual(joined.roomCode, created.roomCode);
  assert.deepEqual(
    joined.state.players.map((p) => p.bot),
    [false],
  );

  const withBots = c.next("room:state", (s) => s.players.some((p) => p.bot));
  const roundStart = c.next("round:start", () => true, 2000); // at once, not after a countdown
  assert.deepEqual(await c.emit("quickplay:bots", {}), { ok: true });
  const s = await withBots;
  assert.equal(s.players.filter((p) => p.bot).length, 3);
  assert.equal(s.phase, "countdown");
  await roundStart;
  assert.deepEqual(await c.emit("quickplay:bots", {}), { ok: true }); // asked again: nothing changes
  assert.equal((await c.emit("room:sync", {})).state.players.length, 4);
  await c.close();
});

test("the protocol: bad payloads, no seat, no ack, the rate limit", async () => {
  const c = connect(base);
  await c.ready;
  assert.deepEqual(await c.emit("room:create", { nickname: 5 }), { ok: false, error: "bad_request" });
  assert.deepEqual(await c.emit("room:create", ["דנה"]), { ok: false, error: "bad_request" });
  assert.deepEqual(await c.emit("room:join", { roomCode: "ABC1O0", nickname: "דנה" }), { ok: false, error: "bad_request" });
  assert.deepEqual(await c.emit("answer:submit", { round: 0, answer: "x" }), { ok: false, error: "bad_request" });
  assert.deepEqual(await c.emit("answer:submit", { round: 1, answer: "x" }), { ok: false, error: "not_in_room" });
  assert.deepEqual(await c.emit("room:sync", {}), { ok: false, error: "not_in_room" });
  c.send("room:create", { nickname: "דנה" }); // no ack: ignored
  const replies = await Promise.all(Array.from({ length: 12 }, () => c.emit("room:sync", {})));
  assert.ok(replies.some((x) => x.error === "rate_limited"), JSON.stringify(replies));
  await c.close();
});

test("a resume mid-round hands back the answer locked in (ADR 0122)", async () => {
  const host = connect(base);
  const guest = connect(base);
  await Promise.all([host.ready, guest.ready]);
  const created = await host.emit("room:create", { nickname: "דנה" });
  await guest.emit("room:join", { roomCode: created.roomCode, nickname: "אבי" });
  const roundStart = host.next("round:start");
  await host.emit("game:start", {});
  const r = await roundStart;
  await host.emit("answer:submit", { round: r.round, answer: "אריה" });

  const again = connect(base); // the reloaded page
  await again.ready;
  const resumed = await again.emit("room:resume", { roomCode: created.roomCode, playerId: created.playerId, token: created.token });
  assert.equal(resumed.ok, true);
  assert.equal(resumed.state.phase, "round");
  assert.deepEqual(resumed.myAnswer, { round: r.round, answer: "אריה" });
  await host.closed;
  await Promise.all([again.close(), guest.close()]);
});

test("one seat per connection, resume with a new token, the old tab closed, the failed-join limit", async () => {
  const a = connect(base);
  await a.ready;
  const first = await a.emit("room:create", { nickname: "דנה" });
  const second = await a.emit("room:create", { nickname: "דנה" }); // leaves the first room
  assert.equal(second.ok, true);
  const b = connect(base);
  await b.ready;
  assert.deepEqual(await b.emit("room:join", { roomCode: first.roomCode, nickname: "אבי" }), { ok: false, error: "not_found" }); // emptied and gone

  const resumed = await b.emit("room:resume", { roomCode: second.roomCode, playerId: second.playerId, token: second.token });
  assert.equal(resumed.ok, true);
  assert.notEqual(resumed.token, second.token);
  await a.closed; // the older connection is closed
  assert.deepEqual(await b.emit("room:resume", { roomCode: second.roomCode, playerId: second.playerId, token: second.token }), { ok: false, error: "bad_token" });

  const c = connect(base);
  await c.ready;
  for (let i = 0; i < 5; i++) await c.emit("room:join", { roomCode: "ZZZZZZ", nickname: "אבי" });
  await c.closed; // closed after the fifth refusal
  await b.close();
});

test("a report over the WebSocket: the game's checks, logged once per reporter, reported player and room (ADR 0134)", async () => {
  const a = connect(base);
  const b = connect(base);
  const c = connect(base);
  await Promise.all([a.ready, b.ready, c.ready]);
  const host = await a.emit("room:create", { nickname: "דנה" });
  const guest = await b.emit("room:join", { roomCode: host.roomCode, nickname: "אבי" });
  const stranger = "00000000-0000-4000-8000-000000000000";
  assert.deepEqual(await c.emit("player:report", { playerId: host.playerId }), { ok: false, error: "not_in_room" });
  assert.deepEqual(await b.emit("player:report", { playerId: "not-an-id" }), { ok: false, error: "bad_request" });
  assert.deepEqual(await b.emit("player:report", { playerId: host.playerId }), { ok: true });
  assert.deepEqual(await b.emit("player:report", { playerId: host.playerId }), { ok: true }); // again: no second report
  assert.deepEqual(await b.emit("player:report", { playerId: guest.playerId }), { ok: false, error: "not_allowed" });
  assert.deepEqual(await b.emit("player:report", { playerId: stranger }), { ok: false, error: "not_allowed" });
  assert.deepEqual(await a.emit("player:report", { playerId: guest.playerId }), { ok: true }); // the other way round is another report
  const reported = logs.filter((l) => l.msg === "player reported" && l.room_id === host.roomCode);
  assert.deepEqual(
    reported.map((l) => [l.reporter_id, l.reported_id, l.reporter, l.reported]),
    [
      [guest.playerId, host.playerId, "אבי", "דנה"],
      [host.playerId, guest.playerId, "דנה", "אבי"],
    ],
  );
  await Promise.all([a.close(), b.close(), c.close()]);
});

test("server.mjs: starts, serves, refuses bad options, and stops cleanly on SIGTERM", { timeout: 15_000 }, async (t) => {
  const bad = spawn(process.execPath, ["server.mjs", "--round-seconds", "1"], { cwd: fileURLToPath(new URL("..", import.meta.url)) });
  assert.equal(await new Promise((resolve) => bad.on("exit", resolve)), 2);

  const child = spawn(process.execPath, ["server.mjs", "--port", "0", "--web", webDir(), "--words", wordsDir()], {
    cwd: fileURLToPath(new URL("..", import.meta.url)),
  });
  const exited = new Promise((resolve) => child.on("exit", (code, signal) => resolve({ code, signal })));
  const listening = await new Promise((resolve, reject) => {
    let out = "";
    child.stdout.on("data", (d) => {
      out += d;
      const line = out.split("\n").find((l) => l.includes('"listening"'));
      if (line) resolve(JSON.parse(line));
    });
    child.on("exit", () => reject(new Error(`exited early: ${out}`)));
  });
  assert.equal((await fetch(`${listening.url}/`)).status, 200);
  if (process.platform === "win32") {
    t.diagnostic("Windows has no SIGTERM to send: the clean stop is checked on Linux and macOS");
    child.kill();
    await exited;
    return;
  }
  child.kill("SIGTERM");
  assert.deepEqual(await exited, { code: 0, signal: null });
});
