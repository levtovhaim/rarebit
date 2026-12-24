"""Add the words players voted in to the word lists (ADR 0195), for ci/propose-voted-words.sh.

    python data/tools/voted_words.py <voted.json> --filter <the game's built filter.js> --body <file> [--branch <dir>]

<voted.json> is what the validator publishes at /voted-words.json: {"words": {category: {word: games}}}. It comes from
the internet, so anything that isn't exactly that ends the run. <dir> holds the data/ files of the open proposal's
branch: the words that are on it stay, as a reviewer may have rewritten them.

It changes the files in data/ in place. A new word goes on the list "Voted in by players" of its category's file,
unless:

  - the category has it already, by the validator's keys: spaces, final letters and the spelling of vav and yod don't
    make another word;
  - a person turned it down (data/voted-words-refused.json, here or on the branch);
  - it's a word of a category this one refuses (refuses: a raw plant is no food, ADR 0194);
  - the game's own filter blocks it.

A category that is within another (a dessert is a food) puts its words in that one too.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path
from typing import Callable

import check_data
from wikidata_seed import SOURCE as WIKIDATA
from wikidata_seed import spelling_key
from words import clean, key

SOURCE = "Voted in by players"
# Categories of real people: the validator publishes none of their words
PEOPLE = {"famous", "historical-figure"}
# What ingest keeps of an answer (apps/ingest/event.go) and migration 0006 lets in, with the view's cap
TYPED = re.compile("[א-ת]+(?:['׳][א-ת]+)*['׳]?(?:[ -][א-ת]+(?:['׳][א-ת]+)*['׳]?)*")
MIN_TYPED, MAX_TYPED, MAX_WORDS = 2, 30, 500
MAX_ROWS = 600  # of the pull request's table: GitHub takes 65,536 characters

Voted = dict[str, dict[str, int]]  # category → word → games
Words = dict[str, list[str]]  # category → words

FILTER = """
const { isBlocked } = await import(process.argv[1]);
let text = "";
for await (const chunk of process.stdin.setEncoding("utf8")) text += chunk;
console.log(JSON.stringify(JSON.parse(text).map((word) => isBlocked(word, "answer"))));
"""


def read_voted(text: str, categories: set[str]) -> Voted:
    """The voted words, or ValueError for anything that isn't exactly what the validator serves."""
    try:
        doc = json.loads(text)
    except (ValueError, RecursionError) as error:
        raise ValueError(f"the server's answer isn't JSON: {error}") from None
    if not isinstance(doc, dict) or set(doc) != {"words"} or not isinstance(doc["words"], dict):
        raise ValueError('the server\'s answer isn\'t {"words": {category: {word: games}}}')
    voted: Voted = {}
    for category, words in doc["words"].items():
        if category not in categories - PEOPLE:
            raise ValueError(f"{category!r} isn't a category with voted words")
        if not isinstance(words, dict):
            raise ValueError(f"{category}'s words aren't an object")
        voted[category] = {}
        for word, games in words.items():
            if not TYPED.fullmatch(word) or not MIN_TYPED <= len(word) <= MAX_TYPED:
                raise ValueError(f"{ascii(word)} in {category} isn't an answer")
            if type(games) is not int or not 2 <= games <= 1_000_000_000:
                raise ValueError(f"{ascii(word)} in {category} has {games!r} games")
            voted[category][word.replace("׳", "'")] = games
    if sum(map(len, voted.values())) > MAX_WORDS:
        raise ValueError(f"more than {MAX_WORDS} words")
    return voted


def voted_list(doc: dict) -> dict | None:
    return next((lst for lst in doc["lists"] if lst["source"] == SOURCE), None)


class Listed:
    """A category's words, found as the validator finds them: by the key, or by the spelling key."""

    def __init__(self, words: list[str]):
        self.keys: dict[str, str] = {}
        self.spellings: set[str] = set()
        for word in words:
            self.add(word)

    def add(self, word: str) -> None:
        self.keys[key(word)] = word
        if len(key(word)) >= 3:
            self.spellings.add(spelling_key(word))

    def __contains__(self, word: str) -> bool:
        return key(word) in self.keys or (len(key(word)) >= 3 and spelling_key(word) in self.spellings)


