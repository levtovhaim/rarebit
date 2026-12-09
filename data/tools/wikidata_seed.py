#!/usr/bin/env python3
"""Refresh the Wikidata word list of a category in data/categories/<id>.json.

Run from the repository root, with the Python from .mise.toml (standard library only):

    python data/tools/wikidata_seed.py                      # every category in CATEGORIES
    python data/tools/wikidata_seed.py city animal          # some categories
    python data/tools/wikidata_seed.py --endpoint qlever city   # all queries on one endpoint

Each category's SPARQL queries select ?label (a Hebrew label) and ?links (the item's sitelink
count). They run against the category's endpoint: the Wikidata Query Service, or QLever over the
same Wikidata data for queries that walk the taxon or subclass trees, which time out on the query
service. Each label is cleaned (words.clean, after reading : , . ! ? ; as spaces), and a word is
kept only if:
- it has at most the category's max_words words;
- no other list of the category has it: the hand-written lists are never changed;
- wikidata_exclude.json doesn't list it for the category: words a review rejected, by reason;
- its spelling key (vav and yod inside the word dropped, as hebrew-normalize does) differs from
  every word already kept for the category: a spelling variant is already a valid answer;
- its starting letter still has room under LETTER_CAP words in the category, hand-written words
  included, so the validator's typo search (500 per letter) reads every word. Labels go in by
  sitelink count, most first, so when a letter fills up the best-known names are the ones in.
The result replaces the category's list whose source is "Wikidata", which goes last in the file,
with the endpoint as its url. Wikidata's content is CC0-1.0, whichever endpoint serves it.

It is gentle with the services: one query at a time, PAUSE seconds apart. A 429 or 503 waits as the
service asks (Retry-After, at most MAX_WAIT seconds) and the run stops after ATTEMPTS tries; any
other error stops it at once. A category's file is written only once all its queries answered.
Set WIKIDATA_USER_AGENT to name your client to the services.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterable

from words import clean

ROOT = Path(__file__).resolve().parents[2]
CATEGORIES = ROOT / "data" / "categories"
EXCLUDE = Path(__file__).resolve().parent / "wikidata_exclude.json"
ENDPOINTS = {
    "wdqs": "https://query.wikidata.org/sparql",
    "qlever": "https://qlever.dev/api/wikidata",
}
USER_AGENT = os.environ.get("WIKIDATA_USER_AGENT", "word-list-seed/0.3 (python-urllib)")
SOURCE = "Wikidata"
PAUSE = 20  # seconds between two queries
ATTEMPTS = 4
MAX_WAIT = 300  # seconds: the longest Retry-After it honors
TIMEOUT = 300  # seconds for one query
LETTER_CAP = 300  # words per starting letter in a category, well under the validator's 500

# QLever needs every prefix declared; the query service accepts the same declarations.
PREFIXES = """PREFIX wd: <http://www.wikidata.org/entity/>
PREFIX wdt: <http://www.wikidata.org/prop/direct/>
PREFIX wikibase: <http://wikiba.se/ontology#>
PREFIX schema: <http://schema.org/>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
"""

# An item with an article in Hebrew Wikipedia (?item): a name Hebrew readers know, written as they
# write it. It also keeps out most transliterated labels that no one reads.
HE_ARTICLE = "?article schema:about ?item ; schema:isPartOf <https://he.wikipedia.org/> ."
HE_LABEL = '?item rdfs:label ?label . FILTER(LANG(?label) = "he")'
LINKS = "?item wikibase:sitelinks ?links ."


@dataclass(frozen=True)
class Category:
    queries: tuple[str, ...]
    endpoint: str = "wdqs"
    max_words: int = 3



def taxa(kingdom: str) -> str:
    """Species, subspecies and genera of a kingdom with a Hebrew article; a fossil taxon only when
    it is widely known (40+ sitelinks: the dinosaurs players name)."""
    return f"""
SELECT DISTINCT ?label ?links WHERE {{
  ?item wdt:P171+ wd:{kingdom} ; wdt:P105 ?rank .
  VALUES ?rank {{ wd:Q7432 wd:Q68947 wd:Q34740 }}
  {HE_ARTICLE} {HE_LABEL} {LINKS}
  OPTIONAL {{ ?item wdt:P31 ?fossil . FILTER(?fossil = wd:Q23038290) }}
  FILTER(!BOUND(?fossil) || ?links >= 40)
}}"""


def labeled(*kinds: str) -> str:
    """Items of these kinds with a Hebrew label: given names and family names, which seldom have a
    Hebrew article of their own."""
    values = " ".join(f"wd:{k}" for k in kinds)
    return f"""
