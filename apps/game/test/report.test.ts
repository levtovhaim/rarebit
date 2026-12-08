// Reporting a player (ADR 0134): a report that passes the room's checks writes one log line with fixed
// fields and nothing a reporter typed, counts once, and stores nothing; the connection's own limits
// (src/reports.ts) bound how many a client can send.
import { describe, expect, it } from "vitest";
import { checkReport, MAX_REPORTS, recordReport, REPORT_WINDOW_MS } from "../src/reports.js";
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

describe("a connection's reports", () => {
  const t = 1_700_000_000_000;

  it("allows MAX_REPORTS in the window, then refuses until the oldest leaves it", () => {
    let r = undefined as ReturnType<typeof checkReport>["reports"] | undefined;
    for (let i = 0; i < MAX_REPORTS; i++) {
      const c = checkReport(r, "ROOM", `p${i}`, t + i);
      expect(c.verdict).toBe("new");
      r = recordReport(c.reports, "ROOM", `p${i}`);
    }
    expect(checkReport(r, "ROOM", "p9", t + 10).verdict).toBe("limited");
    expect(checkReport(r, "ROOM", "p9", t + REPORT_WINDOW_MS).verdict).toBe("new"); // the first one left the window
  });

  it("acknowledges a player reported again in the same room without a new report, but not in another room", () => {
    const c = checkReport(undefined, "ROOM", "p1", t);
    const r = recordReport(c.reports, "ROOM", "p1");
    const again = checkReport(r, "ROOM", "p1", t + 1);
    expect(again.verdict).toBe("again");
    expect(again.reports.at).toHaveLength(1); // costs nothing
    const elsewhere = checkReport(r, "OTHER", "p1", t + 2);
    expect(elsewhere.verdict).toBe("new");
    expect(elsewhere.reports).toEqual({ room: "OTHER", ids: [], at: [t, t + 2] }); // the window follows the connection
  });

  it("counts a refused target against the window, but doesn't mark it reported", () => {
    let r = undefined as ReturnType<typeof checkReport>["reports"] | undefined;
    for (let i = 0; i < MAX_REPORTS; i++) r = checkReport(r, "ROOM", "self", t + i).reports; // never recorded
    expect(r!.ids).toEqual([]);
    expect(checkReport(r, "ROOM", "p1", t + 10).verdict).toBe("limited");
  });

  it("records a reported player only in the room the bookkeeping is for", () => {
    const r = { room: "ROOM", ids: ["p1"], at: [t] };
    expect(recordReport(r, "OTHER", "p2")).toBe(r);
    expect(recordReport(r, "ROOM", "p1")).toBe(r);
    expect(recordReport(r, "ROOM", "p2").ids).toEqual(["p1", "p2"]);
  });
});