class Proposal:
    """The word lists of main (docs, by category) with the voted words added to them."""

    def __init__(self, docs: dict[str, dict], refused: Words, blocked: Callable[[str], bool]):
        self.docs, self.blocked = docs, blocked
        self.listed = {c: Listed([w for lst in doc["lists"] for w in lst["words"]]) for c, doc in docs.items()}
        self.refused = {c: {key(w) for w in words} for c, words in refused.items()}
        self.added: Words = {}
        self.dropped: Counter[str] = Counter()

    def why_not(self, category: str, word: str) -> str | None:
        """Why a word can't go on a category's list; None when it can."""
        if key(word) in self.refused.get(category, ()):
            return "turned down before"
        if any(word in self.listed[other] for other in self.docs[category].get("refuses", [])):
            return "a word its category refuses"
        return None

    def add(self, category: str, word: str) -> None:
        """Adds a word unless there's a reason not to, which it counts."""
        holder = self.docs[category].get("within")
        if clean(word) != word:
            why = "not a word"
        elif word in self.listed[category]:
            why = "listed already"
        elif self.blocked(word):
            why = "blocked by the game's filter"
        else:
            why = self.why_not(category, word) or (self.why_not(holder, word) if holder else None)
        if why:
            self.dropped[why] += 1
            return
        if holder:
            # The holder has every word of this category as it's written there (check_data.py)
            word = self.listed[holder].keys.get(key(word), word)
            if key(word) not in self.listed[holder].keys:
                self.put(holder, word)
        self.put(category, word)

    def put(self, category: str, word: str) -> None:
        self.listed[category].add(word)
        self.added.setdefault(category, []).append(word)

    def changed(self) -> dict[str, dict]:
        """The categories that got words, with their new lists."""
        docs = {}
        for category, words in self.added.items():
            doc = json.loads(json.dumps(self.docs[category]))
            lst = voted_list(doc)
            if lst is None:
                lst = {"source": SOURCE, "license": "MIT", "words": []}
                # Open data comes last: a word that's in both lists is ours (check_data.py --fix)
                at = next((i for i, other in enumerate(doc["lists"]) if other["source"] == WIKIDATA), len(doc["lists"]))
                doc["lists"].insert(at, lst)
            lst["words"] = sorted(lst["words"] + words)
            docs[category] = doc
        return docs


def propose(docs: dict[str, dict], refused: Words, voted: Voted, branch: Words, blocked: Callable[[str], bool]) -> Proposal:
    """branch is the words on the open proposal's lists. They go first, so a word its reviewer rewrote stays that
    way; then the voted ones, the most games first. A category others refuse goes first (a new plant is no food), and
    one within another before that one: its words are added to both, under one spelling."""
    proposal = Proposal(docs, refused, blocked)
    order = sorted(docs, key=lambda c: ("refuses" in docs[c], "within" not in docs[c], c))
    for category in order:
        for word in branch.get(category, []):
            proposal.add(category, word)
    proposal.dropped.clear()  # words that reached main since, or were turned down there: nothing to say
    for category in order:
        for word, _ in sorted(voted.get(category, {}).items(), key=lambda item: (-item[1], item[0])):
            proposal.add(category, word)
    return proposal


def games_of(word: str, category: str, docs: dict[str, dict], voted: Voted) -> str:
    """In how many games a proposed word was accepted; a dash for one a reviewer wrote."""
    sources = [category, *(c for c, doc in docs.items() if doc.get("within") == category)]
    for source in sources:
        for typed, games in voted.get(source, {}).items():
            if key(typed) == key(word):
                return str(games)
    return "–"


