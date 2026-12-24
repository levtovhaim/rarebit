"""Tests for check_data.py's rules on a file's keys and on words per starting letter (run by `make check`).

    python -m unittest discover -s data/tools -p "test_*.py"
"""

from __future__ import annotations

import itertools
import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

import check_data
from words import LETTERS

ROOT = check_data.ROOT


def category(*lists: list[str]) -> dict:
    return {
        "id": "test",
        "name": "בדיקה",
        "kind": "regular",
        "lists": [{"source": "Rarebit contributors", "license": "MIT", "words": sorted(w)} for w in lists],
    }


def words(first: str, n: int) -> list[str]:
    """n distinct clean words that start with first."""
    return [first + "".join(rest) for rest in itertools.islice(itertools.product(LETTERS, repeat=3), n)]


def largest_group() -> tuple[str, str, int]:
    """The real data's largest (category, first letter) group: file stem, letter, words."""
    best = ("", "", 0)
    for path in sorted(check_data.CATEGORIES.glob("*.json")):
        doc = json.loads(path.read_text(encoding="utf-8"))
        counts = Counter(check_data.first_letter(w) for lst in doc["lists"] for w in lst["words"])
        letter, n = max(counts.items(), key=lambda item: item[1])
        if n > best[2]:
            best = (path.stem, letter, n)
    return best


class FuzzyCandidateLimit(unittest.TestCase):
    def config(self, text: str) -> Path:
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "config.go"
        path.write_text(text, encoding="utf-8")
        return path

    def test_reads_the_default(self):
        path = self.config('\tc.FuzzyCandidates = intIn(getenv, "VALIDATOR_FUZZY_CANDIDATES", 123, 1, 5000, &errs)\n')
        self.assertEqual(check_data.fuzzy_candidate_limit(path), 123)

    def test_reads_the_real_config(self):
        self.assertGreaterEqual(check_data.fuzzy_candidate_limit(), 1)

    def test_fails_closed(self):
        cases = {
            "no such call": "c.FuzzyCandidates = 500\n",
            "two calls": 'intIn(getenv, "VALIDATOR_FUZZY_CANDIDATES", 500, 1, 5000, &errs)\n' * 2,
            "zero": 'intIn(getenv, "VALIDATOR_FUZZY_CANDIDATES", 0, 1, 5000, &errs)\n',
            "not a literal": 'intIn(getenv, "VALIDATOR_FUZZY_CANDIDATES", defaultFuzzy, 1, 5000, &errs)\n',
        }
        for name, text in cases.items():
            with self.subTest(name), self.assertRaisesRegex(ValueError, "VALIDATOR_FUZZY_CANDIDATES"):
                check_data.fuzzy_candidate_limit(self.config(text))
        with self.assertRaisesRegex(ValueError, "can't read"):
            check_data.fuzzy_candidate_limit(Path(self.enterContext(tempfile.TemporaryDirectory())) / "missing.go")


class ListKeys(unittest.TestCase):
    """A list holds source, license and words; one from open data adds url, query and retrieved
    (data/README.md), the same keys the validator's content load and rarebit-cli accept."""

    PATH = check_data.CATEGORIES / "test.json"

    def errors(self, **extra) -> list[str]:
        doc = category(["אריה"])
        doc["lists"][0].update(extra)
        return check_data.check(self.PATH, doc)

    def test_accepts_the_open_data_keys(self):
        self.assertEqual(self.errors(url="https://example.org/sparql", query="a script", retrieved="2026-12-09"), [])

    def test_rejects_an_unknown_key(self):
        self.assertEqual(len(self.errors(link="x")), 1)

    def test_rejects_an_open_data_key_that_isnt_a_string(self):
        self.assertIn("url must be a string", self.errors(url=1)[0])
        self.assertIn("retrieved must be a string", self.errors(retrieved=None)[0])


