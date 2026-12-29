// Which screen the app shows, and where keyboard and screen-reader focus goes when it changes.
//
// The game moves players between screens by itself (a round ends on time, the vote, the results, the
// final ranking), and the screen that was there unmounts with whatever had focus in it. Left alone, focus
// falls back to <body>: a screen reader says nothing, and its reading position is lost. So on every screen
// change focus moves to the new screen's <h1>, the pattern most SPAs use for a route change (a focused
// heading is read out, and reading goes on from the top of the new screen). The one exception is a screen
// that already put focus inside itself: the round's answer field (autoFocus), so a player can type at once;
// its label names the category and the letter, which is what the round's heading says. Nothing moves on the
// first screen, as on any page load.
import { useEffect, useRef } from "react";
import type { State } from "./store";

export type ScreenName = "lost" | "home" | "lobby" | "round" | "vote" | "results" | "end";

/** The screen for the room's phase (App.tsx renders it). */
export function screenOf(state: Pick<State, "lost" | "seat" | "room">): ScreenName {
  const room = state.room;
  if (state.lost) return "lost";
  if (!state.seat || !room) return "home";
  switch (room.phase) {
    case "lobby":
    case "countdown":
      return "lobby";
    case "round":
      return "round";
    case "voting":
      return "vote";
    case "results":
      return "results";
    case "ended":
      return "end";
  }
}

/**
 * What counts as a new screen: a new screen name, or the same one for another round (after a long
 * disconnect a player can come back to the next round's results, with no screen between).
 */
export function screenKey(state: Pick<State, "lost" | "seat" | "room">): string {
  const name = screenOf(state);
  return name === "round" || name === "vote" || name === "results" ? `${name}:${state.room!.round}` : name;
}

/** Whether to move focus to the new screen's heading. */
export function shouldFocusHeading(previous: string | null, next: string, focusInScreen: boolean): boolean {
  return previous !== null && previous !== next && !focusInScreen;
}

/** The part of the DOM focusHeading needs, so a unit test can hand it a stand-in. */
export interface HeadingHost {
  querySelector(selector: "h1"): Pick<HTMLElement, "hasAttribute" | "setAttribute" | "focus"> | null;
}

/**
 * Focuses the screen's <h1>. A heading isn't focusable until it has a tabindex: -1 makes it focusable from
 * script only, so Tab still skips it. Set here, for every screen, rather than in each screen's markup.
 */
export function focusHeading(screen: HeadingHost | null): boolean {
  const heading = screen?.querySelector("h1");
  if (!heading) return false;
  if (!heading.hasAttribute("tabindex")) heading.setAttribute("tabindex", "-1");
  heading.focus();
  return true;
}

/**
 * Keeps a focused control in view, clear of the actions stuck to the bottom of the screen (WCAG 2.4.11). Its
 * scroll-margin (styles.css) says how far above them it comes to rest. Chromium does this by itself when focus
 * moves; WebKit applies the margin only when asked to scroll, and Firefox leaves a control that already shows a
 * little (the top 20 px of a button, on a zoomed page) where it is. "nearest" does nothing for a control that is
 * already clear. A round is left out: its sheet is fixed to the visible part of the screen (src/viewport.ts).
 */
export function useFocusInView(): void {
  useEffect(() => {
    const onFocus = (e: FocusEvent) => {
      const el = e.target;
      if (el instanceof HTMLElement && el.closest(".sheet:not(.sheet-round)") && el.matches(":focus-visible")) el.scrollIntoView({ block: "nearest" });
    };
    document.addEventListener("focusin", onFocus);
    return () => document.removeEventListener("focusin", onFocus);
  }, []);
}

/** Moves focus to the new screen's heading when the screen changes (see the top of this file). */
export function useScreenFocus(key: string): void {
  const shown = useRef<string | null>(null);
  useEffect(() => {
    const previous = shown.current;
    shown.current = key;
    // One <main> at a time: each screen renders its own. The reconnecting banner sits outside it.
    const main = document.querySelector("main");
    const focusInScreen = main !== null && main.contains(document.activeElement);
    if (shouldFocusHeading(previous, key, focusInScreen)) focusHeading(main);
  }, [key]);
}
