#!/usr/bin/env python3
"""Check the word lists in data/categories/*.json (run by `make check`).

    python data/tools/check_data.py              # check; exit 1 on any problem
    python data/tools/check_data.py --fix        # also sort lists and drop duplicates, then check
    python data/tools/check_data.py --coverage   # also print words per starting letter

A category file holds an id (its file name), a Hebrew name, a kind (regular or creative) and one
or more lists. Each list names its source and license and holds words that are already clean
(see words.py), sorted, and unique within the whole category. Words from the first list win
when --fix drops duplicates, so put the authoritative source first.

A category may also name categories whose words it refuses (refuses: a plant is no food, ADR 0194)
and one that holds every one of its words (within: a dessert is a food too).

No starting letter of a category may hold more words than the validator's typo search reads
(VALIDATOR_FUZZY_CANDIDATES, its default read from the validator's config): past that, a typo of
a word late in the alphabet would be reported unknown.

data/voted-words-refused.json holds the words players voted in that a person turned down (ADR 0195):
clean, sorted, and never on the category's list too.
"""

from __future__ import annotations

import json
import re
import sys
from collections import Counter
from pathlib import Path

from words import LETTERS, LICENSES, Listed, clean

ROOT = Path(__file__).resolve().parents[2]
CATEGORIES = ROOT / "data" / "categories"
# Words players voted in and a person turned down, per category: never proposed again (ADR 0195)
REFUSED = ROOT / "data" / "voted-words-refused.json"
KINDS = {"regular", "creative"}
TOP_KEYS = {"id", "name", "kind", "lists"}
OPTIONAL_TOP_KEYS = {"refuses", "within"}  # category ids: a list of them, and one
LIST_KEYS = {"source", "license", "words"}
OPTIONAL_LIST_KEYS = {"url", "query", "retrieved"}
THIN = 3  # fewer words than this for a letter: the game skips that letter for the category

# The validator's typo search (apps/validator/internal/validate) reads at most this many entries of
# one category and first letter, alphabetically; rarebit-cli mirrors the cut. The default in the
# validator's config is the one source of the number.
VALIDATOR_CONFIG = ROOT / "apps" / "validator" / "internal" / "config" / "config.go"
FUZZY_DEFAULT = re.compile(r'intIn\(getenv, "VALIDATOR_FUZZY_CANDIDATES", (\d+), ')

# The validator files a word under the first letter of its normalized key (content.Keys, through
# native/hebrew-normalize). A clean word (words.clean) starts with a Hebrew letter, and
# normalizing never drops a letter: it only reads a final form as the regular one. So for a clean
# word, its first character with finals mapped is exactly the validator's letter. A word that
# isn't clean is already an error here, and the files don't pass at all.
REGULAR_FORM = str.maketrans("ךםןףץ", "כמנפצ")


def fix(doc: dict) -> None:
    seen: set[str] = set()
    for lst in doc.get("lists", []):
        words = []
        for word in sorted(set(lst.get("words", []))):
            if word not in seen:
                seen.add(word)
                words.append(word)
        lst["words"] = words