class References(unittest.TestCase):
    """refuses and within name other categories (ADR 0194)."""

    @staticmethod
    def doc(words: list[str], **extra) -> dict:
        return category(words) | extra

    def errors(self, **dessert) -> list[str]:
        return check_data.check_references({
            "dessert": self.doc(["עוגה", "פודינג"], **dessert),
            "food": self.doc(["אורז לבן", "עוגה", "פודינג"]),
            "plant": self.doc(["אורז"]),
        })

    def test_accepts(self):
        for name, extra in {
            "neither": {},
            "refuses": {"refuses": ["plant"]},
            "refuses two": {"refuses": ["plant", "food"]},
            "within": {"within": "food"},
            "both": {"refuses": ["plant"], "within": "food"},
        }.items():
            with self.subTest(name):
                self.assertEqual(self.errors(**extra), [])
                doc = self.doc(["עוגה"], id="test", **extra)
                self.assertEqual(check_data.check(check_data.CATEGORIES / "test.json", doc), [])

    def test_rejects(self):
        for name, extra, message in [
            ("an id that doesn't exist", {"refuses": ["plants"]}, "refuses 'plants', which isn't a category"),
            ("one of two doesn't exist", {"refuses": ["plant", "vegetable"]}, "refuses 'vegetable', which isn't a category"),
            ("itself", {"refuses": ["dessert"]}, "refuses names itself"),
            ("twice", {"refuses": ["plant", "plant"]}, "twice"),
            ("not a list", {"refuses": "plant"}, "must be a list of category ids"),
            ("empty", {"refuses": []}, "must be a list of category ids"),
            ("not ids", {"refuses": [1]}, "must be a list of category ids"),
            ("within: an id that doesn't exist", {"within": "foods"}, "within 'foods', which isn't a category"),
            ("within: itself", {"within": "dessert"}, "within names itself"),
            ("within: not an id", {"within": ["food"]}, "within must be a category id"),
            ("within: a word is missing", {"within": "plant"}, "'עוגה' isn't in data/categories/plant.json"),
        ]:
            with self.subTest(name):
                errors = self.errors(**extra)
                self.assertIn("data/categories/dessert.json: ", errors[0])
                self.assertIn(message, errors[0])

    def test_every_missing_word_is_named(self):
        self.assertEqual(len(self.errors(within="plant")), 2)

    def test_the_real_data(self):
        """A dessert is a food too, and a plant is neither."""
        docs = {p.stem: json.loads(p.read_text(encoding="utf-8")) for p in check_data.CATEGORIES.glob("*.json")}
        self.assertEqual(docs["dessert"].get("within"), "food")
        for stem in ("dessert", "food"):
            self.assertEqual(docs[stem].get("refuses"), ["plant"])
        self.assertEqual(check_data.check_references(docs), [])
        docs["food"]["lists"][0]["words"].remove(docs["dessert"]["lists"][0]["words"][0])
        self.assertEqual(len(check_data.check_references(docs)), 1)


class LetterGroups(unittest.TestCase):
    path = check_data.CATEGORIES / "test.json"

    def test_rule(self):
        cases = [
            # name, lists, limit, letters over the limit (with their counts)
            ("one more than the limit", [words("מ", 6)], 5, {"מ": 6}),
            ("at the limit", [words("מ", 5)], 5, {}),
            ("below the limit", [words("מ", 4)], 5, {}),
            ("letters are counted apart", [words("מ", 5) + words("ש", 5)], 5, {}),
            ("lists of a category are counted together", [words("מ", 3), words("מ", 6)[3:]], 5, {"מ": 6}),
            # The validator reads a final form as the regular letter: ךאב is filed under כ.
            ("a final form counts as its regular letter", [words("כ", 5) + ["ךאב"]], 5, {"כ": 6}),
            ("two letters over", [words("א", 7) + words("ת", 9)], 5, {"א": 7, "ת": 9}),
        ]
        for name, lists, limit, over in cases:
            with self.subTest(name):
                errors = check_data.check_letter_groups(self.path, category(*lists), limit)
                self.assertEqual(len(errors), len(over), errors)
                for error, (letter, n) in zip(errors, sorted(over.items())):
                    self.assertIn("data/categories/test.json", error)
                    self.assertIn(f"{n} words start with {letter}", error)
                    self.assertIn(f"more than the {limit}", error)
                    self.assertIn("VALIDATOR_FUZZY_CANDIDATES", error)
                    self.assertIn("Split the category", error)
                    self.assertIn("apps/validator/internal/config/config.go", error)

    def test_malformed_lists_are_left_to_check(self):
        doc = {"id": "test", "name": "בדיקה", "kind": "regular", "lists": ["not a list", {"words": [1, "מבחן"]}]}
        self.assertEqual(check_data.check_letter_groups(self.path, doc, 1), [])


