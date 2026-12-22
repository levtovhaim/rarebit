// Reduced motion (prefers-reduced-motion: reduce): nothing on the page animates or transitions, and the
// round's last seconds still stand out, by size and shape rather than by colour alone. The other player
// keeps the default setting, so the same round shows that these checks can tell the two apart.
import type { Page } from "@playwright/test";
import { expect, startGame, test } from "../support/game";

interface Look {
  /** The first urgent square's animation, and the horizontal scale of its transform. */
  animation: string;
  scale: number;
  /** The seconds' size, and what its ::after adds. */
  fontSize: number;
  mark: string;
  /** Animations running, and elements (or their ::before/::after) that would transition on a change. */
  running: string[];
  transitions: string[];
}

/**
 * How the round's last seconds look, read in the page in one go, once they show: an urgent square on screen
 * and the seconds marked urgent. One read, because the squares change every second: the first urgent one is
 * crossed out (no transform, so a scale of 1) when its second passes. A locator's evaluate finds its element
 * in one round trip and reads it in another, so on a slow machine it read a square crossed out in between.
 */
async function look(page: Page): Promise<Look> {
  const read = await page.waitForFunction(
    () => {
      const square = document.querySelector(".sq-urgent");
      const seconds = document.querySelector(".seconds.seconds-urgent");
      if (!square || !seconds || square.getBoundingClientRect().width === 0) return null;
      const transitions: string[] = [];
      for (const el of document.querySelectorAll("*")) {
        for (const pseudo of [null, "::before", "::after"]) {
          const durations = getComputedStyle(el, pseudo).transitionDuration.split(",");
          if (durations.some((d) => parseFloat(d) > 0)) transitions.push(`${el.tagName.toLowerCase()}${pseudo ?? ""}`);
        }
      }
      return {
        animation: getComputedStyle(square).animationName,
        // matrix(a, b, c, d, e, f): a.
        scale: new DOMMatrixReadOnly(getComputedStyle(square).transform).a,
        fontSize: parseFloat(getComputedStyle(seconds).fontSize),
        mark: getComputedStyle(seconds, "::after").content,
        running: document.getAnimations().map((a) => (a as CSSAnimation).animationName ?? a.constructor.name),
        transitions,
      };
    },
    undefined,
    { polling: 50, timeout: 10_000 },
  );
  const value = await read.jsonValue();
  await read.dispose();
  if (!value) throw new Error("the last seconds never showed");
  return value;
}

test("with reduced motion nothing moves, and the last seconds still stand out", async ({ host, guest }) => {
  await host.page.emulateMedia({ reducedMotion: "reduce" });
  await guest.page.emulateMedia({ reducedMotion: "no-preference" });
  // The browser tests play short rounds: a round is in its last five seconds from its start, or soon after
  // (8-second rounds on Windows in CI), and look() waits for them.
  await startGame(host, guest);

  const [still, moving] = await Promise.all([look(host.page), look(guest.page)]);

  expect(still.animation, "no pulse").toBe("none");
  expect({ running: still.running, transitions: still.transitions }, "nothing runs or would transition").toEqual({
    running: [],
    transitions: [],
  });
  // Size and shape, without motion: the square stays larger, the number grows and gains a "!".
  expect(still.scale).toBeGreaterThan(1);
  expect(still.fontSize).toBeGreaterThan(44);
  expect(still.mark).toBe('"!"');

  // The same round with the default setting: the squares pulse, so the checks above can see motion.
  expect(moving.animation).toBe("throb");
  expect(moving.running).toContain("throb");
  expect(moving.fontSize).toBe(still.fontSize);
  expect(moving.mark).toBe(still.mark);
});
