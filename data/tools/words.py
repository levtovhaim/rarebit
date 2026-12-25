"""Shared rules for words in data/categories/*.json (used by check_data.py and any import script)."""

from __future__ import annotations

import re
from typing import Iterable

# The 22 letters a round can use. Final forms (ך ם ן ף ץ) never start a word.
LETTERS = "אבגדהוזחטיכלמנסעפצקרשת"

# Licenses a word list may carry. Adding one is a decision for review, not a typo fix.
LICENSES = {"CC0-1.0", "MIT"}

NIQQUD = re.compile("[\u0591-\u05bd\u05bf-\u05c7]")  # points and cantillation; U+05BE maqaf is kept
QUALIFIER = re.compile(r"\s*[(\[].*?[)\]]\s*")
ALLOWED = re.compile("^[\u05d0-\u05ea][\u05d0-\u05ea \\-'\"\u05f3\u05f4]*$")
MAX_LETTERS = 30
FINALS = str.maketrans("ךםןףץ", "כמנפצ")


def letters_in(word: str) -> int:
    return sum(1 for c in word if "\u05d0" <= c <= "\u05ea")


def key(word: str) -> str:
    """What the validator compares a clean word by: its letters alone, finals as regular ones."""
    return "".join(c for c in word.translate(FINALS) if "\u05d0" <= c <= "\u05ea")


def spelling_key(word: str) -> str:
    """hebrew-normalize's spelling key: the key with vav and yod between its first and last letter dropped, and a
    doubled vav or yod at either end collapsed."""
    letters = key(word)
    if len(letters) < 3:
        return letters
    for double in ("וו", "יי"):
        if letters.startswith(double):
            letters = letters[1:]
        if letters.endswith(double):
            letters = letters[:-1]
    return letters[0] + "".join(c for c in letters[1:-1] if c not in "וי") + letters[-1]


class Listed:
    """Words, found as the validator finds a category's: by the key, or by the spelling key."""

    def __init__(self, words: Iterable[str] = ()):
        self.keys: dict[str, str] = {}
        self.spellings: dict[str, str] = {}
        for word in words:
            self.add(word)

    def add(self, word: str) -> None:
        self.keys[key(word)] = word
        if len(key(word)) >= 3:
            self.spellings[spelling_key(word)] = word

    def find(self, word: str) -> str | None:
        """The word here that's the same one, however it's written; None without one."""
        return self.keys.get(key(word)) or (self.spellings.get(spelling_key(word)) if len(key(word)) >= 3 else None)

    def __contains__(self, word: str) -> bool:
        return self.find(word) is not None


def clean(label: str) -> str | None:
    """The form a word is stored in, or None if it can't be an answer.

    Hebrew letters, single spaces, hyphens, and geresh/gershayim (as ' " ׳ ״) only; niqqud and
    parenthesized qualifiers removed; maqaf written as a hyphen; 2 to 30 letters.
    """
    word = QUALIFIER.sub(" ", label)
    word = NIQQUD.sub("", word).replace("\u05be", "-")
    word = " ".join(word.split()).strip(" -")
    if not ALLOWED.match(word):
        return None
    if not 2 <= letters_in(word) <= MAX_LETTERS:
        return None
    return word