def check(path: Path, doc: dict) -> list[str]:
    errors = []
    where = path.relative_to(ROOT).as_posix()
    if set(doc) - OPTIONAL_TOP_KEYS != TOP_KEYS:
        errors.append(f"{where}: keys must be {sorted(TOP_KEYS)}, with {sorted(OPTIONAL_TOP_KEYS)} optional, got {sorted(doc)}")
        return errors
    if doc["id"] != path.stem:
        errors.append(f"{where}: id {doc['id']!r} must match the file name")
    if doc["kind"] not in KINDS:
        errors.append(f"{where}: kind must be one of {sorted(KINDS)}")
    if clean(doc["name"]) != doc["name"]:
        errors.append(f"{where}: name {doc['name']!r} isn't a clean Hebrew word")
    if not doc["lists"]:
        errors.append(f"{where}: no lists")
    seen: dict[str, str] = {}
    for i, lst in enumerate(doc["lists"]):
        label = f"{where} list {i} ({lst.get('source', '?')})"
        missing = LIST_KEYS - set(lst)
        extra = set(lst) - LIST_KEYS - OPTIONAL_LIST_KEYS
        if missing or extra:
            errors.append(f"{label}: missing {sorted(missing)}, unknown {sorted(extra)}")
            continue
        for key in sorted(OPTIONAL_LIST_KEYS & set(lst)):
            if not isinstance(lst[key], str):
                errors.append(f"{label}: {key} must be a string")
        if lst["license"] not in LICENSES:
            errors.append(f"{label}: license {lst['license']!r} isn't one of {sorted(LICENSES)}")
        words = lst["words"]
        if not words:
            errors.append(f"{label}: empty")
        if words != sorted(words):
            errors.append(f"{label}: not sorted (run with --fix)")
        for word in words:
            if clean(word) != word:
                errors.append(f"{label}: {word!r} isn't clean (allowed: Hebrew letters, space, - ' \" ׳ ״)")
            if word in seen:
                errors.append(f"{label}: {word!r} is already in {seen[word]} (run with --fix)")
            seen[word] = lst["source"]
    return errors


def words_of(doc: dict) -> set[str]:
    return {w for lst in doc.get("lists", []) if isinstance(lst, dict) for w in lst.get("words", []) if isinstance(w, str)}


def check_references(docs: dict[str, dict]) -> list[str]:
    """The optional keys that name other categories: refuses (a list of ids) and within (one id).

    The validator refuses a word of a category in refuses, and an id that isn't a category would
    refuse nothing, silently. A word missing from the category in within would be right in the
    narrow category and unknown in the wide one.
    """
    errors = []
    for stem, doc in docs.items():
        where = f"data/categories/{stem}.json"
        if "refuses" in doc:
            refuses = doc["refuses"]
            if not isinstance(refuses, list) or not refuses or not all(isinstance(r, str) for r in refuses):
                errors.append(f"{where}: refuses must be a list of category ids, one at least")
            else:
                if len(set(refuses)) != len(refuses):
                    errors.append(f"{where}: refuses names a category twice")
                for other in refuses:
                    if other == stem:
                        errors.append(f"{where}: refuses names itself")
                    elif other not in docs:
                        errors.append(f"{where}: refuses {other!r}, which isn't a category")
        if "within" in doc:
            holder = doc["within"]
            if not isinstance(holder, str):
                errors.append(f"{where}: within must be a category id")
            elif holder == stem:
                errors.append(f"{where}: within names itself")
            elif holder not in docs:
                errors.append(f"{where}: within {holder!r}, which isn't a category")
            else:
                errors += [
                    f"{where}: {word!r} isn't in data/categories/{holder}.json, which holds every word of {stem}"
                    for word in sorted(words_of(doc) - words_of(docs[holder]))
                ]
    return errors


def fuzzy_candidate_limit(config: Path = VALIDATOR_CONFIG) -> int:
    """The default of VALIDATOR_FUZZY_CANDIDATES in the validator's config; ValueError if unreadable."""
    try:
        found = FUZZY_DEFAULT.findall(config.read_text(encoding="utf-8"))
    except OSError as error:
        raise ValueError(f"can't read {config}: {error}") from error
    if len(found) != 1 or int(found[0]) < 1:
        raise ValueError(
            f"can't find the default of VALIDATOR_FUZZY_CANDIDATES in {config} "
            '(one intIn(getenv, "VALIDATOR_FUZZY_CANDIDATES", <n>, ...) call): '
            "update FUZZY_DEFAULT in data/tools/check_data.py to match it"
        )
    return int(found[0])


def first_letter(word: str) -> str:
    """The round letter the validator files a clean word under (see REGULAR_FORM)."""
    return word[:1].translate(REGULAR_FORM)


