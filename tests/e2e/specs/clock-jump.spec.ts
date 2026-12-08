// The page's clock jumps forward just as a player sends an answer: the wall clock of a Windows CI runner
// does early in a job (#287), a phone's does when its time is corrected, and a tab's seems to when it comes
// back from the background. The connection's ping then looks overdue at the moment of sending, so
// socket.io-client holds the answer back and closes the connection, and the page reconnects. The answer
// must still be taken in its round: the page resends it as soon as it's back, not when its reply times out.
import { createRoom, expect, joinRoom, lineOf, PHASE_TIMEOUT, resultLines, test } from "../support/game";

/** Under the 6 s the page waits for a reply on a live connection (apps/web/src/connection.ts). */
const RESENT_WITHIN = 4_500;
/** More than the game's 10 s ping interval and 5 s ping timeout together. */
const JUMP = 20_000;
/** Any answer: the test checks that the game took it, not its verdict. */
const WORD = "אבטיח";

test("an answer sent as the clock jumps forward is taken in its round", async ({ host, guest }) => {
  const sockets: string[] = [];
  guest.page.on("websocket", (ws) => sockets.push(ws.url()));
  // Playwright's clock in place of the guest page's own, from its first script on. It runs at real time
  // until the test holds it.
  await guest.page.clock.install();
  await joinRoom(guest, await createRoom(host));

  // The guest's timers held from before the round, so that the round's timer can't read the jumped time
  // and close the field before the answer goes: the real jump gives the player a fraction of a second too.
  // Pushes from the game still arrive and show. The time is the page's own: on a Windows runner the
  // test's clock may be the one jumping.
  const at = (await guest.page.evaluate(() => Date.now())) + 1000;
  await guest.page.clock.pauseAt(at);
  await host.page.getByRole("button", { name: "התחלת המשחק" }).click();
  await expect(guest.page.getByText(/^סיבוב 1 מתוך \d+$/)).toBeVisible({ timeout: PHASE_TIMEOUT });
  const field = guest.page.getByRole("textbox", { name: /ב־.׳$/ });
  await field.fill(WORD);

  // The jump, then the answer: its send finds the connection's ping overdue and drops the connection.
  await guest.page.clock.setSystemTime(at + JUMP);
  await field.press("Enter");
  await guest.page.clock.resume();
  // The tab is in view again, so the page reconnects at once rather than after its random 0–2 s pause
  // (connection.ts): a 5-second round leaves no room for both on a slow machine.
  await guest.page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")));

  // Back, and the answer taken, before a reply on a live connection would even have timed out.
  const locked = guest.page.getByRole("group", { name: "התשובה שלכם" });
  await expect(locked.locator(".locked-answer")).toHaveText(WORD, { timeout: RESENT_WITHIN });
  await expect(locked.getByText("✓ נקלטה")).toBeVisible();
  await expect(field).toHaveValue("");
  await expect(guest.page.getByRole("status").filter({ hasText: "החיבור נפל" })).toBeHidden();
  expect(sockets, "the send dropped the connection, and the page opened a new one").toHaveLength(2);

  // The game has it as the guest's answer for the round.
  const lines = await resultLines(guest.page, 1);
  await expect(lineOf(lines, guest.nickname).locator(".answer")).toHaveText(WORD);
});
