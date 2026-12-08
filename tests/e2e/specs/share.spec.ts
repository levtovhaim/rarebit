// Sending a private room's link from the lobby: the phone's share sheet where there is one, else the
// clipboard, and on a plain-HTTP page (no share sheet, no clipboard: both need a secure context) the
// browser's copy command on the link written out in the lobby. The link is the page's own address with
// the room code, so it holds whatever path prefix the page was served under, and opening it lets a second
// player in without typing the code.
//
// The share sheet, the clipboard and the copy command are replaced before the page loads, by what each
// browser has on a plain-HTTP page or on a phone, so every browser plays every case and nothing reaches
// the machine's own clipboard or share dialog.
import type { Page } from "@playwright/test";
import { createRoom, expect, openHome, test } from "../support/game";

interface Ways {
  share: boolean;
  clipboard: boolean;
  copyCommand: boolean;
}

interface Sent {
  via: "share" | "clipboard" | "copy";
  data: unknown;
}

async function giveWays(page: Page, ways: Ways): Promise<void> {
  await page.addInitScript((w: Ways) => {
    const sent: Sent[] = [];
    (window as unknown as { __e2eSent: Sent[] }).__e2eSent = sent;
    const nav = Navigator.prototype as unknown as Record<string, unknown>;
    if (w.share) {
      Object.defineProperty(nav, "share", { configurable: true, value: async (data: unknown) => void sent.push({ via: "share", data }) });
      Object.defineProperty(nav, "canShare", { configurable: true, value: () => true });
    } else {
      delete nav.share;
      delete nav.canShare;
    }
    const clipboard = w.clipboard ? { writeText: async (text: string) => void sent.push({ via: "clipboard", data: text }) } : undefined;
    Object.defineProperty(nav, "clipboard", { configurable: true, get: () => clipboard });
    const exec = Document.prototype.execCommand;
    Object.defineProperty(Document.prototype, "execCommand", {
      configurable: true,
      value(this: Document, command: string, ...rest: unknown[]) {
        if (command !== "copy") return (exec as (...a: unknown[]) => boolean).call(this, command, ...rest);
        // What the copy command would take: the selection in the focused field.
        const field = document.activeElement as HTMLInputElement | null;
        const selected = field?.value?.slice(field.selectionStart ?? 0, field.selectionEnd ?? 0) ?? "";
        sent.push({ via: "copy", data: selected });
        return w.copyCommand;
      },
    });
  }, ways);
}

/** The line under the button that says what happened (the reconnecting banner is a status too). */
const shareStatus = (page: Page) => page.locator(".share").getByRole("status");

const sent = (page: Page) => page.evaluate(() => (window as unknown as { __e2eSent: Sent[] }).__e2eSent);

/** The join link the lobby must give: the page's own directory, with the code. */
function expectedLink(page: Page, code: string): string {
  const url = new URL(page.url());
  return `${url.origin}${url.pathname.slice(0, url.pathname.lastIndexOf("/") + 1)}?room=${code}`;
}

test("the share sheet gets the room's link, and the link brings a second player in", async ({ host, guest }) => {
  await giveWays(host.page, { share: true, clipboard: true, copyCommand: true });
  const code = await createRoom(host);
  const link = expectedLink(host.page, code);
  await expect(host.page.getByLabel("קישור לחדר")).toHaveValue(link);

  await host.page.getByRole("button", { name: "שליחת קישור" }).click();
  await expect.poll(() => sent(host.page)).toHaveLength(1);
  const [only] = await sent(host.page);
  expect(only).toEqual({ via: "share", data: { title: "טיק טאק אות", text: expect.stringContaining(code), url: link } });
  await expect(shareStatus(host.page)).toHaveText("");

  // The guest opens the link: the code is filled in, so a nickname is all it takes.
  await openHome(guest.page, link);
  await expect(guest.page.getByLabel("קוד חדר")).toHaveValue(code);
  await guest.page.getByLabel("הכינוי שלכם").fill(guest.nickname);
  await guest.page.getByRole("button", { name: "הצטרפות" }).click();
  for (const p of [host, guest]) await expect(p.page.getByRole("heading", { name: "שחקנים · 2 מתוך 8" })).toBeVisible();
});

test("with no share sheet, the button copies the link to the clipboard and says so", async ({ host }) => {
  await giveWays(host.page, { share: false, clipboard: true, copyCommand: true });
  const code = await createRoom(host);
  await host.page.getByRole("button", { name: "העתקת קישור" }).click();
  await expect(shareStatus(host.page)).toHaveText("✓ הקישור הועתק: אפשר להדביק אותו בהודעה");
  expect(await sent(host.page)).toEqual([{ via: "clipboard", data: expectedLink(host.page, code) }]);
});

test("on a plain-HTTP page, the browser's copy command copies the link written in the lobby", async ({ host }) => {
  await giveWays(host.page, { share: false, clipboard: false, copyCommand: true });
  const code = await createRoom(host);
  await host.page.getByRole("button", { name: "העתקת קישור" }).click();
  await expect(shareStatus(host.page)).toHaveText("✓ הקישור הועתק: אפשר להדביק אותו בהודעה");
  expect(await sent(host.page)).toEqual([{ via: "copy", data: expectedLink(host.page, code) }]);
});

test("when nothing can copy, the link is selected for the player to copy", async ({ host }) => {
  await giveWays(host.page, { share: false, clipboard: false, copyCommand: false });
  const code = await createRoom(host);
  await host.page.getByRole("button", { name: "העתקת קישור" }).click();
  await expect(shareStatus(host.page)).toHaveText("הקישור מסומן למעלה: העתיקו אותו ושלחו");
  const field = host.page.getByLabel("קישור לחדר");
  await expect(field).toBeFocused();
  const selected = await field.evaluate((el: HTMLInputElement) => el.value.slice(el.selectionStart ?? 0, el.selectionEnd ?? 0));
  expect(selected).toBe(expectedLink(host.page, code));
});
