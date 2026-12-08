// The tab's title (src/title.ts): the room code first while in a room, the page's own title otherwise. The
// browser tests check the title a real page shows when a player opens a room and leaves it (tests/e2e).
import { describe, expect, it } from "vitest";
import { tabTitle } from "../src/title";

const base = "טיק טאק אות · ארץ עיר";

describe("tabTitle", () => {
  it("puts the room code before the page's title", () => {
    expect(tabTitle(base, "K7Q2MX")).toBe("K7Q2MX · טיק טאק אות · ארץ עיר");
  });

  it("is the page's own title outside a room", () => {
    expect(tabTitle(base, null)).toBe(base);
    expect(tabTitle(base, "")).toBe(base);
  });
});
