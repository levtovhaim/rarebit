// Typing the answer on a phone (ADR 0145). On a touchscreen a round shows the game's own Hebrew keys at the
// bottom of the screen, and the round's header, letter, category, timer and answer field stay in view above
// them, without moving as the player types. The keys type into the real field without taking its focus,
// backspace deletes, held it keeps deleting. A player can switch to the phone's own keyboard, set up for a
// Hebrew answer, and the game remembers it in the next round. Without a touchscreen (Firefox here: it has no
// touch emulation) the field is the device's own. Every other test's answer() sends with the send key on a
// touchscreen.
//
// A round lasts 5 seconds here, and a slow browser takes half a second a step (WebKit on a busy Windows
// machine), so each round's checks are few steps: the page is read in one step (snap), the two players check
// different things at the same time, and the game's two rounds share the work.
import type { Page } from "@playwright/test";
import { createRoom, expect, gameKeys, joinRoom, PHASE_TIMEOUT, startGame, test } from "../support/game";

/** What the field tells the phone's own keyboard: Hebrew, right to left, no corrections, Enter sends. */
const NATIVE = {
  lang: "he",
  dir: "rtl",
  autocomplete: "off",
  autocorrect: "off",
  autocapitalize: "off",
  spellcheck: "false",
  enterkeyhint: "send",
};

/** How long backspace is held before it deletes again (HOLD_MS in apps/web/src/keys.ts). */
const HOLD_MS = 450;

interface Box {
  top: number;
  bottom: number;
  width: number;
}

/** The round screen as the player sees it, read in one step. */
interface Snap {
  round: number;
  letter: string;
  value: string;
  inputmode: string | null;
  /** The answer field has the focus. */
  focused: boolean;
  /** The field's attributes for the phone's own keyboard (NATIVE's names). */
  native: Record<string, string | null>;
  /** The switch above the field, and the field's own send button (the phone's keyboard only). */
  switchLabel: string | null;
  sendButton: boolean;
  /** The keyboard choice the page keeps. */
  stored: string | null;
  /** The viewport's height and the top of the game's keys (null: no keys). */
  height: number;
  keysTop: number | null;
  /** What must stay in view for the whole round. */
  parts: Record<string, Box>;
  /** Each key's size, and the text of the key marked as the round's letter. */
  keys: Array<{ name: string; width: number; height: number }>;
  lead: string | null;
}

/** Waits for round `round`'s screen with its field open, then reads it. */
async function snap(page: Page, round: number): Promise<Snap> {
  const handle = await page.waitForFunction(
    ({ round, names }) => {
      const head = document.querySelector(".sheet-head")?.textContent ?? "";
      const field = document.querySelector<HTMLInputElement>("#answer");
      if (!field || field.disabled || !new RegExp(`סיבוב ${round} מתוך`).test(head)) return null;
      const box = (sel: string) => {
        const el = document.querySelector(sel);
        if (!el) throw new Error(`nothing matches ${sel}`);
        const r = el.getBoundingClientRect();
        return { top: Math.round(r.top), bottom: Math.round(r.bottom), width: Math.round(r.width) };
      };
      const keys = document.querySelector(".keys");
      return {
        round,
        letter: document.querySelector(".prompt .letter")?.textContent?.trim() ?? "",
        value: field.value,
        inputmode: field.getAttribute("inputmode"),
        focused: document.activeElement === field,
        native: Object.fromEntries(names.map((n) => [n, field.getAttribute(n)])),
        switchLabel: document.querySelector(".keyboard-switch")?.textContent ?? null,
        sendButton: !!field.form?.querySelector("button[type=submit]"),
        stored: localStorage.getItem("rarebit.keyboard"),
        height: window.innerHeight,
        keysTop: keys ? Math.round(keys.getBoundingClientRect().top) : null,
        parts: {
          header: box(".sheet-head"),
          letter: box(".prompt .letter"),
          category: box(".prompt .category"),
          timer: box("[role=timer]"),
          field: box("#answer"),
        },
        keys: [...document.querySelectorAll<HTMLButtonElement>(".keys button")].map((b) => {
          const r = b.getBoundingClientRect();
          return { name: b.getAttribute("aria-label") ?? b.textContent ?? "", width: r.width, height: r.height };
        }),
        lead: document.querySelector(".keys .key-lead")?.textContent ?? null,
      };
    },
    { round, names: Object.keys(NATIVE) },
    { polling: 50, timeout: PHASE_TIMEOUT },
  );
  const value = (await handle.jsonValue()) as Snap;
  await handle.dispose();
  return value;
}

/** The round's parts are on screen, above the keys (or the viewport's bottom, without them). */
function expectInView(s: Snap) {
  const bottom = s.keysTop ?? s.height;
  for (const [name, b] of Object.entries(s.parts)) {
    expect(b.width, `${name} shows`).toBeGreaterThan(0);
    expect(b.top, `${name} starts on screen`).toBeGreaterThanOrEqual(0);
    expect(b.bottom, `${name} ends above the keys`).toBeLessThanOrEqual(bottom);
  }
}

/** The game's keys are up, the field won't open the phone's own, and it has the focus. */
function expectGameKeys(s: Snap) {
  expect(s.keysTop, "the game's keys show, in the lower half of the screen").toBeGreaterThan(s.height / 2);
  expect(s.inputmode).toBe("none");
  expect(s.focused, "the answer field has the focus").toBe(true);
  expect(s.sendButton, "the send key sends: the field has no send button of its own").toBe(false);
  expect(s.switchLabel).toBe("למקלדת הטלפון");
  expectInView(s);
}

