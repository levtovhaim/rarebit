// The page's locale: the strings players see, keyed by id, with the language and direction they're written
// in (ADR 0136). One locale today, Hebrew (src/locales/he.ts). Inside it, what reads left to right stays a
// left-to-right island in the markup (the room code's dir="ltr", <bdi> around scores and nicknames).
import { he } from "./locales/he";

/** A locale has Hebrew's shape: another language must have the same keys and signatures, or the build fails. */
export type Locale = typeof he;

/** The locale the page is built with. */
export const locale: Locale = he;

/**
 * index.html's placeholders (%LOCALE_LANG%, %LOCALE_TITLE% …) filled from a locale, escaped for HTML. The
 * build does it (vite.config.ts), so the page shell's language, direction and text come from the locale too.
 * A placeholder the locale has no value for fails the build.
 */
export function fillPage(html: string, l: Pick<Locale, "lang" | "dir" | "page">): string {
  const values: Record<string, string> = {
    LANG: l.lang,
    DIR: l.dir,
    TITLE: l.page.title,
    DESCRIPTION: l.page.description,
    NOSCRIPT: l.page.noscript,
    RECOVER_WAIT: l.page.recover.wait,
    RECOVER_FAILED: l.page.recover.failed,
    RECOVER_STALE: l.page.recover.stale,
    RECOVER_RELOAD: l.page.recover.reload,
  };
  return html.replace(/%LOCALE_([A-Z0-9_]+)%/g, (placeholder, key: string) => {
    if (!Object.prototype.hasOwnProperty.call(values, key)) throw new Error(`index.html: ${placeholder} has no value in the locale`);
    return values[key]!.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
  });
}