class RealData(unittest.TestCase):
    """Controls on the real word lists: the rule holds today, and it bites at the edge."""

    def test_the_real_data_fits_the_real_limit(self):
        stem, letter, n = largest_group()
        self.assertLessEqual(n, check_data.fuzzy_candidate_limit(), f"{stem} {letter}")

    def test_the_largest_real_group_at_and_past_the_limit(self):
        stem, letter, n = largest_group()
        path = check_data.CATEGORIES / f"{stem}.json"
        doc = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(check_data.check_letter_groups(path, doc, n), [])
        errors = check_data.check_letter_groups(path, doc, n - 1)
        self.assertTrue(any(f"{stem}.json: {n} words start with {letter}, more than the {n - 1}" in e for e in errors), errors)

    def test_the_script_on_a_copy(self):
        """check_data.py itself, on a copy of the repository's files with the limit lowered to the
        largest real group: the real lists pass, and one word more in that group fails."""
        stem, letter, n = largest_group()
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for part in ("data/tools/check_data.py", "data/tools/words.py", "data/categories", "data/voted-words-refused.json"):
            src, dst = ROOT / part, tmp / part
            dst.parent.mkdir(parents=True, exist_ok=True)
            (shutil.copytree if src.is_dir() else shutil.copy)(src, dst)
        config = tmp / "apps/validator/internal/config/config.go"
        config.parent.mkdir(parents=True)
        real = (ROOT / "apps/validator/internal/config/config.go").read_text(encoding="utf-8")
        lowered, found = re.subn(r'("VALIDATOR_FUZZY_CANDIDATES", )\d+', rf"\g<1>{n}", real)
        self.assertEqual(found, 1)
        config.write_text(lowered, encoding="utf-8")

        def run() -> subprocess.CompletedProcess:
            return subprocess.run(
                [sys.executable, str(tmp / "data/tools/check_data.py")],
                capture_output=True, text=True, encoding="utf-8", check=False,
            )

        result = run()
        self.assertEqual(result.returncode, 0, result.stderr)

        refused = tmp / "data/voted-words-refused.json"
        kept = refused.read_bytes()
        refused.write_text('{"nosuch": ["מילה"]}\n', encoding="utf-8")
        result = run()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("data/voted-words-refused.json: 'nosuch' isn't a category", result.stderr)
        refused.write_bytes(kept)

        path = tmp / f"data/categories/{stem}.json"
        doc = json.loads(path.read_text(encoding="utf-8"))
        taken = {w for lst in doc["lists"] for w in lst["words"]}
        extra = next(w for w in words(letter, n + 1) if w not in taken)
        doc["lists"].append({"source": "Rarebit contributors", "license": "MIT", "words": [extra]})
        path.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        result = run()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(f"data/categories/{stem}.json: {n + 1} words start with {letter}, more than the {n}", result.stderr)
        self.assertIn("1 problem(s)", result.stderr)

        config.write_text(real.replace('"VALIDATOR_FUZZY_CANDIDATES"', '"VALIDATOR_FUZZY"'), encoding="utf-8")
        result = run()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("can't find the default of VALIDATOR_FUZZY_CANDIDATES", result.stderr)


class RefusedWords(unittest.TestCase):
    """data/voted-words-refused.json (ADR 0195)."""

    DOCS = {"test": category(["אריה", "כף יד"])}

    def errors(self, content) -> list[str]:
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "voted-words-refused.json"
        path.write_text(content if isinstance(content, str) else json.dumps(content), encoding="utf-8")
        return check_data.check_refused(self.DOCS, path)

    def test_rule(self):
        cases = [
            # name, the file, what each error says
            ("none", {}, []),
            ("words", {"test": ["נמר", "צ'יטה"]}, []),
            ("a category that isn't there", {"nosuch": ["נמר"]}, ["'nosuch' isn't a category"]),
            ("a word that's listed", {"test": ["אריה"]}, ["'אריה' is refused, and"]),
            ("a listed word, written another way", {"test": ["כפיד"]}, ["has 'כף יד'"]),
            ("a listed word, spelled another way", {"test": ["ארייה"]}, ["has 'אריה', the same word"]),
            ("two letters aren't spellings of one word", {"test": ["כף"]}, []),
            ("not sorted", {"test": ["נמר", "ברדלס"]}, ["isn't sorted"]),
            ("twice", {"test": ["נמר", "נמר"]}, ["has a word twice"]),
            ("not clean", {"test": ["tiger"]}, ["isn't clean"]),
            ("no words", {"test": []}, ["must be a list of words"]),
            ("not words", {"test": [1]}, ["must be a list of words"]),
            ("a list", [], ["must be an object"]),
            ("not JSON", "{", ["can't be read"]),
        ]
        for name, content, want in cases:
            with self.subTest(name):
                errors = self.errors(content)
                self.assertEqual(len(errors), len(want), errors)
                for error, text in zip(errors, want):
                    self.assertIn(text, error)

    def test_a_missing_file_fails(self):
        """Losing it would bring every word a person turned down back."""
        self.assertIn("can't be read", check_data.check_refused(self.DOCS, check_data.ROOT / "data" / "nosuch.json")[0])


if __name__ == "__main__":
    unittest.main()
