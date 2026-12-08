#!/usr/bin/env python3
"""Refresh the Wikidata word list of a category in data/categories/<id>.json.

Run from the repository root, with the Python from .mise.toml (standard library only):

    python data/tools/wikidata_seed.py            # every category in QUERIES
    python data/tools/wikidata_seed.py city       # one category

For each category it runs the category's SPARQL queries against the Wikidata Query Service and
cleans each Hebrew label (words.clean, after reading : , . ! ? ; as spaces). A word is kept only if:
- it has at most MAX_WORDS words;
- no other list of the category has it: the hand-written lists are never changed;
- wikidata_exclude.json doesn't list it for the category: words a review rejected, by reason.
The result replaces the category's list whose source is "Wikidata", which goes last in the file.
Wikidata's content is CC0-1.0.

It is gentle with the service: one query at a time, PAUSE seconds apart. A 429 or 503 waits as the
service asks (Retry-After, at most MAX_WAIT seconds) and the run stops after ATTEMPTS tries; any
other error stops it at once. A category's file is written only once all its queries answered.
Set WIKIDATA_USER_AGENT to name your client to the service.
"""

from __future__ import annotations

import datetime as dt
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable, Iterable

from words import clean

ROOT = Path(__file__).resolve().parents[2]
CATEGORIES = ROOT / "data" / "categories"
EXCLUDE = Path(__file__).resolve().parent / "wikidata_exclude.json"
ENDPOINT = "https://query.wikidata.org/sparql"
USER_AGENT = os.environ.get("WIKIDATA_USER_AGENT", "word-list-seed/0.2 (python-urllib)")
SOURCE = "Wikidata"
MAX_WORDS = 3
PAUSE = 20  # seconds between two queries
ATTEMPTS = 4
MAX_WAIT = 300  # seconds: the longest Retry-After it honors

# An item with an article in Hebrew Wikipedia (?item): a name Hebrew readers know, written as they
# write it. It also keeps out most transliterated labels that no one reads.
HE_ARTICLE = "?article schema:about ?item ; schema:isPartOf <https://he.wikipedia.org/> ."
HE_LABEL = '?item rdfs:label ?label . FILTER(LANG(?label) = "he")'

# Each category's queries, all selecting ?label. Only categories whose output has been reviewed are
# here: a new one comes with its first reviewed list and its exclusions.
QUERIES: dict[str, list[str]] = {
    # Sovereign states and countries that still exist.
    "country": [
        f"""
SELECT DISTINCT ?label WHERE {{
  {{ ?item wdt:P31 wd:Q3624078 }} UNION {{ ?item wdt:P31 wd:Q6256 }}
  FILTER NOT EXISTS {{ ?item wdt:P576 ?dissolved }}
  {HE_LABEL}
}}""",
    ],
    "city": [
        # Cities of 100,000 people or more anywhere.
        f"""
SELECT DISTINCT ?label WHERE {{
  ?item wdt:P1082 ?population . FILTER(?population >= 100000)
  {HE_ARTICLE}
  ?item wdt:P31 wd:Q515 .
  {HE_LABEL}
}}""",
        # Places in Israel with a population: cities, towns, kibbutzim, moshavim, villages. This also
        # returns districts, blocs and neighborhoods, which wikidata_exclude.json drops by name.
        f"""
SELECT DISTINCT ?label WHERE {{
  ?item wdt:P17 wd:Q801 ; wdt:P1082 ?population .
  {HE_ARTICLE}
  {HE_LABEL}
}}""",
    ],
}

# Punctuation that names carry but answers don't, read as a space so the label isn't dropped.
PUNCTUATION = str.maketrans({c: " " for c in ":,.!?;"})


def fetch(
    query: str,
    opener: Callable = urllib.request.urlopen,
    sleep: Callable[[float], None] = time.sleep,
    attempts: int = ATTEMPTS,
) -> list[str]:
    """The ?label values of a query. Waits on 429/503 as the service asks; raises on anything else."""
    url = ENDPOINT + "?" + urllib.parse.urlencode({"query": query, "format": "json"})
    request = urllib.request.Request(
        url, headers={"User-Agent": USER_AGENT, "Accept": "application/sparql-results+json"}
    )
    for attempt in range(1, attempts + 1):
        try:
            with opener(request, timeout=90) as response:
                data = json.load(response)
            return [row["label"]["value"] for row in data["results"]["bindings"]]
        except urllib.error.HTTPError as error:
            if error.code not in (429, 503) or attempt == attempts:
                raise
            retry_after = (error.headers.get("Retry-After") or "").strip()
            wait = min(int(retry_after), MAX_WAIT) if retry_after.isdigit() else 65
            print(f"  HTTP {error.code}, waiting {wait}s (attempt {attempt}/{attempts})", flush=True)
            sleep(wait)
    raise AssertionError("unreachable")


def load_exclude(path: Path = EXCLUDE) -> dict[str, set[str]]:
    """Words a review rejected, per category (the file groups them by reason)."""
    doc = json.loads(path.read_text(encoding="utf-8"))
    return {category: {w for words in reasons.values() for w in words} for category, reasons in doc.items()}


def select(labels: Iterable[str], taken: set[str], exclude: set[str], max_words: int = MAX_WORDS) -> list[str]:
    """The clean words of these labels that no other list has and no review rejected, sorted."""
    words = set()
    for label in labels:
        word = clean(label.translate(PUNCTUATION))
        if word and len(word.split()) <= max_words and word not in taken and word not in exclude:
            words.add(word)
    return sorted(words)


def merge(doc: dict, words: list[str], category: str, retrieved: str) -> dict:
    """The document with its Wikidata list replaced by these words, last; other lists unchanged."""
    other = [lst for lst in doc["lists"] if lst["source"] != SOURCE]
    lists = list(other)
    if words:
        lists.append({
            "source": SOURCE,
            "license": "CC0-1.0",
            "url": "https://www.wikidata.org/",
            "query": f"data/tools/wikidata_seed.py ({category})",
            "retrieved": retrieved,
            "words": words,
        })
    return {**doc, "lists": lists}


def refresh(category: str, exclude: dict[str, set[str]], first: bool) -> None:
    path = CATEGORIES / f"{category}.json"
    doc = json.loads(path.read_text(encoding="utf-8"))
    labels: list[str] = []
    for i, query in enumerate(QUERIES[category]):
        if not (first and i == 0):
            time.sleep(PAUSE)
        labels += fetch(query)
    taken = {w for lst in doc["lists"] if lst["source"] != SOURCE for w in lst["words"]}
    words = select(labels, taken, exclude.get(category, set()))
    doc = merge(doc, words, category, dt.date.today().isoformat())
    path.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(f"{category}: {len(set(labels))} labels, {len(words)} words in the Wikidata list")


def main(argv: list[str]) -> None:
    categories = argv or list(QUERIES)
    for category in categories:
        if category not in QUERIES:
            sys.exit(f"no queries for {category} (have: {', '.join(QUERIES)})")
    exclude = load_exclude()
    for i, category in enumerate(categories):
        refresh(category, exclude, first=i == 0)


if __name__ == "__main__":
    main(sys.argv[1:])
