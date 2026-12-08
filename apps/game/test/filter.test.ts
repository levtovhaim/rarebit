import { readdirSync, readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { BOT_NAMES } from "../src/bots.js";
import list from "../src/filter/blocklist.json" with { type: "json" };
import { isBlocked, type FilterField } from "../src/filter/filter.js";
import { filterCompact, fold, form, words } from "../src/filter/normalize.js";
import { BLOCKED_CASES, PASSING_CASES } from "./filter-cases.js";

const plain = (text: string) => words(form(fold(text), "plain"), true).compact;

describe("filter normalization", () => {
  it("folds niqqud, presentation forms, ligatures, case, marks and invisible characters", () => {
    expect(fold("שָׁלוֹם")).toBe("שלום");
    expect(fold("שׁלום")).toBe("שלום");
    expect(fold("װ")).toBe("וו");
    expect(fold("ＦüＣk​")).toBe("fuck");
  });

  it("reads Cyrillic and Greek letters drawn like Latin ones as those letters, by case", () => {
    expect(fold("Сех")).toBe("cex");
    expect(fold("Ηη")).toBe("hn");
    expect(fold("ё")).toBe("e");
    expect(fold("жψ")).toBe("жψ");
  });

  it("reads a text three ways", () => {
    expect(form("שלום, עולם?", "plain")).toBe("שלומ. עולמ.");
    expect(form("sh1t v", "plain")).toBe("shit u");
    expect(form("שלום", "skeleton")).toBe("שלמ");
    expect(form("akuo", "layout")).toBe("שלומ");
  });

  it("splits words at punctuation, joins them across it, and runs single letters together", () => {
    expect(words("sh.it a b c", true)).toEqual({ tokens: ["sh", "it", "a", "b", "c", "shit", "abc"], compact: "shitabc" });
    expect(words("phag", true).compact).toBe("fag");
    expect(words("phag", false).compact).toBe("phag");
  });

  it("keeps the engine's grouping key for unknown answers as it was", () => {
    expect(filterCompact("שָׁלוֹם, עולם!")).toBe("שלומעולמ");
    expect(filterCompact("F.U.C.K")).toBe("fuck");
    expect(filterCompact("b1tch")).toBe("bitch");
    expect(filterCompact("fvck 8")).toBe("fvck");
  });
});

describe("isBlocked", () => {
  it.each(BLOCKED_CASES)("blocks $form: $field \"$text\"", ({ text, field }) => {
    expect(isBlocked(text, field)).toBe(true);
  });

  it.each(PASSING_CASES)("lets through $form: $field \"$text\"", ({ text, field }) => {
    expect(isBlocked(text, field)).toBe(false);
  });

  // A list word the filter blocks would be masked as an answer and dropped as a "did you mean" offer.
  it("blocks no word in the word lists", () => {
    const dir = new URL("../../../data/categories/", import.meta.url);
    const files = readdirSync(dir).filter((f) => f.endsWith(".json"));
    expect(files.length).toBeGreaterThan(0);
    const all = files.flatMap((f) => {
      const category = JSON.parse(readFileSync(new URL(f, dir), "utf8")) as { lists: { words: string[] }[] };
      return category.lists.flatMap((l) => l.words).map((w) => ({ f, w }));
    });
    expect(all.length).toBeGreaterThan(2000);
    expect(all.filter(({ w }) => isBlocked(w, "answer")).map(({ f, w }) => `${f}: ${w}`)).toEqual([]);
  });

  it("lets every bot name through as a nickname", () => {
    expect(BOT_NAMES.filter((n) => isBlocked(n, "nickname"))).toEqual([]);
  });

  // Each "㎯" decomposes into six characters: 64 of them hold no term but are too long to read.
  it("refuses a text that decomposes into too many characters", () => {
    expect(isBlocked("㎯".repeat(42), "answer")).toBe(false);
    expect(isBlocked("㎯".repeat(43), "answer")).toBe(true);
    expect(isBlocked("㎯".repeat(64), "answer")).toBe(true);
  });
});

describe("blocklist.json", () => {
  const both: FilterField[] = ["nickname", "answer"];
  const nicknameOnly: FilterField[] = ["nickname"];
  const terms: { t: string; fields: FilterField[] }[] = [
    ...list.anywhere.map((t) => ({ t, fields: both })),
    ...list.inNickname.map((t) => ({ t, fields: both })),
    ...list.word.map((t) => ({ t, fields: both })),
    ...list.nicknameWord.map((t) => ({ t, fields: nicknameOnly })),
  ];

  it("says where its terms come from", () => {
    expect(list.source).not.toBe("");
    expect(["MIT", "CC0-1.0"]).toContain(list.license);
  });

  it("blocks every term on its own, in every field it covers: no allowed word excuses one", () => {
    const missed = terms.flatMap(({ t, fields }) => fields.filter((f) => !isBlocked(t, f)).map((f) => `${f}: ${t}`));
    expect(missed).toEqual([]);
  });

  // An allowed word excuses the matches inside it, so one that holds no term only hides future ones.
  it("allows only words that hold a term", () => {
    const keys = terms.map(({ t }) => plain(t));
    expect(list.allow.filter((w) => !keys.some((k) => plain(w).includes(k)))).toEqual([]);
  });

  // Prefix letters and then a term read as the term ("of a" + term), even inside a phrase.
  it("allows no word that is Hebrew prefix letters and then a term", () => {
    const keys = terms.map(({ t }) => plain(t));
    const prefixed = (w: string) => keys.some((k) => w.endsWith(k) && /^[הובכלמש]{1,3}$/.test(w.slice(0, -k.length)));
    expect(list.allow.filter((w) => prefixed(plain(w)))).toEqual([]);
  });

  it("lists each term and allowed word once, as the filter reads them", () => {
    const all = [...terms.map(({ t }) => t), ...list.allow].map(plain);
    expect(all.filter((k, i) => all.indexOf(k) !== i)).toEqual([]);
  });
});
