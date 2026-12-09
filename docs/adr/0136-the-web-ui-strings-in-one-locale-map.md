# 0136. The web UI's strings in one locale map

- **Status:** accepted
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **The UI is Hebrew only, and no second language is planned** (#298). Most player-facing strings sat in one file, `apps/web/src/copy.ts`. The rest were spread out:
  - `screens.tsx` had the share text, a player's eliminated tag, the Latin wordmark and the code field's example;
  - `copy.ts`'s verdict function had the verdict words;
  - `legal.ts` had the privacy notice and the terms;
  - `index.html` had the page's title, description and `<noscript>` text, with `lang` and `dir` written by hand.
- **The page's language and direction were stated twice:** once in `index.html`, and implicitly in every string. Adding a language would have meant edits in several files, with nothing to show that one was missed.

## Decision

**Every player-facing string lives in a locale: one file per language under `apps/web/src/locales/`, keyed by id, with the language's `lang` and `dir`. The page is built with one locale (`src/locale.ts`), and the page shell takes its language, direction and text from it at build time.**

- **A locale's shape is Hebrew's** (`type Locale = typeof he`). Another language is a new file with the same keys and the same function signatures, or the type check fails. Plurals and word order stay inside each language's own functions.
- **The screens read strings the same way as before:** `src/copy.ts` stays their one import (`T`, `errorText`, `verdictText`).
  - It now takes everything from the locale.
  - It keeps only what is the same in every language: the verdict marks (✓ ✗ – ⊘) and, in `src/verdict.ts`, the rule that maps a result to a verdict word.
  - An error code is looked up among the locale's own keys only, so a code such as `constructor` falls back to the generic message.
- **The privacy notice is in the locale too** (`legal`), with the list of what in the code it describes. `src/legal.ts` keeps the page's address logic and the repository link, which is the same in every language.
- **`index.html` holds placeholders:** `%LOCALE_LANG%`, `%LOCALE_DIR%`, `%LOCALE_TITLE%`, `%LOCALE_DESCRIPTION%` and `%LOCALE_NOSCRIPT%`.
  - A Vite plugin fills them, escaped for HTML, before Vite's own HTML handling, in both the build and the dev server.
  - A placeholder the locale has no value for fails the build.
- **Left-to-right islands stay in the markup, not the locale:** the room code's `dir="ltr"`, the wordmark's `dir="ltr"`, and `<bdi>` around scores and nicknames.
- **A unit test keeps it so:** no file under `apps/web/src` outside `locales/` may hold a Hebrew letter, and neither may `index.html`. The nickname rule, the one place code needs Hebrew letters, names them by code point (`\u05D0-\u05EA`, U+05D0 to U+05EA).

## Consequences

- A second language needs one file plus a way to choose it, by build or at run time. Neither the screens nor the page shell need edits for it.
- **The test enforces the rule only for Hebrew text.** A Latin string written straight into a screen isn't caught; review catches it. The two that existed, the wordmark and the code example, moved into the locale.
- The page's `lang` and `dir` are written once, in the locale. They're already right before the script runs, because the build writes them into `index.html`.
- **A runtime language switch is out of scope.** It would also need `lang` and `dir` set on `<html>` at run time, and the tab title kept in step (`src/title.ts`).
