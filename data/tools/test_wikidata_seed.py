"""Tests for wikidata_seed.py, offline (run by `make check`).

    python -m unittest discover -s data/tools -p "test_*.py"
"""

from __future__ import annotations

import email.message
import io
import json
import unittest
import urllib.error
import urllib.parse
from collections import Counter

import wikidata_seed as seed
from words import clean

WDQS = seed.ENDPOINTS["wdqs"]


def http_error(code: int, retry_after: str | None = None) -> urllib.error.HTTPError:
    headers = email.message.Message()
    if retry_after is not None:
        headers["Retry-After"] = retry_after
    return urllib.error.HTTPError(WDQS, code, "error", headers, io.BytesIO(b""))


def answer(*rows: tuple[str, int] | str) -> io.BytesIO:
    bindings = []
    for row in rows:
        label, links = (row, None) if isinstance(row, str) else row
        binding = {"label": {"type": "literal", "value": label}}
        if links is not None:
            binding["links"] = {"type": "literal", "value": str(links)}
        bindings.append(binding)
    return io.BytesIO(json.dumps({"results": {"bindings": bindings}}).encode())


class FakeOpener:
    """Plays a script of responses (bytes) and errors (raised), and records the requests."""

    def __init__(self, *script):
        self.script = list(script)
        self.requests = []

    def __call__(self, request, timeout):
        self.requests.append(request)
        step = self.script.pop(0)
        if isinstance(step, Exception):
            raise step
        return step


class FetchTest(unittest.TestCase):
    def setUp(self):
        self.waits = []

    def fetch(self, opener, attempts=seed.ATTEMPTS, endpoint=WDQS):
        return seed.fetch("SELECT ?label WHERE {}", endpoint, opener=opener, sleep=self.waits.append, attempts=attempts)

    def test_returns_labels_and_sitelinks(self):
        opener = FakeOpener(answer(("חיפה", 120), "עכו"))
        self.assertEqual(self.fetch(opener), [("חיפה", 120), ("עכו", 0)])
        self.assertEqual(self.waits, [])

    def test_names_the_client_asks_for_json_and_declares_the_prefixes(self):
        opener = FakeOpener(answer())
        self.fetch(opener, endpoint=seed.ENDPOINTS["qlever"])
        request = opener.requests[0]
        self.assertEqual(request.full_url, seed.ENDPOINTS["qlever"])
        self.assertEqual(request.get_header("User-agent"), seed.USER_AGENT)
        self.assertEqual(request.get_header("Accept"), "application/sparql-results+json")
        self.assertNotIn("@", seed.USER_AGENT)
        query = urllib.parse.parse_qs(request.data.decode())["query"][0]
        self.assertTrue(query.startswith(seed.PREFIXES))
        self.assertTrue(query.endswith("SELECT ?label WHERE {}"))

    def test_waits_as_the_service_asks_then_retries(self):
        opener = FakeOpener(http_error(429, "7"), http_error(503), answer("חיפה"))
        self.assertEqual(self.fetch(opener), [("חיפה", 0)])
        self.assertEqual(self.waits, [7, 65])

    def test_caps_a_long_retry_after(self):
        opener = FakeOpener(http_error(429, "86400"), answer())
        self.fetch(opener)
        self.assertEqual(self.waits, [seed.MAX_WAIT])

    def test_stops_after_the_last_attempt(self):
        opener = FakeOpener(*[http_error(429, "1")] * 3)
        with self.assertRaises(urllib.error.HTTPError):
            self.fetch(opener, attempts=3)
        self.assertEqual(len(opener.requests), 3)
        self.assertEqual(self.waits, [1, 1])

    def test_other_errors_stop_at_once(self):
        opener = FakeOpener(http_error(500), answer("never read"))
        with self.assertRaises(urllib.error.HTTPError):
            self.fetch(opener)
        self.assertEqual(len(opener.requests), 1)
        self.assertEqual(self.waits, [])


class SpellingKeyTest(unittest.TestCase):
    def test_matches_hebrew_normalize_examples(self):
        self.assertEqual(seed.spelling_key("שולחן"), seed.spelling_key("שלחן"))
        self.assertEqual(seed.spelling_key("שווייץ"), seed.spelling_key("שוויץ"))
        self.assertEqual(seed.spelling_key("תל-אביב"), seed.spelling_key("תל אביב"))
        self.assertNotEqual(seed.spelling_key("שבדיה"), seed.spelling_key("שוודיה"))
        self.assertNotEqual(seed.spelling_key("תפוז"), seed.spelling_key("תפוח"))

    def test_keeps_the_first_and_last_letter(self):
        self.assertEqual(seed.spelling_key("יונה"), "ינה")
        self.assertEqual(seed.spelling_key("אבו"), "אבו")
        self.assertEqual(seed.spelling_key("וויליאמס"), "ולאמס")


