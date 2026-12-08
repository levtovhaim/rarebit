// The accessibility check (ADR 0126): axe-core, through @axe-core/playwright, with the WCAG 2.0, 2.1 and 2.2
// rules at levels A and AA, on the page as a player sees it. Any violation fails the test; the message
// lists each rule, its help page and every element it found (runbook docs/runbooks/e2e.md).
import AxeBuilder from "@axe-core/playwright";
import type { Locator, Page } from "@playwright/test";
import { expect, test } from "./game";

/** WCAG 2.0, 2.1 and 2.2, levels A and AA: axe's tags for them. */
export const WCAG_A_AA = ["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"];

interface Finding {
  id: string;
  impact?: string | null;
  help: string;
  helpUrl: string;
  nodes: Array<{ target: unknown[]; failureSummary?: string; any?: Array<{ message: string }> }>;
}

/** One readable entry per rule: its id and impact, what it asks, its help page, and each element it found. */
export function describeFindings(findings: Finding[]): string[] {
  return findings.map((f) =>
    [
      `${f.id} (${f.impact ?? "no impact given"}): ${f.help}`,
      `  ${f.helpUrl}`,
      ...f.nodes.map((n) => {
        const why = n.failureSummary ?? n.any?.map((c) => c.message).join("; ") ?? "";
        return `  at ${n.target.map(String).join(" >>> ")}: ${why.replace(/\s+/g, " ").trim()}`;
      }),
    ].join("\n"),
  );
}

/**
 * Turns off the page's decorative gradient backgrounds (the notebook's grid on the body and on the round's
 * letter, the fade above the buttons, the highlighter under "you", the crossed-out timer squares) and returns
 * a function that puts them back. axe can't measure text contrast over a gradient: it reports such text as
 * "incomplete", not checked. Without them, it measures each text against the solid color underneath (the
 * paper, a button's fill). Through the CSSOM, which the page's Content-Security-Policy allows.
 */
async function withoutGradients(page: Page): Promise<() => Promise<void>> {
  await page.evaluate(() => {
    const changed: Array<[HTMLElement, string]> = [];
    for (const el of document.querySelectorAll<HTMLElement>("body, body *")) {
      if (getComputedStyle(el).backgroundImage.includes("gradient")) {
        changed.push([el, el.style.backgroundImage]);
        el.style.backgroundImage = "none";
      }
    }
    (window as unknown as { __e2eGradients: typeof changed }).__e2eGradients = changed;
  });
  return async () => {
    await page.evaluate(() => {
      const w = window as unknown as { __e2eGradients?: Array<[HTMLElement, string]> };
      for (const [el, before] of w.__e2eGradients ?? []) el.style.backgroundImage = before;
      delete w.__e2eGradients;
    });
  };
}

/**
 * Runs axe on the page and fails on any violation. `screen` names the screen in the message; `marker` is
 * something only that screen shows. The game moves on by itself (a round, a vote and the results last a few
 * seconds): when the marker is gone after the run, the screen changed while axe ran and the result doesn't
 * cover it, so this returns "changed" and the test checks that screen again later. Violations fail the test
 * either way. What axe could check only in part ("incomplete": needs a person to look) doesn't fail the test
 * and is listed in the report as an annotation. `exclude` leaves selectors out of the check: each one needs a
 * comment naming its follow-up.
 */
export async function checkA11y(page: Page, screen: string, marker: Locator, exclude: string[] = []): Promise<"checked" | "changed"> {
  await expect(marker, `the ${screen} screen is showing`).toBeVisible();
  // Legacy mode: one axe.run in the page, instead of a run per frame finished in a new blank page. The page
  // has no frames, and it's three times faster (about 250 ms against 750 ms in WebKit), which matters in a
  // screen that lasts five seconds.
  let builder = new AxeBuilder({ page }).withTags(WCAG_A_AA).setLegacyMode(true);
  for (const selector of exclude) builder = builder.exclude(selector);
  const restore = await withoutGradients(page);
  const results = await builder.analyze().finally(restore);
  const stayed = await marker.isVisible();
  if (results.incomplete.length > 0) {
    test.info().annotations.push({ type: `axe: to review by hand on the ${screen} screen`, description: describeFindings(results.incomplete).join("\n") });
  }
  expect(describeFindings(results.violations), `axe: WCAG 2 A and AA violations on the ${screen} screen`).toEqual([]);
  if (!stayed) test.info().annotations.push({ type: "axe: the screen changed while axe ran", description: screen });
  return stayed ? "checked" : "changed";
}

/** What has keyboard and screen-reader focus, in a few words: "h1 <its text>", "input#answer", or "body". */
export async function focused(page: Page): Promise<string> {
  return page.evaluate(() => {
    const el = document.activeElement;
    if (!el || el === document.body) return "body";
    if (el.tagName === "H1") return `h1 ${(el.textContent ?? "").replace(/\s+/g, " ").trim()}`;
    return `${el.tagName.toLowerCase()}${el.id ? `#${el.id}` : ""}`;
  });
}