/** The phone's own keyboard: no game keys, the field set up for a Hebrew answer, with its send button. */
function expectPhoneKeyboard(s: Snap) {
  expect(s.keysTop, "no game keys").toBeNull();
  expect(s.inputmode).toBe("text");
  expect(s.focused, "the answer field has the focus").toBe(true);
  expect(s.native).toEqual(NATIVE);
  expect(s.sendButton).toBe(true);
  expectInView(s);
}

const tapKey = (page: Page, name: string) => gameKeys(page).getByRole("button", { name, exact: true }).tap();

/**
 * Holds backspace down until the field is empty (or 2 s), in one step: the pointer events a finger held on
 * it sends, then lets go. Returns the field's text a moment into the hold (before HOLD_MS), at the end, how
 * long it took to empty, and whether the field kept the focus.
 */
async function holdBackspace(page: Page) {
  return gameKeys(page)
    .getByRole("button", { name: "מחיקה", exact: true })
    .evaluate(async (key, early) => {
      const field = document.querySelector<HTMLInputElement>("#answer")!;
      const pointer = { bubbles: true, cancelable: true, pointerId: 7, pointerType: "touch", isPrimary: true };
      const start = performance.now();
      key.dispatchEvent(new PointerEvent("pointerdown", pointer));
      await new Promise((r) => setTimeout(r, early));
      const before = field.value;
      while (field.value !== "" && performance.now() - start < 2000) await new Promise((r) => setTimeout(r, 10));
      const ms = Math.round(performance.now() - start);
      key.dispatchEvent(new PointerEvent("pointerup", pointer));
      return { before, after: field.value, ms, focused: document.activeElement === field };
    }, HOLD_MS - 150);
}

test("on a touchscreen the game's keys type the answer, under a round that stays in view", async ({ host, guest }, testInfo) => {
  test.skip(!testInfo.project.use.hasTouch, "the game's keys are for a touchscreen; this browser here has none");
  await joinRoom(guest, await createRoom(host));
  // Each player's checks wait in the page for the round, so they start the moment it shows.
  await host.page.getByRole("button", { name: "התחלת המשחק" }).click();

  await Promise.all([
    // The host, round 1: the game's keys, and a tap a letter into the field.
    (async () => {
      const page = host.page;
      const s = await snap(page, 1);
      expectGameKeys(s);
      // Every key at least 44 px tall, and past WCAG's 24 px across (2.5.8): ten keys share a phone's row.
      expect(s.keys.length, "27 letters, backspace, geresh, hyphen, space, send").toBe(32);
      for (const k of s.keys) {
        expect(k.height, `${k.name}'s height`).toBeGreaterThanOrEqual(44);
        expect(k.width, `${k.name}'s width`).toBeGreaterThanOrEqual(24);
      }
      expect(s.lead, "the round's letter is marked on its key").toBe(s.letter);
      await tapKey(page, s.letter);
      await tapKey(page, "ב");
      const after = await snap(page, 1);
      expect(after.value).toBe(`${s.letter}ב`);
      expect(after.focused, "the keys left the focus in the field").toBe(true);
      expect(after.parts, "typing moved nothing on the round's sheet").toEqual(s.parts);
    })(),
    // The guest, round 1: switches to the phone's own keyboard, and the page keeps the choice.
    (async () => {
      const page = guest.page;
      expectGameKeys(await snap(page, 1));
      await page.getByRole("button", { name: "למקלדת הטלפון" }).tap();
      const s = await snap(page, 1);
      expectPhoneKeyboard(s);
      expect(s.switchLabel).toBe("למקלדת המשחק");
      expect(s.stored).toBe("phone");
    })(),
  ]);

  await Promise.all([
    // The host, round 2: a tap on backspace deletes one letter; held, it deletes again and again.
    (async () => {
      const page = host.page;
      const s = await snap(page, 2);
      expectGameKeys(s);
      await page.locator("#answer").fill(`${s.letter}בגדה`);
      await tapKey(page, "מחיקה");
      const held = await holdBackspace(page);
      expect(held.before, "one letter deleted by the tap, nothing yet by the hold").toBe(`${s.letter}בגד`);
      expect(held.after, "a held backspace emptied the field").toBe("");
      expect(held.ms, "the first repeat waits for the hold").toBeGreaterThanOrEqual(HOLD_MS);
      expect(held.focused).toBe(true);
    })(),
    // The guest, round 2: still on the phone's keyboard; the switch brings the game's keys back.
    (async () => {
      const page = guest.page;
      expectPhoneKeyboard(await snap(page, 2));
      await page.getByRole("button", { name: "למקלדת המשחק" }).tap();
      const s = await snap(page, 2);
      expectGameKeys(s);
      expect(s.stored).toBe("game");
    })(),
  ]);
});

test("without a touchscreen the field is the device's own, set up for a Hebrew answer", async ({ host, guest }, testInfo) => {
  test.skip(!!testInfo.project.use.hasTouch, "a touchscreen gets the game's keys (the test above)");
  await startGame(host, guest);
  const s = await snap(host.page, 1);
  expect(s.switchLabel, "no keyboard to switch to").toBeNull();
  expectPhoneKeyboard(s);
});
