# 0145. The game's own Hebrew keys for answers on a touchscreen

- **Status:** accepted
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **A round is 20 seconds and one answer**, typed on a phone, mostly. The phone's own keyboard got in the way of that:
  - it covers half the screen and, on iOS, scrolls the page under it, so the letter, the category and the timer went out of view while the player typed;
  - it opens in the language the player last used, often English, and switching costs seconds;
  - autocorrect and suggestions rewrite a Hebrew answer into another word.
- **What can be set on a field only asks the phone's keyboard;** it can't choose its language or keep it from covering the page. `lang="he"` is a hint some keyboards ignore. `interactive-widget=resizes-content` (already in the page's viewport) makes Android's Chrome shrink the page above its keyboard; iOS doesn't support it and overlays the page instead.
- **Players also use the page from a computer, with a hardware keyboard, and with screen readers.** A screen reader can't be detected, and some players will prefer the keyboard they know.

## Decision

**On a touchscreen (`(pointer: coarse)`), a round shows the game's own Hebrew keys at the bottom of the screen, and the answer field asks for no keyboard (`inputmode="none"`). A switch above the field moves to the phone's own keyboard, and the page remembers the choice. Elsewhere, and on the phone's keyboard, the field is the device's own, set up for a Hebrew answer.**

- **The keys** (`apps/web/src/Keyboard.tsx`, `src/keys.ts`):
  - the standard Israeli layout (SI 1452) with the final letters, a backspace that repeats while held, a geresh, a hyphen, a space and a large send key;
  - the layout's rows are in the locale (`locale.keyboard.rows`), with the keys' names;
  - each key is a button with an accessible name; its whole cell takes a tap, 50 px tall; the round's letter is marked on its key; a pressed letter shows enlarged above the finger.
- **The field stays a real `<input>`:** it keeps the caret, the selection, a hardware keyboard and Enter (the form submits as before). A key's `mousedown` is cancelled, so the focus never leaves the field and the caret stays where the player put it. A key types at the field's caret whatever has the focus, so a screen reader's activation of a key types too. The field's description says the keys are at the bottom and the switch is above it.
- **The round fits the visible screen above the keys:** the round's sheet is fixed to the visual viewport (`--vvh`, `--vv-top`, set from the VisualViewport API through the CSSOM, which the Content-Security-Policy allows), with `dvh` as the fallback, and the keys' height taken off it. The answer area scrolls inside itself; on a short screen container queries shrink the letter and the category. The header, the letter, the category, the timer and the field stay in place for the whole round. While the page is pinch-zoomed the variables are left alone.
- **The phone's own keyboard is asked for a Hebrew answer:** `lang="he"`, `dir="rtl"`, `autocomplete`, `autocorrect` and `autocapitalize` off, `spellcheck="false"`, `enterkeyhint="send"`. A computer gets the same field, with no switch and no keys.
- **The choice is kept in `localStorage`** (`rarebit.keyboard`: `game` or `phone`), and the privacy notice lists it. The switch is a button before the field, so a screen reader user meets it first.

## Consequences

- **The keys' cells are 50 px tall but about 37 px wide** on a 375 px phone: ten keys share a row, as on any phone keyboard. That's past WCAG 2.2's 24 px minimum (2.5.8, AA), not the 44 × 44 px the UI uses elsewhere.
- **Only the keys' language and layout are offered.** No predictions, no long-press variants, no other symbols: the validator ignores punctuation, so a gershayim (״) can be left out.
- **A device with both a touchscreen and a mouse** reports `pointer: coarse` only when touch is its primary input; it gets the keys or the field by that, and the switch covers the rest.
- **Not checked on a real phone** before this decision: iOS's handling of `inputmode="none"` with a hardware keyboard attached, the visual viewport's offset while Safari's bars move, a long press on backspace, and the keys with VoiceOver and TalkBack. The browser tests check the layout in Chromium's and WebKit's phone emulation.
- **The browser tests** (`tests/e2e/specs/keyboard.spec.ts`) tap the keys on the touch projects and check the switch, its memory across rounds and the field's attributes; every other test sends its answers with the send key there.
