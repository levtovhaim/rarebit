"""Tests for voted_words.py's rules (run by `make check`). ci/test-propose-voted-words.sh runs the script itself.

    python -m unittest discover -s data/tools -p "test_*.py"
"""

from __future__ import annotations

import json
import re
import unittest

import check_data
import voted_words
from voted_words import SOURCE, propose, read_voted


def category(name: str, *words: str, voted: tuple[str, ...] = (), **extra) -> dict:
    lists = [{"source": "Rarebit contributors", "license": "MIT", "words": sorted(words)}]
    if voted:
        lists.append({"source": SOURCE, "license": "MIT", "words": sorted(voted)})
    return {"id": name, "name": "בדיקה", "kind": "regular", "lists": lists, **extra}


DOCS = {
    "object": category("object", "כיסא", voted=("מחבת",)),
    "plant": category("plant", "תפוח", "בננה"),
    "food": category("food", "עוגת גבינה", "פיצה", refuses=["plant"]),
    "dessert": category("dessert", "עוגת גבינה", refuses=["plant"], within="food"),
    "famous": category("famous", "אדם ידוע"),
}


def added(voted: dict, branch: dict | None = None, refused: dict | None = None, blocked: str = "") -> dict:
    proposal = propose(DOCS, refused or {}, voted, branch or {}, lambda word: word == blocked)
    return {category: sorted(words) for category, words in proposal.added.items()}


class Rules(unittest.TestCase):
    def test_what_is_added(self):
        cases = [
            # name, arguments, what's added
            ("nothing", {"voted": {}}, {}),
            ("a new word", {"voted": {"object": {"סיר": 2}}}, {"object": ["סיר"]}),
            ("on the voted list already", {"voted": {"object": {"מחבת": 9}}}, {}),
            ("another spelling of a listed word", {"voted": {"object": {"כסא": 2}}}, {}),
            ("a word of another category", {"voted": {"object": {"בננה": 2}}}, {"object": ["בננה"]}),
            ("two spellings of one word: the one of more games", {"voted": {"object": {"מגרה": 2, "מגירה": 5}}}, {"object": ["מגירה"]}),
            ("two words of two letters aren't spellings of one", {"voted": {"object": {"גב": 2, "גו": 2}}}, {"object": ["גב", "גו"]}),
            ("one letter and a geresh", {"voted": {"object": {"ג'": 2}}}, {}),
            ("blocked", {"voted": {"object": {"סיר": 2}}, "blocked": "סיר"}, {}),
            ("turned down, written another way", {"voted": {"object": {"סירלחץ": 2}}, "refused": {"object": ["סיר לחץ"]}}, {}),
            ("turned down in another category", {"voted": {"object": {"סיר": 2}}, "refused": {"food": ["סיר"]}}, {"object": ["סיר"]}),
            ("a raw plant", {"voted": {"food": {"בננה": 2}, "dessert": {"תפוח": 2}}}, {}),
            ("made of a plant", {"voted": {"food": {"תפוח בדבש": 2}}}, {"food": ["תפוח בדבש"]}),
            ("a plant that's new too", {"voted": {"food": {"פיטנגו": 5}, "plant": {"פיטנגו": 2}}}, {"plant": ["פיטנגו"]}),
            ("a dessert", {"voted": {"dessert": {"קרמבו": 2}}}, {"dessert": ["קרמבו"], "food": ["קרמבו"]}),
            ("a dessert that's a food already, as the food is written", {"voted": {"dessert": {"פי-צה": 2}}}, {"dessert": ["פיצה"]}),
            ("a food and a dessert, written two ways", {"voted": {"dessert": {"קרם בו": 2}, "food": {"קרמבו": 7}}},
             {"dessert": ["קרם בו"], "food": ["קרם בו"]}),
            ("a dessert turned down as a food", {"voted": {"dessert": {"קרמבו": 2}}, "refused": {"food": ["קרמבו"]}}, {}),
            ("a food turned down as a dessert", {"voted": {"dessert": {"קרמבו": 2}, "food": {"קרמבו": 2}}, "refused": {"dessert": ["קרמבו"]}},
             {"food": ["קרמבו"]}),
            ("the branch's words stay", {"voted": {}, "branch": {"object": ["סיר"]}}, {"object": ["סיר"]}),
            ("a reviewer's spelling stays", {"voted": {"object": {"סיר לחץ": 8}}, "branch": {"object": ["סיר-לחץ"]}}, {"object": ["סיר-לחץ"]}),
            ("the branch's words that were turned down go", {"voted": {}, "branch": {"object": ["סיר"]}, "refused": {"object": ["סיר"]}}, {}),
            ("the branch's words that main has go", {"voted": {}, "branch": {"object": ["מחבת", "סיר"]}}, {"object": ["סיר"]}),
        ]
        for name, arguments, want in cases:
            with self.subTest(name):
                self.assertEqual(added(**arguments), want)

    def test_the_new_lists_pass_the_check(self):
        voted = {"object": {"סיר": 2, "אגרטל": 3}, "dessert": {"קרמבו": 2}, "plant": {"פיטנגו": 2}}
        changed = propose(DOCS, {}, voted, {}, lambda _: False).changed()
        self.assertEqual(sorted(changed), ["dessert", "food", "object", "plant"])
        self.assertEqual(changed["object"]["lists"][1]["words"], ["אגרטל", "מחבת", "סיר"])
        self.assertEqual(DOCS["object"]["lists"][1]["words"], ["מחבת"], "main's own copy changed")
        for name, doc in changed.items():
            plain = {k: v for k, v in doc.items() if k not in ("refuses", "within")}
            self.assertEqual(check_data.check(check_data.CATEGORIES / f"{name}.json", plain), [])

    def test_the_table_is_cut_at_what_github_takes(self):
        voted = {"object": {f"כלי {a}{b}{c}": 2 for a in "אבגדהזחט" for b in "כלמנסעפצ" for c in "אבגדהזחטקרשת"}}
        text = voted_words.body(propose(DOCS, {}, voted, {}, lambda _: False), voted)
        self.assertEqual(len(re.findall(r"^\| `object` \|", text, re.M)), voted_words.MAX_ROWS)
        self.assertIn(f"and {8 * 8 * 12 - voted_words.MAX_ROWS} more", text)
        self.assertLess(len(text), 65536)