SELECT DISTINCT ?label ?links WHERE {{
  ?item wdt:P31 ?kind . VALUES ?kind {{ {values} }}
  {HE_LABEL} {LINKS}
}}"""


# Wikidata's classes of given names: male, female and unisex.
MALE, FEMALE, UNISEX = "Q12308941", "Q11879590", "Q3409032"
FAMILY_NAME = "Q101352"

# Only categories whose output has been reviewed are here: a new one comes with its first reviewed
# list and its exclusions.
CATEGORIES_SPEC: dict[str, Category] = {
    # Sovereign states and countries that still exist.
    "country": Category((
        f"""
SELECT DISTINCT ?label ?links WHERE {{
  {{ ?item wdt:P31 wd:Q3624078 }} UNION {{ ?item wdt:P31 wd:Q6256 }}
  FILTER NOT EXISTS {{ ?item wdt:P576 ?dissolved }}
  {HE_LABEL} {LINKS}
}}""",
    )),
    "city": Category((
        # Cities of 100,000 people or more anywhere.
        f"""
SELECT DISTINCT ?label ?links WHERE {{
  ?item wdt:P1082 ?population . FILTER(?population >= 100000)
  {HE_ARTICLE}
  ?item wdt:P31 wd:Q515 .
  {HE_LABEL} {LINKS}
}}""",
        # Places in Israel with a population: cities, towns, kibbutzim, moshavim, villages. This also
        # returns districts, blocs and neighborhoods, which wikidata_exclude.json drops by name.
        f"""
SELECT DISTINCT ?label ?links WHERE {{
  ?item wdt:P17 wd:Q801 ; wdt:P1082 ?population .
  {HE_ARTICLE}
  {HE_LABEL} {LINKS}
}}""",
    ), endpoint="qlever"),
    "animal": Category((taxa("Q729"),), endpoint="qlever"),
    "plant": Category((taxa("Q756"),), endpoint="qlever"),
    # Names: a unisex name is a boy's and a girl's name; two words at most (ז'אן-פול, בן ציון).
    "boy-name": Category((labeled(MALE, UNISEX),), endpoint="qlever", max_words=2),
    "girl-name": Category((labeled(FEMALE, UNISEX),), endpoint="qlever", max_words=2),
    "name": Category((labeled(MALE, FEMALE, UNISEX),), endpoint="qlever", max_words=2),
    "surname": Category((labeled(FAMILY_NAME),), endpoint="qlever", max_words=2),
    # People with a Hebrew article: living ones are famous, the dead are historical figures.
    "famous": Category((
        f"""
SELECT DISTINCT ?label ?links WHERE {{
  ?item wdt:P31 wd:Q5 ; wdt:P569 ?born . FILTER(YEAR(?born) >= 1920)
  FILTER NOT EXISTS {{ ?item wdt:P570 ?died }}
  {HE_ARTICLE} {HE_LABEL} {LINKS} FILTER(?links >= 15)
}}""",
    ), endpoint="qlever"),
    "historical-figure": Category((
        f"""
