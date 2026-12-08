// A nickname someone in the room already has: a private room refuses it (nickname_taken), ignoring letter
// case and spacing, so the friend who typed it picks another; a public room numbers it ("דני 2"), since
// strangers in quick play can't agree on names. The Redis tests cover quick play's numbering across pods.
import { describe, expect, it } from "vitest";
import { engineHarness, privateRoom } from "./engine-harness.js";

const nicknames = async (h: ReturnType<typeof engineHarness>, code: string) =>
  (await h.room(code)).players.map((p) => p.nickname);

describe("a nickname already in a private room", () => {
  it("is refused, and the room stays as it was", async () => {
    const h = engineHarness();
    const { code } = await privateRoom(h); // דני and רותי
    const emitted = h.events.length;
    await expect(h.engine.joinPrivate(code, "רותי", "conn-c")).rejects.toMatchObject({ code: "nickname_taken" });
    expect(await nicknames(h, code)).toEqual(["דני", "רותי"]);
    expect(h.events.length).toBe(emitted); // nothing sent to the room
  });

  it("is refused whatever its letter case or spacing", async () => {
    const h = engineHarness();
    const host = await h.engine.createPrivate("Dani", "conn-host");
    const code = host.room.code;
    for (const nick of ["Dani", "dani", "DANI", "  dAnI  "]) {
      await expect(h.engine.joinPrivate(code, nick, `conn-${nick}`)).rejects.toMatchObject({ code: "nickname_taken" });
    }
    expect(await nicknames(h, code)).toEqual(["Dani"]);
  });

  it("is free again once its player left the lobby", async () => {
    const h = engineHarness();
    const { code, guest } = await privateRoom(h);
    await h.engine.leave(code, guest.player.id);
    const again = await h.engine.joinPrivate(code, "רותי", "conn-c");
    expect(again.player.nickname).toBe("רותי");
    expect(await nicknames(h, code)).toEqual(["דני", "רותי"]);
  });
});

describe("a nickname already in a public room", () => {
  it("gets the next number", async () => {
    const h = engineHarness();
    const joined = [
      await h.engine.joinQuickplay("דני", "conn-a"),
      await h.engine.joinQuickplay("דני", "conn-b"),
      await h.engine.joinQuickplay("דני", "conn-c"),
    ];
    const code = joined[0]!.room.code;
    expect(joined.every((j) => j.room.code === code)).toBe(true);
    expect(joined.map((j) => j.player.nickname)).toEqual(["דני", "דני 2", "דני 3"]);
    expect(await nicknames(h, code)).toEqual(["דני", "דני 2", "דני 3"]);
  });

  it("matches it whatever its letter case, and keeps the joiner's own spelling", async () => {
    const h = engineHarness();
    const first = await h.engine.joinQuickplay("Dani", "conn-a");
    const second = await h.engine.joinQuickplay("DANI", "conn-b");
    expect(second.room.code).toBe(first.room.code);
    expect(second.player.nickname).toBe("DANI 2");
  });

  it("skips a number another player already has as their name", async () => {
    const h = engineHarness();
    const first = await h.engine.joinQuickplay("דני", "conn-a");
    await h.engine.joinQuickplay("דני 2", "conn-b"); // a player who picked that name
    const third = await h.engine.joinQuickplay("דני", "conn-c");
    expect(third.player.nickname).toBe("דני 3");
    expect(await nicknames(h, first.room.code)).toEqual(["דני", "דני 2", "דני 3"]);
  });
});
