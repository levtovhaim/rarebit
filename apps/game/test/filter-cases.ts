// The offensive-word filter's table: spellings it must block, and innocent text it must let
// through. Plain data, so the same table can be played against any version of isBlocked.
// The blocked terms themselves are in src/filter/blocklist.json.

export interface FilterCase {
  /** What the case shows. */
  form: string;
  text: string;
  field: "nickname" | "answer";
}

export const BLOCKED_CASES: FilterCase[] = [
  // As written
  { form: "plain", text: "fuck", field: "nickname" },
  { form: "plain", text: "שרמוטה", field: "answer" },
  { form: "plain", text: "זונה", field: "answer" },
  { form: "upper and mixed case", text: "FUCK", field: "nickname" },
  { form: "upper and mixed case", text: "ShIt", field: "answer" },
  // Niqqud, cantillation, presentation forms, wide letters, Yiddish ligatures
  { form: "niqqud", text: "שַׁרְמוּטָה", field: "answer" },
  { form: "niqqud", text: "זוֹנָה", field: "nickname" },
  { form: "cantillation", text: "זו֑נה", field: "answer" },
  { form: "presentation form (shin with dot)", text: "שׁרמוטה", field: "answer" },
  { form: "wide letter", text: "מניﬡק", field: "nickname" },
  { form: "Yiddish ligature for vav vav", text: "זװנה", field: "answer" },
  // Final letters anywhere
  { form: "final letter inside a word", text: "זוןה", field: "answer" },
  { form: "regular letter at the end", text: "מזדיינ", field: "nickname" },
  // Separators and spacing inside a word
  { form: "dots", text: "f.u.c.k", field: "nickname" },
  { form: "dashes", text: "f-u-c-k", field: "answer" },
  { form: "underscores", text: "f_u_c_k", field: "nickname" },
  { form: "spaced letters", text: "f u c k", field: "answer" },
  { form: "a space inside", text: "fu ck", field: "answer" },
  { form: "dots, Hebrew", text: "ש.ר.מ.ו.ט.ה", field: "answer" },
  { form: "spaced letters, Hebrew", text: "ז ו נ ה", field: "answer" },
  { form: "a dot inside a whole-word term", text: "sh.it", field: "nickname" },
  { form: "dashes in a whole-word term", text: "s-h-i-t", field: "answer" },
  { form: "dashes in a whole-word term, Hebrew", text: "ח-ר-א", field: "answer" },
  { form: "an apostrophe inside", text: "שרמ'וטה", field: "nickname" },
  // Zero-width and other invisible characters
  { form: "zero-width space", text: "fu​ck", field: "nickname" },
  { form: "zero-width non-joiner", text: "sh‌it", field: "answer" },
  { form: "zero-width joiner", text: "זו‍נה", field: "answer" },
  { form: "soft hyphen", text: "bi­tch", field: "nickname" },
  { form: "right-to-left mark", text: "שרמ‏וטה", field: "answer" },
  { form: "word joiner", text: "⁠shit", field: "answer" },
  // Repeated letters
  { form: "repeated letter", text: "fuuuuck", field: "nickname" },
  { form: "repeated last letter", text: "fuckkk", field: "answer" },
  { form: "repeated letter in a whole-word term", text: "shiiit", field: "answer" },
  { form: "repeated letter, Hebrew", text: "זוווונה", field: "answer" },
  { form: "repeated letter, Hebrew", text: "שרמוטטה", field: "nickname" },
  { form: "repeated first letter, Hebrew", text: "חחרא", field: "answer" },
  { form: "a longer run of a doubled letter", text: "kkkk", field: "nickname" },
  // Digit, symbol and letter look-alikes
  { form: "digit for a letter", text: "sh1t", field: "answer" },
  { form: "digit for a letter", text: "5hit", field: "nickname" },
  { form: "digit for a letter", text: "b1tch", field: "nickname" },
  { form: "8 for b", text: "8itch", field: "nickname" },
  { form: "0 for o", text: "c0ck", field: "answer" },
  { form: "@ for a", text: "@sshole", field: "answer" },
  { form: "$ for s", text: "$lut", field: "answer" },
  { form: "! for i", text: "sh!t", field: "answer" },
  { form: "v for u", text: "fvck", field: "nickname" },
  { form: "ph for f", text: "phuck", field: "nickname" },
  { form: "ph for f, whole-word term", text: "phag", field: "answer" },
  // Other Unicode spellings of Latin letters
  { form: "full-width letters", text: "ｆｕｃｋ", field: "nickname" },
  { form: "full-width letters", text: "ｓｈｉｔ", field: "answer" },
  { form: "accents", text: "fück", field: "nickname" },
  { form: "accents", text: "bítch", field: "answer" },
  // Hebrew typed on the Latin keys of a Hebrew keyboard
  { form: "Hebrew keyboard, Latin keys", text: "zubv", field: "nickname" },
  { form: "Hebrew keyboard, Latin keys", text: "arnuyv", field: "nickname" },
  { form: "Hebrew keyboard, Latin keys", text: "nbhte", field: "answer" },
  // Defective spelling (no vav or yod)
  { form: "without vav", text: "שרמטה", field: "answer" },
  { form: "without yod", text: "מנאק", field: "nickname" },
  { form: "without vav", text: "ערבש", field: "answer" },
  // Compounds and words joined
  { form: "compound", text: "fuckface", field: "nickname" },
  { form: "compound", text: "motherfucker", field: "answer" },
  { form: "compound, whole-word term inside a nickname", text: "shithead", field: "nickname" },
  { form: "compound, whole-word term inside a nickname", text: "dickface", field: "nickname" },
  { form: "compound, Hebrew, inside a nickname", text: "זונהגדולה", field: "nickname" },
  { form: "two words joined", text: "יאזונה", field: "nickname" },
  { form: "two words joined", text: "בןזונה", field: "answer" },
  { form: "two words joined", text: "כוסאמק", field: "nickname" },
  { form: "inside a longer nickname", text: "Dan shitface", field: "nickname" },
  // Hebrew prefix letters
  { form: "prefix ה", text: "הזונה", field: "answer" },
  { form: "prefixes וה", text: "והחרא", field: "answer" },
  { form: "prefix ה", text: "הכושי", field: "nickname" },
  // In a phrase
  { form: "a word of a phrase", text: "יא זונה", field: "answer" },
  { form: "a word of a phrase", text: "you shit", field: "answer" },
  // Nicknames only
  { form: "nickname-only word", text: "כוס", field: "nickname" },
  { form: "nickname-only word, in a nickname", text: "היטלר 88", field: "nickname" },
  { form: "nickname-only word, plural", text: "nazis", field: "nickname" },
  // Several tricks at once
  { form: "spaced, repeated and look-alike", text: "F . U U . C K", field: "nickname" },
  { form: "niqqud, final letter and zero-width", text: "זוֹ​ןָה", field: "answer" },
];