class TheAnswer(unittest.TestCase):
    def read(self, words: object) -> dict:
        return read_voted(json.dumps({"words": words}), set(DOCS))

    def test_reads_words(self):
        self.assertEqual(self.read({"object": {"צ׳יפס": 2, "סיר לחץ": 3}, "food": {}}), {"object": {"צ'יפס": 2, "סיר לחץ": 3}, "food": {}})
        self.assertEqual(self.read({}), {})

    def test_refuses_the_rest(self):
        for name, words in {
            "a list": [],
            "words as a list": {"object": ["סיר"]},
            "a category of real people": {"famous": {"פלוני": 2}},
            "a final newline": {"object": {"סיר\n": 2}},
            "a control character for the text's direction": {"object": {"\u202eסיר": 2}},
            "niqqud": {"object": {"סִיר": 2}},
            "two spaces": {"object": {"סיר  לחץ": 2}},
            "a space at the end": {"object": {"סיר ": 2}},
            "one character": {"object": {"ס": 2}},
            "digits": {"object": {"סיר 2": 2}},
            "one game": {"object": {"סיר": 1}},
            "half a game": {"object": {"סיר": 2.5}},
            "a number as a float": {"object": {"סיר": 2.0}},
            "too many games": {"object": {"סיר": 10**10}},
        }.items():
            with self.subTest(name), self.assertRaises(ValueError):
                self.read(words)

    def test_refuses_more_words_than_the_view_gives(self):
        letters = "אבגדהוזחטיכלמנסעפצקרשת"
        words = {f"סיר{a}{b}{c}": 2 for a in "אב" for b in letters for c in letters}
        cut = dict(list(words.items())[:500])
        self.assertEqual(self.read({"object": cut}), {"object": cut})
        with self.assertRaisesRegex(ValueError, "more than 500 words"):
            self.read({"object": dict(list(words.items())[:250]), "food": dict(list(words.items())[250:501])})


if __name__ == "__main__":
    unittest.main()
