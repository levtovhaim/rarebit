// Sending the room's link: the share sheet, else the clipboard, else the browser's copy command on the
// link shown in the lobby, else the player copies it by hand. Without a secure context (plain HTTP) the
// browser gives neither a share sheet nor a clipboard, and the copy command is all that is left.
import { describe, expect, it, vi } from "vitest";
import { joinLink } from "../src/location";
import { browserWays, shareLink, type LinkToShare, type ShareWays } from "../src/share";

const link: LinkToShare = { title: "טיק טאק אות", text: "בואו לשחק טיק טאק אות. קוד החדר: K7Q2MX", url: joinLink("http://203.0.113.7", "/pr-12/", "K7Q2MX") };

const refusal = (name: string) => Object.assign(new Error(name), { name });

function ways(over: Partial<ShareWays> = {}) {
  const calls: string[] = [];
  const w: ShareWays = {
    share: vi.fn(async () => void calls.push("share")),
    writeText: vi.fn(async () => void calls.push("clipboard")),
    copyField: vi.fn(() => (calls.push("copy"), true)),
    ...over,
  };
  return { w, calls };
}

describe("sending the room's link", () => {
  it("hands it to the share sheet, with the page's own address, prefix included", async () => {
    const { w, calls } = ways();
    expect(await shareLink(link, w)).toBe("shared");
    expect(w.share).toHaveBeenCalledWith({ title: "טיק טאק אות", text: link.text, url: "http://203.0.113.7/pr-12/?room=K7Q2MX" });
    expect(calls).toEqual(["share"]);
  });

  it("stops when the player closes the sheet, and copies when the sheet refuses", async () => {
    const closed = ways({ share: async () => Promise.reject(refusal("AbortError")) });
    expect(await shareLink(link, closed.w)).toBe("dismissed");
    expect(closed.calls).toEqual([]);

    const refused = ways({ share: async () => Promise.reject(refusal("NotAllowedError")) });
    expect(await shareLink(link, refused.w)).toBe("copied");
    expect(refused.w.writeText).toHaveBeenCalledWith(link.url);
  });

  it("skips a sheet that can't take the link", async () => {
    const { w, calls } = ways({ canShare: () => false });
    expect(await shareLink(link, w)).toBe("copied");
    expect(calls).toEqual(["clipboard"]);
  });

  it("copies to the clipboard where there's no sheet (a desktop browser)", async () => {
    const { w, calls } = ways({ share: undefined });
    expect(await shareLink(link, w)).toBe("copied");
    expect(w.writeText).toHaveBeenCalledWith(link.url);
    expect(calls).toEqual(["clipboard"]);
  });

  it("on plain HTTP (neither a sheet nor a clipboard), copies the link shown on the page", async () => {
    const { w, calls } = ways({ share: undefined, writeText: undefined });
    expect(await shareLink(link, w)).toBe("copied");
    expect(calls).toEqual(["copy"]);
  });

  it("falls to the copy command when the clipboard refuses, and to the player when that fails too", async () => {
    const denied = ways({ share: undefined, writeText: async () => Promise.reject(refusal("NotAllowedError")) });
    expect(await shareLink(link, denied.w)).toBe("copied");
    expect(denied.calls).toEqual(["copy"]);

    const nothing = ways({ share: undefined, writeText: undefined, copyField: () => false });
    expect(await shareLink(link, nothing.w)).toBe("manual");
  });

  it("takes from the browser only the ways it has, called on the browser's own object", async () => {
    const copyField = () => true;
    // Plain HTTP: no share, no canShare, no clipboard.
    expect(browserWays({}, copyField)).toEqual({ share: undefined, canShare: undefined, writeText: undefined, copyField });

    const nav = {
      seen: [] as unknown[],
      async share(this: { seen: unknown[] }, d: LinkToShare) {
        this.seen.push(d.url);
      },
      canShare: () => true,
      clipboard: {
        seen: [] as string[],
        async writeText(this: { seen: string[] }, t: string) {
          this.seen.push(t);
        },
      },
    };
    const w = browserWays(nav, copyField);
    await w.share!(link);
    await w.writeText!(link.url);
    expect(nav.seen).toEqual([link.url]);
    expect(nav.clipboard.seen).toEqual([link.url]);
    expect(w.canShare!(link)).toBe(true);
  });
});