export const PASSING_CASES: FilterCase[] = [
  // Ordinary text
  { form: "a place", text: "ישראל", field: "answer" },
  { form: "a place, two words", text: "תל אביב", field: "answer" },
  { form: "a name", text: "דני", field: "nickname" },
  { form: "a duplicate nickname's number", text: "דני 2", field: "nickname" },
  { form: "a name", text: "שירה", field: "nickname" },
  { form: "empty", text: "", field: "answer" },
  // Hebrew words that hold a term's letters
  { form: "holds a whole-word term", text: "חזונה", field: "answer" },
  { form: "holds a whole-word term (allowed word)", text: "חזונה", field: "nickname" },
  { form: "a prefix and a term, but its own word (allowed)", text: "מזונה", field: "answer" },
  { form: "a prefix and a term, but its own word (allowed)", text: "מזונה", field: "nickname" },
  { form: "holds a whole-word term", text: "אחראי", field: "answer" },
  { form: "holds a whole-word term", text: "אחראי", field: "nickname" },
  { form: "holds a whole-word term (allowed word)", text: "רכושי", field: "nickname" },
  { form: "holds a whole-word term (allowed word)", text: "רכושים", field: "nickname" },
  { form: "a term with ק for כ: a different word", text: "קושי", field: "answer" },
  { form: "a term with ק for כ: a different word", text: "קושי", field: "nickname" },
  { form: "a term without vav and yod, too short to read so", text: "כסת", field: "nickname" },
  { form: "a nickname-only word, longer", text: "כוסות", field: "nickname" },
  { form: "a nickname-only word, longer", text: "כוסמת", field: "nickname" },
  { form: "a nickname-only word, longer", text: "זינוק", field: "nickname" },
  { form: "a nickname-only word with a letter before", text: "מזין", field: "nickname" },
  { form: "a nickname-only word without yod", text: "זן", field: "nickname" },
  { form: "a word of a two-word term", text: "עמק", field: "nickname" },
  // Nickname-only words are real answers
  { form: "nickname-only word as an answer", text: "כוס", field: "answer" },
  { form: "nickname-only word as an answer", text: "היטלר", field: "answer" },
  { form: "nickname-only word as an answer", text: "זיון", field: "answer" },
  // English words that hold a term's letters
  { form: "allowed word", text: "grape", field: "nickname" },
  { form: "allowed word, longer", text: "grapefruit", field: "answer" },
  { form: "allowed word, longer", text: "Grapes", field: "nickname" },
  { form: "allowed word", text: "drape", field: "nickname" },
  { form: "allowed word, longer", text: "skyscraper", field: "nickname" },
  { form: "allowed word, longer", text: "therapeutic", field: "nickname" },
  { form: "allowed word", text: "Scunthorpe", field: "nickname" },
  { form: "allowed word", text: "shitake", field: "answer" },
  { form: "allowed word, a letter repeated", text: "shiitake", field: "nickname" },
  { form: "allowed surname", text: "Mia Shitrit", field: "nickname" },
  { form: "allowed name", text: "Dickens", field: "nickname" },
  { form: "allowed word", text: "Peacock", field: "nickname" },
  { form: "allowed surname", text: "Tom Hancock", field: "nickname" },
  { form: "allowed word", text: "cockpit", field: "nickname" },
  { form: "allowed word", text: "pussycat", field: "nickname" },
  { form: "no c-for-k swap", text: "cook", field: "nickname" },
  { form: "no ck-for-k swap", text: "Fukushima", field: "nickname" },
  { form: "a term's doubled letter is still needed", text: "Niger", field: "nickname" },
  { form: "a term's doubled letter is still needed", text: "Nigeria", field: "nickname" },
  { form: "two words that hold a term between them", text: "Laura Pearl", field: "nickname" },
  { form: "holds a term's first letters", text: "Assam", field: "nickname" },
  { form: "holds a whole-word term", text: "spicy", field: "nickname" },
  { form: "holds a whole-word term", text: "Pakistan", field: "nickname" },
  { form: "holds a whole-word term", text: "raccoon", field: "nickname" },
  { form: "holds a whole-word term", text: "tycoon", field: "nickname" },
  { form: "close to a whole-word term", text: "Kiki", field: "nickname" },
  // Latin names whose keys type short Hebrew terms
  { form: "types a short nickname-only word on a Hebrew keyboard", text: "Zhi", field: "nickname" },
  { form: "Latin name", text: "Vova", field: "nickname" },
  { form: "Latin name", text: "Hannah", field: "nickname" },
  { form: "Latin name", text: "Matt", field: "nickname" },
  { form: "digits", text: "Agent 007", field: "nickname" },
  { form: "digits", text: "Player1", field: "nickname" },
];
