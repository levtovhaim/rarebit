// Reduced motion (prefers-reduced-motion: reduce): nothing on the page animates or transitions, and the
// round's last seconds still stand out, by size and shape rather than by colour alone. The other player
// keeps the default setting, so the same round shows that these checks can tell the two apart.
import type { Page } from "@playwright/test";
import { expect, startGame, test } from "../support/game";

/** Animations running now, and elements (or their ::before/::after) that would transition on a change. */
function motion(page: Page): Promise<{ running: string[]; transitions: string[] }> {
  return page.evaluate(() => {
    const running = document.getAnimations().map((a) => (a as CSSAnimation).animationName ?? a.constructor.name);
    const transitions: string[] = [];
    for (const el of document.querySelectorAll("*")) {
      for (const pseudo of [null, "::before", "::after"]) {
        const durations = getComputedStyle(el, pseudo).transitionDuration.split(",");
        if (durations.some((d) => parseFloat(d) > 0)) transitions.push(`${el.tagName.toLowerCase()}${pseudo ?? ""}`);
      }
    }
    return { running, transitions };
  });
}

/** How the round's last seconds look: the urgent square's animation and scale, the number's size and mark. */
async function urgency(page: Page) {
  const square = page.locator(".sq-urgent").first();
  const seconds = page.locator(".seconds");
  await expect(square).toBeVisible();
  await expect(seconds).toHaveClass(/seconds-urgent/);
  const [animation, scale, fontSize, mark] = await Promise.all([
    square.evaluate((el) => getComputedStyle(el).animationName),
    // The horizontal scale of the square's transform (matrix(a, b, c, d, e, f): a).
    square.evaluate((el) => new DOMMatrixReadOnly(getComputedStyle(el).transform).a),
    seconds.evaluate((el) => parseFloat(getComputedStyle(el).fontSize)),
    seconds.evaluate((el) => getComputedStyle(el, "::after").content),
  ]);
  return { animation, scale, fontSize, mark };
}

test("with reduced motion nothing moves, and the last seconds still stand out", async ({ host, guest }) => {
  await host.page.emulateMedia({ reducedMotion: "reduce" });
  await guest.page.emulateMedia({ reducedMotion: "no-preference" });
  // The browser tests play 5-second rounds: a round is in its last seconds from its start.
  await startGame(host, guest);

  const [still, stillMotion, moving, movingMotion] = await Promise.all([
    urgency(host.page),
    motion(host.page),
    urgency(guest.page),
    motion(guest.page),
  ]);

  expect(still.animation, "no pulse").toBe("none");
  expect(stillMotion, "nothing runs or would transition").toEqual({ running: [], transitions: [] });
  // Size and shape, without motion: the square stays larger, the number grows and gains a "!".
  expect(still.scale).toBeGreaterThan(1);
  expect(still.fontSize).toBeGreaterThan(44);
  expect(still.mark).toBe('"!"');

  // The same round with the default setting: the squares pulse, so the checks above can see motion.
  expect(moving.animation).toBe("throb");
  expect(movingMotion.running).toContain("throb");
  expect(moving.fontSize).toBe(still.fontSize);
  expect(moving.mark).toBe(still.mark);
});
