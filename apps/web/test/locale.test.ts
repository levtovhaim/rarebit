// The locale (src/locale.ts, src/locales/he.ts, ADR 0136): every player-facing string is in it, and the page
// shell (index.html) takes its language, direction and text from it when the page is built.
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { ERRORS, T, errorText, verdictText } from "../src/copy";
import { fillPage, locale } from "../src/locale";

const root = fileURLToPath(new URL("..", import.meta.url));
const src = join(root, "src");
/** Hebrew letters, points and presentation forms. */
const HEBREW = /[\u0590-\u05FF\uFB1D-\uFB4F]/;

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    return statSync(path).isDirectory() ? files(path) : [path];
  });
}

describe("the locale", () => {
  it("holds every Hebrew string: no other source file has a Hebrew letter", () => {
    const sources = files(src).filter((f) => !relative(src, f).startsWith(`locales${sep}`));
    expect(sources.length).toBeGreaterThan(10);
    const stray = sources.flatMap((f) =>
      readFileSync(f, "utf8")
        .split("\n")
        .flatMap((line, i) => (HEBREW.test(line) ? [`${relative(root, f)}:${i + 1}: ${line.trim()}`] : [])),
    );
    expect(stray).toEqual([]);
    expect(HEBREW.test(readFileSync(join(root, "index.html"), "utf8")), "index.html").toBe(false);
    // public/recover.js isn't built: its notice's text is index.html's, filled from the locale.
    for (const f of files(join(root, "public"))) expect(HEBREW.test(readFileSync(f, "utf8")), relative(root, f)).toBe(false);
  });

  it("gives the page shell its language, direction and text", () => {
    const html = fillPage(readFileSync(join(root, "index.html"), "utf8"), locale);
    expect(html).toContain('<html lang="he" dir="rtl">');
    expect(html).toContain(`<title>${locale.page.title}</title>`);
    expect(html).toContain(`<meta name="description" content="${locale.page.description}" />`);
    expect(html).toContain(`<noscript>${locale.page.noscript}</noscript>`);
    for (const [part, text] of Object.entries(locale.page.recover)) expect(html, part).toContain(`data-recover="${part}" hidden>${text}<`);
    expect(html).not.toContain("%LOCALE_");
  });

  it("refuses a placeholder it has no value for, and escapes what it puts in", () => {
    expect(() => fillPage("<p>%LOCALE_NOPE%</p>", locale)).toThrow("%LOCALE_NOPE%");
    expect(() => fillPage('<meta content="%LOCALE_OG_TITLE_2%">', locale)).toThrow("%LOCALE_OG_TITLE_2%");
    const page = { ...locale.page, title: `<b class="x">'a' & b</b>` };
    expect(fillPage("<title>%LOCALE_TITLE%</title>", { ...locale, page })).toBe(
      "<title>&#60;b class=&#34;x&#34;&#62;&#39;a&#39; &#38; b&#60;/b&#62;</title>",
    );
  });

  it("reads only its own error codes", () => {
    for (const code of ["constructor", "toString", "__proto__", "hasOwnProperty"]) {
      expect(errorText(code), code).toBe(ERRORS.unavailable);
    }
  });

  it("gives every verdict a mark and a word from the locale", () => {
    expect(verdictText({ verdict: "unknown", final: "valid" })).toEqual({ mark: "✓", word: locale.verdicts.acceptedByVote });
    expect(verdictText({ verdict: "unknown", final: "invalid" })).toEqual({ mark: "✗", word: locale.verdicts.rejectedByVote });
    expect(verdictText({ verdict: "blocked", final: "invalid" })).toEqual({ mark: "⊘", word: locale.verdicts.blocked });
  });

  it("has no empty string, at any depth", () => {
    const empty: string[] = [];
    const walk = (v: unknown, path: string): void => {
      if (typeof v === "string") {
        if (!v.trim()) empty.push(path);
      } else if (v && typeof v === "object") {
        for (const [k, child] of Object.entries(v)) walk(child, `${path}.${k}`);
      }
    };
    walk(locale, "locale");
    expect(empty).toEqual([]);
  });

  it("builds the strings that take values", () => {
    expect(T.shareText("K7Q2MX")).toContain("K7Q2MX");
    expect(T.shareText("K7Q2MX")).toContain(T.name);
    expect(T.rematchWaiting(["א", "ב", "ג"])).toContain(
      new Intl.ListFormat(locale.lang, { type: "conjunction" }).format(["א", "ב", "ג"]),
    );
    expect(T.round(3, 10)).toMatch(/3.*10/);
    expect(T.secondsLeft(5)).toContain("5");
  });
});