class SelectTest(unittest.TestCase):
    def select(self, rows, taken=(), exclude=frozenset(), **kw):
        rows = [(r, 0) if isinstance(r, str) else r for r in rows]
        return seed.select(rows, taken, set(exclude), **kw)

    def test_keeps_clean_new_words_sorted_once(self):
        labels = ["עכו", "חיפה", "חיפה", "נצרת (עיר)", "שר הטבעות: שיבת המלך"]
        self.assertEqual(self.select(labels, max_words=5), ["חיפה", "נצרת", "עכו", "שר הטבעות שיבת המלך"])

    def test_drops_what_isnt_an_answer(self):
        labels = ["Haifa", "חיפה 2", "א", "באר שבע", "קריית שמונה עילית החדשה"]
        self.assertEqual(self.select(labels, max_words=3), ["באר שבע"])

    def test_drops_words_other_lists_have_and_excluded_words(self):
        labels = ["חיפה", "עכו", "מחוז חיפה"]
        self.assertEqual(self.select(labels, taken={"חיפה"}, exclude={"מחוז חיפה"}), ["עכו"])

    def test_drops_spelling_variants_of_kept_words(self):
        # שוויץ is a variant of the listed שווייץ; of two new variants the better-known one stays.
        rows = [("שוויץ", 300), ("רומניה", 10), ("רומנייה", 200), ("רומא", 5)]
        self.assertEqual(self.select(rows, taken={"שווייץ"}), ["רומא", "רומנייה"])

    def test_a_full_letter_keeps_the_best_known_words(self):
        rows = [("אבא", 1), ("אגם", 9), ("אדם", 5), ("בית", 1)]
        self.assertEqual(self.select(rows, taken={"אור"}, letter_cap=3), ["אגם", "אדם", "בית"])

    def test_counts_a_final_form_as_its_letter(self):
        self.assertEqual(seed.first_letter("ךך"), "כ")


class MergeTest(unittest.TestCase):
    def doc(self, *lists):
        return {"id": "city", "name": "עיר", "kind": "regular", "lists": list(lists)}

    def test_puts_the_wikidata_list_last_and_keeps_the_others(self):
        hand = {"source": "Rarebit contributors", "license": "MIT", "words": ["חיפה"]}
        old = {"source": "Wikidata", "license": "CC0-1.0", "words": ["ישן"]}
        merged = seed.merge(self.doc(old, hand), ["עכו"], "city", "2026-12-08", WDQS)
        self.assertEqual(merged["lists"][0], hand)
        self.assertEqual(merged["lists"][1], {
            "source": "Wikidata",
            "license": "CC0-1.0",
            "url": WDQS,
            "query": "data/tools/wikidata_seed.py (city)",
            "retrieved": "2026-12-08",
            "words": ["עכו"],
        })
        self.assertEqual(len(merged["lists"]), 2)

    def test_no_words_no_list(self):
        hand = {"source": "Rarebit contributors", "license": "MIT", "words": ["חיפה"]}
        old = {"source": "Wikidata", "license": "CC0-1.0", "words": ["ישן"]}
        self.assertEqual(seed.merge(self.doc(hand, old), [], "city", "2026-12-08", WDQS)["lists"], [hand])


class CommittedFilesTest(unittest.TestCase):
    """The exclusion file and the Wikidata lists in data/categories agree with the script's rules."""

    def test_every_category_has_a_file_and_a_known_endpoint(self):
        for category, spec in seed.CATEGORIES_SPEC.items():
            self.assertTrue((seed.CATEGORIES / f"{category}.json").is_file(), category)
            self.assertIn(spec.endpoint, seed.ENDPOINTS, category)
            self.assertTrue(spec.queries, category)

    def test_letter_cap_is_well_under_the_validators_limit(self):
        import check_data

        self.assertLessEqual(seed.LETTER_CAP, check_data.fuzzy_candidate_limit() * 0.8)

    def test_exclusions_are_clean_sorted_and_listed_once(self):
        doc = json.loads(seed.EXCLUDE.read_text(encoding="utf-8"))
        for category, reasons in doc.items():
            self.assertTrue((seed.CATEGORIES / f"{category}.json").is_file(), category)
            seen = set()
            for reason, words in reasons.items():
                self.assertTrue(words, f"{category}: {reason}: empty")
                self.assertEqual(words, sorted(words), f"{category}: {reason}: not sorted")
                for word in words:
                    self.assertEqual(clean(word), word, f"{category}: {word!r} isn't clean")
                    self.assertNotIn(word, seen, f"{category}: {word!r} listed twice")
                    seen.add(word)

    def test_wikidata_lists_follow_the_rules(self):
        exclude = seed.load_exclude()
        for path in sorted(seed.CATEGORIES.glob("*.json")):
            doc = json.loads(path.read_text(encoding="utf-8"))
            sources = [lst["source"] for lst in doc["lists"]]
            if seed.SOURCE not in sources:
                continue
            spec = seed.CATEGORIES_SPEC.get(doc["id"])
            self.assertIsNotNone(spec, f"{path.name}: a Wikidata list with no query")
            self.assertEqual(sources.count(seed.SOURCE), 1, path.name)
            self.assertEqual(sources[-1], seed.SOURCE, f"{path.name}: the Wikidata list must be last")
            wikidata = doc["lists"][-1]
            self.assertIn(wikidata["url"], seed.ENDPOINTS.values(), path.name)
            words = wikidata["words"]
            rejected = exclude.get(doc["id"], set()) & set(words)
            self.assertFalse(rejected, f"{path.name}: excluded words in the Wikidata list: {sorted(rejected)}")
            long = [w for w in words if len(w.split()) > spec.max_words]
            self.assertFalse(long, f"{path.name}: more than {spec.max_words} words: {long}")
            hand = [w for lst in doc["lists"][:-1] for w in lst["words"]]
            keys = {seed.spelling_key(w) for w in hand}
            variants = [w for w in words if seed.spelling_key(w) in keys]
            self.assertFalse(variants, f"{path.name}: spelling variants of listed words: {variants}")
            per_letter = Counter(seed.first_letter(w) for w in hand + words)
            over = {k: n for k, n in per_letter.items() if n > max(seed.LETTER_CAP, Counter(map(seed.first_letter, hand))[k])}
            self.assertFalse(over, f"{path.name}: letters over the cap: {over}")


if __name__ == "__main__":
    unittest.main()
