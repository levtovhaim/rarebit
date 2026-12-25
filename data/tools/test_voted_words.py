"""Tests for voted_words.py's rules (run by `make check`). ci/test-propose-voted-words.sh runs the script itself.

    python -m unittest discover -s data/tools -p "test_*.py"
"""

from __future__ import annotations

import json
import re
import unittest
from unittest import mock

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


def many_words(first: str, n: int) -> list[str]:
    """n words of four letters that no spelling makes one."""
    letters = "אבגדהזחטכל"
    return [f"{first}{letters[i // 10]}{letters[i % 10]}ת" for i in range(n)]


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
            ("turned down, spelled another way", {"voted": {"object": {"מגרה": 2, "מגירה": 5}}, "refused": {"object": ["מיגרה"]}}, {}),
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

    def test_an_open_proposal_holds_so_many(self):
        """Main has none of them: those on the branch stay and count, the voted ones get the room that's left."""
        self.assertEqual(voted_words.MAX_OPEN, 40)
        few, many = many_words("ק", 39), many_words("ר", 60)
        for name, voted, branch, want, waiting in (
            ("as many as it holds", {"object": dict.fromkeys(few + ["סיר"], 2)}, {}, {"object": 40}, 0),
            ("one more", {"object": dict.fromkeys(few + ["סיר", "דלי"], 2)}, {}, {"object": 40}, 1),
            ("the branch's count", {"object": {"סיר": 9, "דלי": 8}}, {"object": few}, {"object": 40}, 1),
            ("the branch is over it", {"object": {"סיר": 9}}, {"object": many}, {"object": 60}, 1),
            ("words main has don't count", {"object": {"סיר": 2}}, {"object": few + ["מחבת"]}, {"object": 40}, 0),
            ("a dessert that's a food too is one word", {"dessert": dict.fromkeys(few + ["קרמבו"], 2)}, {}, {"dessert": 40, "food": 40}, 0),
            ("and one on the branch", {"object": {"סיר": 2}}, {"dessert": few, "food": few}, {"dessert": 39, "food": 39, "object": 1}, 0),
            ("words that can't be added don't wait", {"object": dict.fromkeys(few + ["סיר", "כסא"], 2)}, {}, {"object": 40}, 0),
        ):
            with self.subTest(name):
                proposal = propose(DOCS, {}, voted, branch, lambda _: False)
                self.assertEqual({c: len(words) for c, words in proposal.added.items()}, want)
                self.assertEqual(proposal.waiting, waiting)
                self.assertLessEqual(set(branch.get("object", [])) - {"מחבת"}, set(proposal.added.get("object", [])))

    def test_the_most_games_go_first(self):
        voted = {
            "object": dict.fromkeys(many_words("ק", 30), 3) | {"דלי": 2, "סיר": 2},
            "plant": dict.fromkeys(many_words("ר", 8), 3) | {"אגס": 2, "זמיר": 9},
        }
        added = propose(DOCS, {}, voted, {}, lambda _: False).added
        # 39 of more than two games, and one of the three that have two: object is before plant, דלי before סיר
        self.assertEqual({*added["object"], *added["plant"]} & {"דלי", "סיר", "אגס", "זמיר"}, {"דלי", "זמיר"})

    def test_a_full_letter_stops_only_its_own_words(self):
        """check_data.py's most words under one letter, 4 here."""
        docs = DOCS | {
            "object": category("object", "כיסא", "כפית", "כר", voted=("כד",)),
            "food": category("food", "פיצה", "פלפל", "פול", "פסטה", refuses=["plant"]),
            "dessert": category("dessert", "פיצה", refuses=["plant"], within="food"),
        }
        voted = {"object": {"כובע": 9, "ךרית": 2, "סיר": 2}, "dessert": {"פבלובה": 2, "פול": 2, "קרמבו": 2}, "city": {}}
        with mock.patch.object(check_data, "fuzzy_candidate_limit", return_value=4):
            proposal = propose(docs, {}, voted, {"object": ["כלוב"]}, lambda _: False)
            self.assertEqual(proposal.added, {"object": ["סיר"], "dessert": ["פול", "קרמבו"], "food": ["קרמבו"]})
            # The branch's word had room until main got another; a final letter counts as its regular one
            self.assertEqual(proposal.no_room, {("object", "כלוב"), ("object", "כובע"), ("object", "כרית"), ("food", "פבלובה")})
            self.assertEqual(proposal.waiting, 0)
            for name, doc in proposal.changed().items():
                self.assertEqual(check_data.check_letter_groups(check_data.CATEGORIES / f"{name}.json", doc, 4), [])
            # The words of one proposal fill it too
            voted = {"object": {"סיר": 2, "סכין": 2, "ספסל": 2, "סולם": 2, "סדין": 2}}
            self.assertEqual(len(propose(docs, {}, voted, {}, lambda _: False).added["object"]), 4)

    def test_the_text(self):
        voted = {"object": {"סיר": 7}, "dessert": {"קרם בו": 3}}
        rows = {"object": ["סיר", "דלי"], "food": ["קרמבו"], "dessert": ["קרמבו"]}
        said = voted_words.body(rows, DOCS, voted, {"waiting": 0, "no_room": 0})
        for row in ("| `object` | סיר | 7 |", "| `object` | דלי | – |", "| `food` | קרמבו | 3 |", "| `dessert` | קרמבו | 3 |"):
            self.assertIn(f"\n{row}\n", said)
        for left_out, waits, full in (((0, 0), False, False), ((3, 0), True, False), ((0, 2), False, True)):
            said = voted_words.body(rows, DOCS, voted, dict(zip(("waiting", "no_room"), left_out)))
            self.assertEqual("**Words waiting: 3.** This holds 40 at most" in said, waits)
            self.assertEqual("**Words with no room: 2.**" in said, full)
        self.assertIn("No word is left to add", voted_words.body({"object": []}, DOCS, voted, {"waiting": 0, "no_room": 0}))

    def test_the_table_is_cut_at_what_github_takes(self):
        words = [f"כלי {a}{b}{c}" for a in "אבגדהזחט" for b in "כלמנסעפצ" for c in "אבגדהזחטקרשת"]
        said = voted_words.body({"object": words}, DOCS, {}, {"waiting": 10_000, "no_room": 10_000})
        self.assertEqual(len(re.findall(r"^\| `object` \|", said, re.M)), voted_words.MAX_ROWS)
        self.assertIn(f"and {8 * 8 * 12 - voted_words.MAX_ROWS} more", said)
        self.assertLess(len(said), 65536)

    def test_reads_two_numbers_and_nothing_else(self):
        self.assertEqual(voted_words.read_left_out('{"waiting": 3, "no_room": 0}'), {"waiting": 3, "no_room": 0})
        for text in (
            "", "[3, 0]", '{"waiting": 3}', '{"waiting": 3, "no_room": 0, "more": 1}', '{"waiting": "3", "no_room": 0}',
            '{"waiting": true, "no_room": 0}', '{"waiting": -1, "no_room": 0}', '{"waiting": 10001, "no_room": 0}', '{"waiting": 1.5, "no_room": 0}',
        ):
            with self.subTest(text), self.assertRaises(ValueError):
                voted_words.read_left_out(text)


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
        cut = dict(list(words.items())[:200])
        self.assertEqual(self.read({"object": cut}), {"object": cut})
        with self.assertRaisesRegex(ValueError, "more than 200 words"):
            self.read({"object": dict(list(words.items())[:100]), "food": dict(list(words.items())[100:201])})


if __name__ == "__main__":
    unittest.main()
