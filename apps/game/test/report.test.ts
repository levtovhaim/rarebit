// Reporting a player (ADR 0134): a report that passes the room's checks writes one log line with fixed
// fields and nothing a reporter typed, counts once per reporter, reported player and room, and changes
// nothing in the room. How many a client can send is the address's report limit (src/limits.ts).
import { describe, expect, it } from "vitest";
import { visible } from "../src/engine.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

type Harness = ReturnType<typeof engineHarness>;

const reports = async (h: Harness) =>
  (await h.metrics.registry.getSingleMetricAsString("game_player_reports_total")).split("\n").filter((l) => !l.startsWith("#"));

const reported = (logs: Record<string, unknown>[]) => logs.filter((l) => l.msg === "player reported");

/** A private game of two, with round 1 running; every info line the engine logs goes in `logs`. */
async function inRound() {
  const logs: Record<string, unknown>[] = [];
  const h = engineHarness({ MAX_ROUNDS: "2" }, {}, { logs });
  const { code, host, guest } = await privateRoom(h);
  await h.engine.start(code, host.player.id);
  await h.next(code); // round 1
  return { h, logs, code, host: host.player.id, guest: guest.player.id };
}

describe("a report", () => {
  it("writes one line with the room, both players and the reported answer as stored, and counts it", async () => {
    const { h, logs, code, host, guest } = await inRound();
    await h.engine.answer(code, guest, 1, "  אטלנטיס ");
    await h.engine.report(code, host, guest);

    const lines = reported(logs);
    expect(lines).toHaveLength(1);
    expect(lines[0]).toMatchObject({
      level: "info",
      room_id: code,
      room_type: "private",
      round: 1,
      phase: "round",
      reporter_id: host,
      reporter_nickname: "דני",
      reported_id: guest,
      reported_nickname: "רותי",
      reported_answer: "אטלנטיס",
    });
    // Fixed fields only: nothing else, so nothing a reporter types can reach the log.
    const fields = Object.keys(lines[0]!).filter((k) => !["level", "time", "service", "version", "msg"].includes(k));
    expect(fields.sort()).toEqual(
      ["phase", "reported_answer", "reported_id", "reported_nickname", "reporter_id", "reporter_nickname", "room_id", "room_type", "round"].sort(),
    );
    expect(await reports(h)).toEqual(["game_player_reports_total 1"]);
  });

  it("logs an empty answer before the first round and before the player answered", async () => {
    const logs: Record<string, unknown>[] = [];
    const h = engineHarness({}, {}, { logs });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.report(code, host.player.id, guest.player.id); // the lobby: round 0
    await h.engine.start(code, host.player.id);
    await h.next(code);
    await h.engine.report(code, guest.player.id, host.player.id); // round 1, no answer yet
    expect(reported(logs).map((l) => [l.phase, l.round, l.reported_answer])).toEqual([
      ["lobby", 0, ""],
      ["round", 1, ""],
    ]);
  });

  it("still has the round's answer in the results, and can report a player who left", async () => {
    const { h, logs, code, host, guest } = await inRound();
    await h.engine.answer(code, guest, 1, "ארגנטינה");
    await h.next(code); // results of round 1
    await h.engine.leave(code, guest);
    await h.engine.report(code, host, guest);
    expect(reported(logs)[0]).toMatchObject({ round: 1, reported_id: guest, reported_answer: "ארגנטינה" });
  });

  it.each([
    ["the reporter themself", "self", "not_allowed"],
    ["an id that isn't in the room", "stranger", "not_allowed"],
  ])("refuses %s, and logs and counts nothing", async (_name, who, error) => {
    const { h, logs, code, host } = await inRound();
    const target = who === "self" ? host : "00000000-0000-4000-8000-000000000000";
    await expect(h.engine.report(code, host, target)).rejects.toMatchObject({ code: error });
    expect(reported(logs)).toEqual([]);
    expect(await reports(h)).toEqual(["game_player_reports_total 0"]);
  });

  it("refuses a reporter who isn't in the room, who left it, or a room that's gone", async () => {
    const { h, code, host, guest } = await inRound();
    await expect(h.engine.report(code, "00000000-0000-4000-8000-000000000000", host)).rejects.toMatchObject({ code: "not_in_room" });
    await expect(h.engine.report("ZZZZ", host, guest)).rejects.toMatchObject({ code: "not_in_room" });
    await h.engine.leave(code, guest);
    await expect(h.engine.report(code, guest, host)).rejects.toMatchObject({ code: "not_in_room" });
  });

  it("after the game: a player who gave up the seat can't report, and can still be reported", async () => {
    const logs: Record<string, unknown>[] = [];
    const h = engineHarness({ MAX_ROUNDS: "1" }, {}, { logs });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, guest.player.id, 1, "ארגנטינה");
    let room = await h.next(code);
    while (room.phase !== "ended") room = await h.next(code);
    await h.engine.leave(code, guest.player.id); // from the final ranking: the seat given up
    await expect(h.engine.report(code, guest.player.id, host.player.id)).rejects.toMatchObject({ code: "not_in_room" });
    await h.engine.report(code, host.player.id, guest.player.id);
    expect(reported(logs)).toHaveLength(1);
    expect(reported(logs)[0]).toMatchObject({ phase: "ended", round: 1, reported_id: guest.player.id, reported_answer: "ארגנטינה" });
  });

  it("refuses a bot: there is no one behind it to report", async () => {
    const logs: Record<string, unknown>[] = [];
    const h = engineHarness({}, {}, { logs });
    const me = await h.engine.joinQuickplay("דני", "conn-1");
    await h.engine.addBots(me.room.code, me.player.id);
    const bot = (await h.room(me.room.code)).players.find((p) => p.bot)!;
    await expect(h.engine.report(me.room.code, me.player.id, bot.id)).rejects.toMatchObject({ code: "not_allowed" });
    expect(reported(logs)).toEqual([]);
  });

  it("changes nothing in the room", async () => {
    const { h, code, host, guest } = await inRound();
    const before = JSON.stringify(await h.room(code));
    const events = h.events.length;
    await h.engine.report(code, host, guest);
    expect(JSON.stringify(await h.room(code))).toBe(before);
    expect(h.events).toHaveLength(events);
  });
});

