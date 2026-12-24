import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { edits, loadCategories, normalize, suggest, validate } from "../lib/words.mjs";
import { wordsDir } from "./helpers.mjs";

test("normalize: niqqud, final letters, spaces and punctuation, Latin, NFC and NFD alike", () => {
  assert.equal(normalize("שָׁלוֹם"), "שלומ");
  assert.equal(normalize("ירושלים"), "ירושלימ");
  assert.equal(normalize("תל־אביב"), "תלאביב");
  assert.equal(normalize("צה״ל"), "צהל");
  assert.equal(normalize("  ג'ירפה "), "גירפה");
  assert.equal(normalize("Café"), "cafe");
  assert.equal(normalize("iPhone 15"), "iphone15");
  assert.equal(normalize("שָׁלוֹם".normalize("NFD")), normalize("שָׁלוֹם".normalize("NFC")));
  assert.equal(normalize("!?…"), "");
});

test("loadCategories: sorted by id, letters with at least 3 words", () => {
  const cats = loadCategories(wordsDir());
  assert.deepEqual(cats.map((c) => c.id), ["animal", "thin"]);
  assert.deepEqual(cats[0].letters, ["א"]); // ב has 2 words: too few
  assert.deepEqual(cats[1].letters, []);
  assert.equal(cats[0].name, "חי");
});

test("loadCategories reads the repo's word lists", () => {
  const here = fileURLToPath(new URL(".", import.meta.url));
  const cats = loadCategories(join(here, "..", "..", "..", "data", "categories"));
  assert.ok(cats.length >= 6, `${cats.length} categories`);
  for (const c of cats) assert.ok(c.letters.length > 0, `${c.id} has playable letters`);
});

test("validate: valid when listed, invalid for the wrong letter or no letters, unknown otherwise", () => {
  const [animal] = loadCategories(wordsDir());
  assert.equal(validate(animal, "א", "אריה").verdict, "valid");
  assert.equal(validate(animal, "א", " אַרְיֵה ").verdict, "valid"); // niqqud and spaces
  assert.equal(validate(animal, "א", "בבון").verdict, "invalid"); // listed, but not this round's letter
  assert.equal(validate(animal, "א", "...").verdict, "invalid");
  assert.equal(validate(animal, "א", "Aryeh").verdict, "invalid");
  assert.equal(validate(animal, "א", "אפרוחון").verdict, "unknown");
  assert.equal(validate(animal, "א", "אריה").key, validate(animal, "א", "אַרְיֵה").key);
});

test("validate: a word of a category this one refuses is invalid, with the reason (ADR 0194)", () => {
  const [animal, thin] = loadCategories(wordsDir());
  assert.deepEqual(validate(animal, "א", "אוֹרֶן"), { verdict: "invalid", reason: "refused", key: "אורנ" });
  assert.deepEqual(validate(animal, "א", "אורן ירוק"), { verdict: "unknown", key: "אורנירוק" }); // the whole answer only
  assert.deepEqual(validate(animal, "א", "אווז"), { verdict: "valid", key: "אווז" }); // in both lists: its own wins
  assert.deepEqual(validate(animal, "א", "בבון"), { verdict: "invalid", key: "בבונ" }); // any other invalid answer has no reason
  assert.equal(validate(thin, "א", "אורן").verdict, "valid");
  assert.equal(suggest(animal, "א", "אורן"), null);
});

test("loadCategories: a refused category must have a file", () => {
  const dir = wordsDir();
  writeFileSync(join(dir, "odd.json"), JSON.stringify({ id: "odd", name: "אחר", refuses: ["nowhere"], lists: [] }));
  assert.throws(() => loadCategories(dir), /odd\.json: refuses "nowhere"/);
});

test("the repo's lists: a raw plant is no food and no dessert, a dish made of it is", () => {
  const here = fileURLToPath(new URL(".", import.meta.url));
  const byId = new Map(loadCategories(join(here, "..", "..", "..", "data", "categories")).map((c) => [c.id, c]));
  assert.equal(validate(byId.get("food"), "ת", "תפוח").reason, "refused");
  assert.equal(validate(byId.get("dessert"), "ת", "תפוח").reason, "refused");
  assert.equal(validate(byId.get("plant"), "ת", "תפוח").verdict, "valid");
  assert.equal(validate(byId.get("food"), "ת", "תפוח בדבש").verdict, "valid");
  assert.equal(validate(byId.get("food"), "ת", "תפוח מטוגן בסוכר").verdict, "unknown");
});

test("suggest: the closest entry within the edit limit, only for unknown answers of 4+ letters", () => {
  const [animal] = loadCategories(wordsDir());
  assert.equal(suggest(animal, "א", "אלפקקה"), "אלפקה"); // one insertion
  assert.equal(suggest(animal, "א", "אנקנדת"), "אנקונדה"); // two edits, 6 letters
  assert.equal(suggest(animal, "א", "אוזז"), "אווז"); // 4 letters: one edit allowed
  assert.equal(suggest(animal, "א", "אזזז"), null); // 4 letters, two edits: too far
  assert.equal(suggest(animal, "א", "אריה"), null); // valid
  assert.equal(suggest(animal, "א", "ארי"), null); // 3 letters
  assert.equal(suggest(animal, "א", "בבונן"), null); // wrong letter: invalid
});

test("edits: optimal string alignment", () => {
  const d = (a, b) => edits([...a], [...b]);
  assert.equal(d("abc", "abc"), 0);
  assert.equal(d("abc", "acb"), 1); // a swap
  assert.equal(d("abc", "ab"), 1);
  assert.equal(d("kitten", "sitting"), 3);
  assert.equal(d("", "abc"), 3);
});