def body(proposal: Proposal, voted: Voted) -> str:
    rows = [
        f"| `{category}` | {word} | {games_of(word, category, proposal.docs, voted)} |"
        for category, words in sorted(proposal.added.items())
        for word in sorted(words)
    ]
    more = [f"\nand {len(rows) - MAX_ROWS} more, in the changed files."] if len(rows) > MAX_ROWS else []
    table = ["| Category | Word | Games |", "|---|---|---|", *rows[:MAX_ROWS], *more]
    if not rows:
        table = ["No word is left to add: every one was turned down."]
    return "\n".join([
        "Words that weren't on their category's list, and that players accepted by vote in two separate games or more "
        "(ADR 0195). The workflow `voted-words.yml` opened this and keeps it up to date. It's merged by hand only: "
        "one person can decide a vote, so **read every word**. A word that's merged is on the public list, as the "
        "players typed it.",
        "",
        *table,
        "",
        "- **To turn a word down:** on this branch, take it off the list `Voted in by players` in its "
        "`data/categories/<category>.json`, and add it to its category in `data/voted-words-refused.json`. Without "
        "the second step it's proposed again. Closing this pull request turns nothing down.",
        "- **To correct how a word is written:** change it on that list. If the game takes the two for different "
        "words, turn the wrong one down too.",
        "- A dessert is a food: a word of a category that's within another is on both lists, so change it on both.",
    ]) + "\n"


def filter_with(module: str, words: list[str]) -> Callable[[str], bool]:
    """The game's own filter (apps/game/src/filter), built, on all of the words at once."""
    run = subprocess.run(
        ["node", "--input-type=module", "-e", FILTER, Path(module).resolve().as_uri()],
        input=json.dumps(words), capture_output=True, text=True, encoding="utf-8", check=False,
    )
    if run.returncode != 0:
        raise ValueError(f"the game's filter didn't run: {run.stderr.strip()[-500:]}")
    answers = json.loads(run.stdout)
    if not isinstance(answers, list) or len(answers) != len(words) or not all(type(a) is bool for a in answers):
        raise ValueError("the game's filter didn't answer for every word")
    blocked = {word for word, answer in zip(words, answers) if answer}
    return blocked.__contains__


def read(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except ValueError as error:
        raise ValueError(f"{path.name} isn't JSON: {error}") from None


def read_docs(folder: Path) -> dict[str, dict]:
    return {path.stem: read(path) for path in sorted(folder.glob("*.json"))}


def read_refused(path: Path) -> Words:
    return read(path) if path.exists() else {}


def write(path: Path, doc: object) -> None:
    path.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Add the words players voted in to data/")
    parser.add_argument("voted", type=Path)
    parser.add_argument("--filter", required=True)
    parser.add_argument("--body", type=Path, required=True)
    parser.add_argument("--branch", type=Path)
    args = parser.parse_args(argv)

    docs = read_docs(check_data.CATEGORIES)
    refused = read_refused(check_data.REFUSED)
    branch: Words = {}
    try:
        voted = read_voted(args.voted.read_text(encoding="utf-8"), set(docs))
        if args.branch:
            theirs = read_docs(args.branch / "data" / "categories")
            branch = {c: lst["words"] for c, doc in theirs.items() if c in docs and (lst := voted_list(doc))}
            for category, words in read_refused(args.branch / "data" / check_data.REFUSED.name).items():
                refused[category] = sorted({*refused.get(category, []), *words})
        blocked = filter_with(args.filter, sorted({w for c in (voted, branch) for words in c.values() for w in words}))
    except ValueError as error:
        print(f"voted_words.py: {error}", file=sys.stderr)
        return 1

    proposal = propose(docs, refused, voted, branch, blocked)
    for category, doc in proposal.changed().items():
        write(check_data.CATEGORIES / f"{category}.json", doc)
    if refused != read_refused(check_data.REFUSED):
        write(check_data.REFUSED, dict(sorted(refused.items())))
    args.body.write_text(body(proposal, voted), encoding="utf-8", newline="\n")
    print(
        f"voted words: {sum(map(len, voted.values()))} published, {sum(map(len, proposal.added.values()))} to add"
        + "".join(f", {n} {why}" for why, n in sorted(proposal.dropped.items()))
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