describe("once per reporter, reported player and room", () => {
  it("logs a repeat from the same reporter once, and the other way round on its own", async () => {
    const { h, logs, code, host, guest } = await inRound();
    expect(await h.engine.report(code, host, guest)).toBe(true);
    expect(await h.engine.report(code, host, guest)).toBe(false); // a reconnect or another pod: the same
    expect(await h.engine.report(code, guest, host)).toBe(true);
    expect(reported(logs).map((l) => [l.reporter_id, l.reported_id])).toEqual([
      [host, guest],
      [guest, host],
    ]);
    expect(await reports(h)).toEqual(["game_player_reports_total 2"]);
  });

  it("logs one line for two reports sent at once", async () => {
    const { h, logs, code, host, guest } = await inRound();
    const results = await Promise.all([h.engine.report(code, host, guest), h.engine.report(code, host, guest)]);
    expect(results.sort()).toEqual([false, true]);
    expect(reported(logs)).toHaveLength(1);
  });

  it("refuses before it remembers: a refused report doesn't use up the pair", async () => {
    const { h, logs, code, host, guest } = await inRound();
    await expect(h.engine.report(code, host, host)).rejects.toMatchObject({ code: "not_allowed" });
    expect(await h.engine.report(code, host, guest)).toBe(true);
    expect(reported(logs)).toHaveLength(1);
  });
});

describe("the answer as the log shows it", () => {
  it("writes out invisible and control characters, and leaves letters, spaces and punctuation alone", () => {
    expect(visible("אט\u{200b}לנטיס")).toBe("אט\\u{200b}לנטיס");
    expect(visible("\u{202e}סיטנלטא")).toBe("\\u{202e}סיטנלטא");
    expect(visible("a\u{7}b\u{2066}c")).toBe("a\\u{7}b\\u{2066}c");
    expect(visible("ניו יורק, ארה\"ב - 'אמריקה'")).toBe("ניו יורק, ארה\"ב - 'אמריקה'");
  });

  it("logs the reported answer with them written out", async () => {
    const { h, logs, code, host, guest } = await inRound();
    await h.engine.answer(code, guest, 1, "אט\u{200b}לנטיס");
    await h.engine.report(code, host, guest);
    expect(reported(logs)[0]!.reported_answer).toBe("אט\\u{200b}לנטיס");
  });
});