def check_letter_groups(path: Path, doc: dict, limit: int) -> list[str]:
    """Words per first letter must fit in the validator's typo search (VALIDATOR_FUZZY_CANDIDATES).

    The search reads at most limit entries of the category and the answer's first letter, those
    within one or two letters of its length, alphabetically. A letter with at most limit words can
    never be cut, whatever the length; one with more can, and a typo of a word after the cut would
    be reported unknown, silently. Every word counts, duplicates included: the validator stores a
    row per word, and a duplicate is an error of its own.
    """
    where = path.relative_to(ROOT).as_posix()
    lists = [lst for lst in doc.get("lists", []) if isinstance(lst, dict)]  # check() reports the rest
    counts = Counter(first_letter(w) for lst in lists for w in lst.get("words", []) if isinstance(w, str))
    return [
        f"{where}: {n} words start with {letter}, more than the {limit} the validator's typo search "
        f"reads (VALIDATOR_FUZZY_CANDIDATES): a typo of a word past the first {limit} would be "
        "reported unknown. Split the category into narrower ones, or raise the default in "
        "apps/validator/internal/config/config.go (a validator deploy; rarebit-cli's kFuzzyCandidates "
        "mirrors it)"
        for letter, n in sorted(counts.items())
        if n > limit
    ]


def check_refused(docs: dict[str, dict], path: Path = REFUSED) -> list[str]:
    """The refused words: {category: [words]}, clean, sorted, each once, and none of them on the category's list."""
    where = f"data/{path.name}"
    try:
        refused = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return [f"{where}: can't be read ({error}): with no refused word it holds {{}}"]
    if not isinstance(refused, dict):
        return [f"{where}: must be an object, category id to words"]
    errors = []
    for category, words in refused.items():
        if category not in docs:
            errors.append(f"{where}: {category!r} isn't a category")
            continue
        if not isinstance(words, list) or not words or not all(isinstance(w, str) for w in words):
            errors.append(f"{where}: {category} must be a list of words, one at least")
            continue
        if words != sorted(set(words)):
            errors.append(f"{where}: {category} isn't sorted, or has a word twice")
        errors += [f"{where}: {word!r} isn't clean (see words.py)" for word in words if clean(word) != word]
        lists = [lst for lst in docs[category].get("lists", []) if isinstance(lst, dict)]  # check() reports the rest
        listed = Listed(w for lst in lists for w in lst.get("words", []) if isinstance(w, str))
        errors += [
            f"{where}: {word!r} is refused, and data/categories/{category}.json has {same!r}, the same word: take it out of one"
            for word in words
            if (same := listed.find(word)) is not None
        ]
    return errors


def coverage(docs: dict[str, dict]) -> None:
    print("words per starting letter (" + f"< {THIN}: the game skips the letter)")
    print("category    total  " + " ".join(LETTERS))
    for category, doc in docs.items():
        words = [w for lst in doc["lists"] for w in lst["words"]]
        counts = [sum(1 for w in words if w[0] == letter) for letter in LETTERS]
        thin = [letter for letter, n in zip(LETTERS, counts) if n < THIN]
        cells = " ".join(f"{min(n, 999):>3}" for n in counts)
        print(f"{category:<11} {len(words):>5}  {cells}")
        if thin:
            print(f"{'':<11}  thin: {' '.join(thin)}")


def main(argv: list[str]) -> int:
    paths = sorted(CATEGORIES.glob("*.json"))
    if not paths:
        print("no category files in data/categories/", file=sys.stderr)
        return 1
    try:
        limit = fuzzy_candidate_limit()
    except ValueError as error:
        print(error, file=sys.stderr)
        return 1
    docs: dict[str, dict] = {}
    errors: list[str] = []
    for path in paths:
        try:
            doc = json.loads(path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as error:
            errors.append(f"{path.relative_to(ROOT).as_posix()}: invalid JSON: {error}")
            continue
        if "--fix" in argv:
            fix(doc)
            path.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
        errors += check(path, doc)
        errors += check_letter_groups(path, doc, limit)
        docs[path.stem] = doc
    errors += check_references(docs)
    errors += check_refused(docs)
    for error in errors:
        print(error, file=sys.stderr)
    if "--coverage" in argv:
        coverage(docs)
    if errors:
        print(f"{len(errors)} problem(s) in data/categories/", file=sys.stderr)
        return 1
    total = sum(len(lst["words"]) for doc in docs.values() for lst in doc["lists"])
    print(f"data/categories: {len(docs)} categories, {total} words, all valid")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