SELECT DISTINCT ?label ?links WHERE {{
  ?item wdt:P31 wd:Q5 ; wdt:P570 ?died .
  {HE_ARTICLE} {HE_LABEL} {LINKS} FILTER(?links >= 25)
}}""",
    ), endpoint="qlever"),
}

# Punctuation that names carry but answers don't, read as a space so the label isn't dropped.
PUNCTUATION = str.maketrans({c: " " for c in ":,.!?;"})
FINALS = str.maketrans("ךםןףץ", "כמנפצ")
HEBREW = set("אבגדהוזחטיכלמנסעפצקרשת")


def spelling_key(word: str) -> str:
    """hebrew-normalize's spelling key: letters only, finals as regular letters, vav and yod
    between the first and last letter dropped, a doubled vav or yod at either end collapsed."""
    letters = "".join(c for c in word.translate(FINALS) if c in HEBREW)
    if len(letters) < 3:
        return letters
    for double in ("וו", "יי"):
        if letters.startswith(double):
            letters = letters[1:]
        if letters.endswith(double):
            letters = letters[:-1]
    return letters[0] + "".join(c for c in letters[1:-1] if c not in "וי") + letters[-1]


def first_letter(word: str) -> str:
    return word[:1].translate(FINALS)


def fetch(
    query: str,
    endpoint: str = ENDPOINTS["wdqs"],
    opener: Callable = urllib.request.urlopen,
    sleep: Callable[[float], None] = time.sleep,
    attempts: int = ATTEMPTS,
) -> list[tuple[str, int]]:
    """(label, sitelinks) rows of a query. Waits on 429/503 as the service asks; raises on anything else."""
    body = urllib.parse.urlencode({"query": PREFIXES + query}).encode()
    request = urllib.request.Request(endpoint, data=body, headers={
        "User-Agent": USER_AGENT,
        "Accept": "application/sparql-results+json",
        "Content-Type": "application/x-www-form-urlencoded",
    })
    for attempt in range(1, attempts + 1):
        try:
            with opener(request, timeout=TIMEOUT) as response:
                data = json.load(response)
            return [
                (row["label"]["value"], int(row.get("links", {}).get("value", 0)))
                for row in data["results"]["bindings"]
            ]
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


def select(
    rows: Iterable[tuple[str, int]],
    taken: Iterable[str],
    exclude: set[str],
    max_words: int = 3,
    letter_cap: int = LETTER_CAP,
) -> list[str]:
    """The clean words of these rows that the rules above keep, sorted."""
    taken = list(taken)
    keys = {spelling_key(w) for w in taken}
    per_letter = Counter(first_letter(w) for w in taken)
    links: dict[str, int] = {}
    for label, n in rows:
        word = clean(label.translate(PUNCTUATION))
        if word and len(word.split()) <= max_words:
            links[word] = max(n, links.get(word, 0))
    kept = []
    for word in sorted(links, key=lambda w: (-links[w], w)):
        if word in exclude or spelling_key(word) in keys or per_letter[first_letter(word)] >= letter_cap:
            continue
        kept.append(word)
        keys.add(spelling_key(word))
        per_letter[first_letter(word)] += 1
    return sorted(kept)


def merge(doc: dict, words: list[str], category: str, retrieved: str, endpoint: str) -> dict:
    """The document with its Wikidata list replaced by these words, last; other lists unchanged."""
    other = [lst for lst in doc["lists"] if lst["source"] != SOURCE]
    lists = list(other)
    if words:
        lists.append({
            "source": SOURCE,
            "license": "CC0-1.0",
            "url": endpoint,
            "query": f"data/tools/wikidata_seed.py ({category})",
            "retrieved": retrieved,
            "words": words,
        })
    return {**doc, "lists": lists}


def refresh(category: str, exclude: dict[str, set[str]], first: bool, endpoint: str | None) -> None:
    spec = CATEGORIES_SPEC[category]
    url = ENDPOINTS[endpoint or spec.endpoint]
    path = CATEGORIES / f"{category}.json"
    doc = json.loads(path.read_text(encoding="utf-8"))
    rows: list[tuple[str, int]] = []
    for i, query in enumerate(spec.queries):
        if not (first and i == 0):
            time.sleep(PAUSE)
        rows += fetch(query, url)
    taken = [w for lst in doc["lists"] if lst["source"] != SOURCE for w in lst["words"]]
    words = select(rows, taken, exclude.get(category, set()), spec.max_words)
    doc = merge(doc, words, category, dt.date.today().isoformat(), url)
    path.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(f"{category}: {len({label for label, _ in rows})} labels, {len(words)} words in the Wikidata list")


def main(argv: list[str]) -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("categories", nargs="*", help="default: every category with queries")
    parser.add_argument("--endpoint", choices=sorted(ENDPOINTS), help="run every query on this endpoint")
    args = parser.parse_args(argv)
    categories = args.categories or list(CATEGORIES_SPEC)
    for category in categories:
        if category not in CATEGORIES_SPEC:
            parser.error(f"no queries for {category} (have: {', '.join(CATEGORIES_SPEC)})")
    exclude = load_exclude()
    for i, category in enumerate(categories):
        refresh(category, exclude, first=i == 0, endpoint=args.endpoint)


if __name__ == "__main__":
    import sys

    main(sys.argv[1:])
