"""Tests for wikidata_seed.py, offline (run by `make check`).

    python -m unittest discover -s data/tools -p "test_*.py"
"""

from __future__ import annotations

import email.message
import io
import json
import unittest
import urllib.error

import wikidata_seed as seed
from words import clean


def http_error(code: int, retry_after: str | None = None) -> urllib.error.HTTPError:
    headers = email.message.Message()
    if retry_after is not None:
        headers["Retry-After"] = retry_after
    return urllib.error.HTTPError(seed.ENDPOINT, code, "error", headers, io.BytesIO(b""))


def answer(*labels: str) -> io.BytesIO:
    rows = [{"label": {"type": "literal", "value": label}} for label in labels]
    return io.BytesIO(json.dumps({"results": {"bindings": rows}}).encode())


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

    def fetch(self, opener, attempts=seed.ATTEMPTS):
        return seed.fetch("SELECT ?label WHERE {}", opener=opener, sleep=self.waits.append, attempts=attempts)

    def test_returns_the_labels(self):
        opener = FakeOpener(answer("חיפה", "עכו"))
        self.assertEqual(self.fetch(opener), ["חיפה", "עכו"])
        self.assertEqual(self.waits, [])

    def test_names_the_client_and_asks_for_json(self):
        opener = FakeOpener(answer())
        self.fetch(opener)
        request = opener.requests[0]
        self.assertEqual(request.get_header("User-agent"), seed.USER_AGENT)
        self.assertEqual(request.get_header("Accept"), "application/sparql-results+json")
        self.assertNotIn("@", seed.USER_AGENT)

    def test_waits_as_the_service_asks_then_retries(self):
        opener = FakeOpener(http_error(429, "7"), http_error(503), answer("חיפה"))
        self.assertEqual(self.fetch(opener), ["חיפה"])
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


class SelectTest(unittest.TestCase):
    def test_keeps_clean_new_words_sorted_once(self):
        labels = ["עכו", "חיפה", "חיפה", "נצרת (עיר)", "שר הטבעות: שיבת המלך"]
        self.assertEqual(
            seed.select(labels, taken=set(), exclude=set(), max_words=5),
            ["חיפה", "נצרת", "עכו", "שר הטבעות שיבת המלך"],
        )

    def test_drops_what_isnt_an_answer(self):
        labels = ["Haifa", "חיפה 2", "א", "באר שבע", "קריית שמונה עילית החדשה"]
        self.assertEqual(seed.select(labels, taken=set(), exclude=set(), max_words=3), ["באר שבע"])

    def test_drops_words_other_lists_have_and_excluded_words(self):
        labels = ["חיפה", "עכו", "מחוז חיפה"]
        self.assertEqual(seed.select(labels, taken={"חיפה"}, exclude={"מחוז חיפה"}), ["עכו"])


class MergeTest(unittest.TestCase):
    def doc(self, *lists):
        return {"id": "city", "name": "עיר", "kind": "regular", "lists": list(lists)}

    def test_puts_the_wikidata_list_last_and_keeps_the_others(self):
        hand = {"source": "Rarebit contributors", "license": "MIT", "words": ["חיפה"]}
        old = {"source": "Wikidata", "license": "CC0-1.0", "words": ["ישן"]}
        merged = seed.merge(self.doc(old, hand), ["עכו"], "city", "2026-12-08")
        self.assertEqual(merged["lists"][0], hand)
        self.assertEqual(merged["lists"][1], {
            "source": "Wikidata",
            "license": "CC0-1.0",
            "url": "https://www.wikidata.org/",
            "query": "data/tools/wikidata_seed.py (city)",
            "retrieved": "2026-12-08",
            "words": ["עכו"],
        })
        self.assertEqual(len(merged["lists"]), 2)

    def test_no_words_no_list(self):
        hand = {"source": "Rarebit contributors", "license": "MIT", "words": ["חיפה"]}
        old = {"source": "Wikidata", "license": "CC0-1.0", "words": ["ישן"]}
        self.assertEqual(seed.merge(self.doc(hand, old), [], "city", "2026-12-08")["lists"], [hand])


class CommittedFilesTest(unittest.TestCase):
    """The exclusion file and the Wikidata lists in data/categories agree with the script's rules."""

    def test_every_query_category_has_a_file(self):
        for category in seed.QUERIES:
            self.assertTrue((seed.CATEGORIES / f"{category}.json").is_file(), category)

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
            self.assertIn(doc["id"], seed.QUERIES, f"{path.name}: a Wikidata list with no query")
            self.assertEqual(sources.count(seed.SOURCE), 1, path.name)
            self.assertEqual(sources[-1], seed.SOURCE, f"{path.name}: the Wikidata list must be last")
            words = doc["lists"][-1]["words"]
            rejected = exclude.get(doc["id"], set()) & set(words)
            self.assertFalse(rejected, f"{path.name}: excluded words in the Wikidata list: {sorted(rejected)}")
            long = [w for w in words if len(w.split()) > seed.MAX_WORDS]
            self.assertFalse(long, f"{path.name}: more than {seed.MAX_WORDS} words: {long}")


if __name__ == "__main__":
    unittest.main()
