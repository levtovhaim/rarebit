#!/usr/bin/env bash
# shellcheck disable=SC2016 # part 4's commands are single-quoted on purpose: eval runs them in the folder
# Tests for ci/propose-voted-words.sh and .github/workflows/voted-words.yml (ADR 0195), run by make check (the ci-tests
# hook). Nothing reaches the internet: the words come from a server on this machine, through a curl that only changes
# the address, and gh is a fake over a real git repository, that answers only the calls the script may make. After each
# proposal the real ci/promotion-guard.sh runs on it, as in ci-ok.
#   Part 1: what's proposed: nothing, one word, several categories, a dessert, a plant, a blocked and a refused word.
#   Part 2: the pull request that's open: up to date, a reviewer's edits, main moving on, merged.
#   Part 3: an answer that isn't the voted words, a server that's down, and GitHub failing halfway.
#   Part 4: what the first job hands to the second is checked again.
#   Part 5: the workflow.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
workflow="$root/.github/workflows/voted-words.yml"
tmp="$(mktemp -d)"
server=""
trap '[ -z "$server" ] || kill "$server"; rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }
# is <name> <what it should be> <what it is>
is() { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$3', want '$2'"; fi; }
# has <name> <text> <text that should hold it>
has() { if [[ $3 == *"$2"* ]]; then ok; else bad "$1: no '$2' in: $3"; fi; }

for tool in jq yq node python git curl; do
  command -v "$tool" >/dev/null || { echo "test-propose-voted-words.sh: needs $tool (mise install)" >&2; exit 2; }
done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid REAL_CURL PORT STATE
REAL_CURL="$(command -v curl)"

# --- The fakes
mkdir -p "$tmp/bin" "$tmp/www"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
# The script's own flags, to the server here
args=()
for a in "$@"; do
  a=${a/#https:\/\/game.example/http:\/\/127.0.0.1:$PORT}
  args+=("${a/#=https/=http}")
done
exec "$REAL_CURL" "${args[@]}" --retry 0
EOF
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
# gh api, over the repository $STATE/origin.git and the pull request in $STATE/pull.json
set -euo pipefail
[ "$1" = api ] || { echo "gh: unexpected $*" >&2; exit 1; }
[ "${GH_TOKEN:-}" = the-apps ] || { echo "gh: HTTP 401" >&2; exit 1; }
shift
method=GET path="" jq="" input="" silent=""
while [ $# -gt 0 ]; do
  case $1 in
    -X) method=$2; shift ;;
    --jq) jq=$2; shift ;;
    --input) input="$(cat)"; [ "$method" = GET ] && method=POST; shift ;;
    --silent) silent=1 ;;
    *) path=${1#repos/o/r/} ;;
  esac
  shift
done
printf '%s %s\n' "$method" "$path" >>"$STATE/calls"
[ -f "$STATE/fail" ] && [[ "$method $path" == $(cat "$STATE/fail") ]] && { echo "gh: HTTP 502" >&2; exit 1; }
o="$STATE/origin.git"
say() { if [ -n "$silent" ]; then :; elif [ -n "$jq" ]; then jq -r "$jq"; else cat; fi; }
case "$method $path" in
  "GET git/matching-refs/heads/words/voted")
    # Another branch whose name starts the same way is in the list too
    git -C "$o" for-each-ref --format='{"ref": "%(refname)", "object": {"sha": "%(objectname)"}}' 'refs/heads/words/voted*' | jq -s . | say ;;
  "GET compare/"*)
    range=${path#compare/} base=${path#compare/} head=${path##*...}
    base=${range%%...*}
    from="$(git -C "$o" merge-base "$base" "$head")"
    git -C "$o" diff --raw --no-abbrev --no-renames "$from" "$head" | jq -R 'split("\t") | {filename: .[1], sha: (.[0] | split(" ")[3])}' |
      jq -s --argjson b "$(git -C "$o" rev-list --count "$head..$base")" '{behind_by: $b, files: .}' | say ;;
  "POST git/trees")
    export GIT_INDEX_FILE="$STATE/index"
    rm -f "$GIT_INDEX_FILE"
    git -C "$o" read-tree "$(jq -r .base_tree <<<"$input")"
    while IFS= read -r entry; do
      blob="$(jq -j .content <<<"$entry" | git -C "$o" hash-object -w --stdin)"
      git -C "$o" update-index --add --cacheinfo "$(jq -r .mode <<<"$entry"),$blob,$(jq -r .path <<<"$entry")"
    done < <(jq -c '.tree[]' <<<"$input")
    # Sent with other content than was asked for: the files of main
    [ ! -f "$STATE/other-files" ] || git -C "$o" read-tree "$(jq -r .base_tree <<<"$input")"
    jq -n --arg s "$(git -C "$o" write-tree)" '{sha: $s}' | say ;;
  "POST git/commits")
    parents=()
    while IFS= read -r p; do parents+=(-p "$p"); done < <(jq -r '.parents[]' <<<"$input")
    jq -n --arg s "$(git -C "$o" commit-tree "${parents[@]}" -m "$(jq -r .message <<<"$input")" "$(jq -r .tree <<<"$input")")" '{sha: $s}' | say ;;
  "POST git/refs")
    jq -e '.ref == "refs/heads/words/voted"' <<<"$input" >/dev/null
    git -C "$o" update-ref refs/heads/words/voted "$(jq -r .sha <<<"$input")" 0000000000000000000000000000000000000000 ;;
  "PATCH git/refs/heads/words/voted")
    jq -e '.force == false' <<<"$input" >/dev/null
    [ ! -f "$STATE/someone-pushes" ] || git -C "$o" update-ref refs/heads/words/voted "$(git -C "$o" commit-tree -p words/voted -m "a reviewer" "words/voted^{tree}")"
    git -C "$o" merge-base --is-ancestor words/voted "$(jq -r .sha <<<"$input")" || { echo "gh: Update is not a fast forward (HTTP 422)" >&2; exit 1; }
    git -C "$o" update-ref refs/heads/words/voted "$(jq -r .sha <<<"$input")" ;;
  "GET pulls?state=open&base=main&head=o:words/voted")
    # A fork may name a branch the same, and what's set on its pull request is nobody's business here
    { echo '{"number": 99, "body": "", "auto_merge": {"merge_method": "squash"}, "head": {"ref": "words/voted", "repo": {"full_name": "someone/r"}}}'; [ ! -f "$STATE/pull.json" ] || cat "$STATE/pull.json"; } | jq -s . | say ;;
  "POST pulls")
    [ ! -f "$STATE/pull.json" ] || { echo "gh: HTTP 422" >&2; exit 1; }
    jq -e 'keys == ["base", "body", "head", "title"] and .head == "words/voted" and .base == "main"' <<<"$input" >/dev/null
    jq '. + {number: 7, auto_merge: null, html_url: "https://github.com/o/r/pull/7", head: {ref: .head, repo: {full_name: "o/r"}}}' <<<"$input" >"$STATE/pull.json"
    say <"$STATE/pull.json" ;;
  "PATCH pulls/7")
    jq -e 'keys == ["body"]' <<<"$input" >/dev/null
    jq --argjson new "$input" '. + $new' "$STATE/pull.json" >"$STATE/pull.new"
    mv "$STATE/pull.new" "$STATE/pull.json" ;;
  *) echo "gh: unexpected $method $path" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/curl" "$tmp/bin/gh"
# Stands in for the game's built filter, which make check doesn't build. The words, and the call, are as there.
cat >"$tmp/filter.mjs" <<'EOF'
export function isBlocked(text, field) {
  if (field !== "answer") throw new Error(field);
  return text.includes("גס");
}
EOF
if grep -qF 'export type FilterField = "nickname" | "answer";' "$root/apps/game/src/filter/filter.ts" &&
  grep -qF 'export function isBlocked(text: string, field: FilterField): boolean {' "$root/apps/game/src/filter/filter.ts"; then ok; else
  bad "apps/game/src/filter/filter.ts no longer has the isBlocked that data/tools/voted_words.py calls"
fi

python -u -m http.server 0 --bind 127.0.0.1 --directory "$tmp/www" >"$tmp/server.log" 2>&1 &
server=$!
for _ in $(seq 100); do
  PORT="$(sed -n 's/^Serving HTTP on .* port \([0-9]*\) .*/\1/p' "$tmp/server.log")"
  [ -n "$PORT" ] && break
  sleep 0.1
done
[ -n "$PORT" ] || { echo "test-propose-voted-words.sh: the test's server didn't start" >&2; exit 2; }
real_port=$PORT

# --- The repository: the real scripts, and small word lists
seed="$tmp/seed"
mkdir -p "$seed"/{ci,data/categories,data/tools,apps/validator/internal/config}
cp "$here/propose-voted-words.sh" "$here/promotion-guard.sh" "$seed/ci/"
cp "$root"/data/tools/{check_data,voted_words,wikidata_seed,words}.py "$seed/data/tools/"
cp "$root/apps/validator/internal/config/config.go" "$seed/apps/validator/internal/config/"
echo '{}' >"$seed/data/voted-words-refused.json"
# category <id> <name> <extra keys, as JSON> <words...>
category() {
  local id=$1 name=$2 extra=$3
  shift 3
  jq -n --arg id "$id" --arg name "$name" --argjson extra "$extra" \
    '{id: $id, name: $name, kind: "regular"} + $extra + {lists: [{source: "Rarebit contributors", license: "MIT", words: ($ARGS.positional | sort)}]}' \
    --args "$@" >"$seed/data/categories/$id.json"
}
category object חפץ '{}' כיסא שולחן
category city עיר '{}' חיפה
category plant צומח '{}' תפוח "תפוח אדמה"
category food מאכל '{"refuses": ["plant"]}' פיצה עוגה
category dessert קינוח '{"refuses": ["plant"], "within": "food"}' עוגה
category famous מפורסם '{}' "אדם ידוע"
jq '.lists += [{source: "Wikidata", license: "CC0-1.0", words: ["אילת", "עכו"]}]' "$seed/data/categories/city.json" >"$tmp/city.json"
mv "$tmp/city.json" "$seed/data/categories/city.json"
git -C "$seed" init -q -b main
git -C "$seed" add -A
git -C "$seed" commit -qm seed

# world: a new repository, with no proposal
world() {
  STATE="$(mktemp -d "$tmp/state.XXXX")"
  git clone -q --bare "$seed" "$STATE/origin.git"
  : >"$STATE/calls"
}
o() { git -C "$STATE/origin.git" "$@"; }
# serve <category> <word> <games> ...: what the server publishes
serve() {
  jq -n 'reduce range(0; $ARGS.positional | length; 3) as $i ({words: {}}; .words[$ARGS.positional[$i]][$ARGS.positional[$i + 1]] = ($ARGS.positional[$i + 2] | tonumber))' \
    --args "$@" >"$tmp/www/voted-words.json"
}
checkout() { # as actions/checkout does it
  rm -rf "${STATE:?}/$1"
  git clone -q --depth 1 --branch main "file://$STATE/origin.git" "$STATE/$1" 2>/dev/null
}
collect() { # the first job, with no token; $1: something to do in its checkout first
  checkout job1
  rm -rf "$STATE/handed" "$STATE/output"
  (cd "$STATE/job1" && eval "${1:-}" && env -u GH_TOKEN PATH="$tmp/bin:$PATH" VOTED_URL=https://game.example/voted-words.json \
    FILTER="${FILTER:-$tmp/filter.mjs}" GITHUB_OUTPUT="$STATE/output" bash ci/propose-voted-words.sh collect "$STATE/handed") >"$STATE/out" 2>&1
}
propose() { # the second one
  checkout job2
  (cd "$STATE/job2" && PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=o/r GH_TOKEN=the-apps \
    bash ci/propose-voted-words.sh propose "$STATE/handed") >>"$STATE/out" 2>&1
}
# run <name>: both, as the workflow runs them. The guard must pass on what's proposed, as ci-ok runs it: on the merge.
run() {
  local rc=0
  : >"$STATE/calls"
  collect || rc=$?
  if [ "$rc" = 0 ] && grep -qx changed=true "$STATE/output"; then propose || rc=$?; fi
  [ "$rc" = 0 ] || { bad "$1: exit $rc: $(cat "$STATE/out")"; return; }
  ok
  [ -f "$STATE/pull.json" ] || return 0
  rm -rf "$STATE/merged"
  git clone -q "$STATE/origin.git" "$STATE/merged"
  if (cd "$STATE/merged" && git merge -q --no-ff -m merge origin/words/voted && git show 'HEAD^1:ci/promotion-guard.sh' >"$STATE/guard.sh" &&
    bash "$STATE/guard.sh" 'HEAD^1' words/voted && python data/tools/check_data.py) >"$STATE/ci" 2>&1; then ok; else bad "$1: ci-ok would fail: $(cat "$STATE/ci")"; fi
}
out() { cat "$STATE/out"; }
calls() { grep -vc '^GET ' "$STATE/calls"; }
tip() { o rev-parse words/voted; }
# file <ref> <category>, voted <category>: the words of the list, joined
file() { o show "$1:data/categories/$2.json"; }
voted() { file words/voted "$1" | jq -r '[.lists[] | select(.source == "Voted in by players") | .words[]] | join(",")'; }
body() { jq -r .body "$STATE/pull.json"; }
# edit <branch> <jq program> <file>: someone's commit
edit() {
  rm -rf "$STATE/edit"
  git clone -q --branch "$1" "$STATE/origin.git" "$STATE/edit"
  jq "$2" "$STATE/edit/$3" >"$STATE/edited" && mv "$STATE/edited" "$STATE/edit/$3"
  git -C "$STATE/edit" commit -qam "a person's edit"
  git -C "$STATE/edit" push -q origin "$1"
}

# --- Part 1: what's proposed
world
serve
run "no word"
has "no word" "nothing to propose" "$(out)"
is "no word: GitHub isn't asked for anything" "" "$(cat "$STATE/calls")"

serve object מחבת 3
run "one word"
is "one word: its list" מחבת "$(voted object)"
is "one word: the list's fields" '["license","source","words"] MIT' "$(file words/voted object | jq -r '.lists[1] | "\(keys | tojson) \(.license)"')"
is "one word: the only file changed" data/categories/object.json "$(o diff --name-only main words/voted)"
is "one word: a branch on top of main" "$(o rev-parse main)" "$(o rev-parse words/voted^)"
is "one word: the title" "data: add words the players voted in" "$(jq -r .title "$STATE/pull.json")"
has "one word: the table" "| \`object\` | מחבת | 3 |" "$(body)"
has "one word: how to turn it down" data/voted-words-refused.json "$(body)"

world
serve object מחבת 2 object "כיסאשולחן" 2 city "כפר הים" 5 city "עין גס" 2 plant "עץ הפלא" 2 \
  dessert "קרם ברולה" 2 dessert תפוח 2 dessert פיצה 3 food "תפוח אדמה" 4 food "תפוח אדמה מוקרם" 2 food "קרםברולה" 6 \
  object כסא 2 city חייפה 2 object שלחן 9 city עכו 2
edit main '{object: ["כיסא שולחן"]}' data/voted-words-refused.json
run "several categories"
is "a word for each" "מחבת;כפר הים;עץ הפלא" "$(voted object);$(voted city);$(voted plant)"
is "a dessert is a food too, with one spelling; a raw plant is neither, and what's made of it is a food" \
  "פיצה,קרם ברולה;קרם ברולה,תפוח אדמה מוקרם" "$(voted dessert);$(voted food)"
is "open data stays the last list" "Rarebit contributors,Voted in by players,Wikidata" "$(file words/voted city | jq -r '[.lists[].source] | join(",")')"
has "a blocked word" "1 blocked by the game's filter" "$(out)"
has "a refused word, written another way" "1 turned down before" "$(out)"
has "a raw plant" "2 a word its category refuses" "$(out)"
has "words the lists have, in other spellings and in open data" "5 listed already" "$(out)"
if body | grep -q 'גס\|כיסאשולחן'; then bad "the pull request names a word that isn't proposed"; else ok; fi
if body | grep -q '\*\*Words'; then bad "the text says words were left out, and none was"; else ok; fi

# More than a person can read: 40, and the others wait
world
flood=()
for a in א ב ג ד ה; do for b in ז ח ט כ ל מ נ פ ע; do flood+=(object "ק$a${b}ת" 2); done; done
serve "${flood[@]}" city "כפר הים" 3
run "46 words"
is "46 words: 39 of two games, and the one of three" "39 כפר הים" "$(voted object | tr ',' '\n' | wc -l) $(voted city)"
has "46 words: the text says how many wait" "**Words waiting: 6.**" "$(body)"
has "46 words: the log too" "40 to add, 6 waiting" "$(out)"
full="$(tip)"
serve "${flood[@]}" city "כפר הים" 3 city "עמק הים" 9
run "a word of more games, when it's full"
is "a word of more games, when it's full: the words that are there stay" "$full" "$(tip)"
has "a word of more games, when it's full: it waits too" "**Words waiting: 7.**" "$(body)"
edit words/voted 'del(.lists[1])' data/categories/city.json
edit words/voted '{city: ["כפר הים"]}' data/voted-words-refused.json
run "one turned down"
is "one turned down: the first in line comes" "39 עמק הים" "$(voted object | tr ',' '\n' | wc -l) $(voted city)"
has "one turned down: one less waits" "**Words waiting: 6.**" "$(body)"

# A letter that's full: main has as many words under it as the validator's typo search reads
world
edit main '.lists[0].words = (.lists[0].words + [range(500) | "ק" + ([(. / 100 | floor), (. / 10 | floor % 10), . % 10] | map(. + 1488) | implode)] | sort)' data/categories/object.json
serve object קנקן 9 object סיר 2
run "a word whose letter is full"
is "a word whose letter is full: the others are proposed" סיר "$(voted object)"
has "a word whose letter is full: the text counts it" "**Words with no room: 1.**" "$(body)"

# --- Part 2: the pull request that's open
world
serve object מחבת 3 object סיר 2 dessert "קרם ברולה" 2
run "a proposal"
first="$(tip)"
run "the same again"
is "the same again: nothing written" "0 $first" "$(calls) $(tip)"
serve object מחבת 4 object סיר 2 dessert "קרם ברולה" 2
run "one more game"
is "one more game: the text alone" "PATCH pulls/7 $first" "$(grep -v '^GET ' "$STATE/calls") $(tip)"
has "one more game: in the table" "| \`object\` | מחבת | 4 |" "$(body)"
serve object מחבת 4 object סיר 2 dessert "קרם ברולה" 2 city "כפר הים" 2
run "a new word on another day"
is "a new word: on top of the branch" "$first" "$(o rev-parse words/voted^@)"
is "a new word: the pull request is the same" 7 "$(jq .number "$STATE/pull.json")"
has "a new word: in the table" "| \`city\` | כפר הים | 2 |" "$(body)"

# A reviewer turns one down, writes another differently, and adds one
edit words/voted '.lists[1].words = ["מחבת ברזל"]' data/categories/object.json
edit words/voted '{object: ["מחבת", "סיר"]}' data/voted-words-refused.json
edit words/voted '.lists[1].words = ["קרם-ברולה"]' data/categories/dessert.json
edit words/voted '.lists[1].words = ["קרם-ברולה"]' data/categories/food.json
reviewed="$(tip)"
run "a reviewer's edits"
is "a reviewer's edits stay, with no push" "$reviewed מחבת ברזל קרם-ברולה קרם-ברולה" "$(tip) $(voted object) $(voted dessert) $(voted food)"
has "a word a reviewer wrote has no games" "| \`object\` | מחבת ברזל | – |" "$(body)"
has "one written another way keeps them" "| \`dessert\` | קרם-ברולה | 2 |" "$(body)"
# Refused on the branch, but left on the list
edit words/voted '.city = ["כפר הים"]' data/voted-words-refused.json
run "a word refused and left on the list"
is "a word refused and left on the list: taken off" "" "$(o diff --name-only main words/voted -- data/categories/city.json)"

# A private name (the runbook's steps): cleared in the database, so no longer published, then taken off the list alone
serve object מחבת 4 object סיר 2 dessert "קרם ברולה" 2 object "פלוני אלמוני" 2
run "a private name"
has "a private name is proposed as any word" "פלוני אלמוני" "$(voted object) $(body)"
serve object מחבת 4 object סיר 2 dessert "קרם ברולה" 2
edit words/voted '.lists[1].words -= ["פלוני אלמוני"]' data/categories/object.json
run "a private name was cleared"
is "a private name was cleared: it doesn't come back" "מחבת ברזל" "$(voted object)"
if { body; o diff main words/voted; } | grep -q פלוני; then bad "a merge would write the private name to main"; else ok; fi

# Main moves on
moved="$(tip)"
edit main '.lists[0].words += ["תל אביב"]' data/categories/city.json
run "main changed another file"
is "main changed another file: no push" "$moved" "$(tip)"
edit main '.lists[0].words = ["כיסא", "מגירה", "שולחן"]' data/categories/object.json
run "main changed a file of the proposal"
is "main changed a file of the proposal: merged in" "$moved $(o rev-parse main)" "$(o rev-parse words/voted^@ | tr '\n' ' ' | sed 's/ $//')"
is "main changed a file of the proposal: both words" "כיסא,מגירה,שולחן;מחבת ברזל" \
  "$(file words/voted object | jq -r '.lists[0].words | join(",")');$(voted object)"

# Merged: GitHub squashes it and deletes the branch
squash() {
  o update-ref refs/heads/main "$(o commit-tree -p main -m "data: add words the players voted in (#7)" "words/voted^{tree}")"
  rm "$STATE/pull.json"
}
squash
o update-ref -d refs/heads/words/voted
run "merged"
has "merged: the server still has the words, and nothing is proposed" "nothing to propose" "$(out)"
is "merged: no branch" "" "$(o for-each-ref refs/heads/words/voted)"
serve object מחבת 4 object סיר 2 object כפית 2
run "a word after the merge"
is "a word after the merge: on the list that's there" "כפית,מחבת ברזל" "$(voted object)"
is "a word after the merge: one line more, and nothing else" "1 0" "$(o diff --numstat main words/voted | cut -f1,2 | tr '\t' ' ')"
# Merged, and the branch left there
squash
serve object מחבת 4 object כפית 2
run "merged, with the branch left there"
has "merged, with the branch left there" "nothing to propose" "$(out)"
serve object מזלג 2
run "a word after that"
is "a word after that: only it is new" "מזלג" "$(diff <(file main object | jq -r '.lists[].words[]') <(file words/voted object | jq -r '.lists[].words[]') | sed -n 's/^> //p')"
is "a word after that: a new pull request" 7 "$(jq .number "$STATE/pull.json")"

# --- Part 3: what isn't the voted words, and what fails
world
serve object מחבת 3
run "a proposal to keep"
kept="$(tip)"
# refused <name> <text its output must hold>: the run fails, and GitHub isn't asked for anything
refused() {
  : >"$STATE/calls"
  if collect; then bad "$1: went on: $(out)"; else ok; fi
  has "$1" "$2" "$(out)"
  is "$1: nothing changed" " $kept" "$(cat "$STATE/calls") $(tip)"
}
answer() { # answer <name> <what the server serves> <text the output must hold>
  printf '%s' "$2" >"$tmp/www/voted-words.json"
  refused "$1" "$3"
}
answer "a web page" '<!doctype html>' "isn't JSON"
answer "an answer cut short" '{"words": {"object": {"מחב' "isn't JSON"
answer "nested deep" "$(printf '[%.0s' $(seq 40000))" "isn't JSON"
answer "a list" '["מחבת"]' "isn't {"
answer "another key" '{"words": {}, "database": "x"}' "isn't {"
answer "a category that isn't there" '{"words": {"nosuch": {"מחבת": 2}}}' "isn't a category"
answer "a path for a category" '{"words": {"../tools/words": {"מחבת": 2}}}' "isn't a category"
answer "real people" '{"words": {"famous": {"פלוני אלמוני": 2}}}' "isn't a category"
answer "one game" '{"words": {"object": {"מחבת": 1}}}' "has 1 games"
answer "games that aren't a number" '{"words": {"object": {"מחבת": true}}}' "has True games"
answer "a word with an RTL mark" $'{"words": {"object": {"מחבת\u200f": 2}}}' "isn't an answer"
answer "a word with a newline" '{"words": {"object": {"מחבת\n": 2}}}' "isn't an answer"
answer "a word with a pipe" '{"words": {"object": {"מחבת | כן": 2}}}' "isn't an answer"
answer "a word with markup" '{"words": {"object": {"<b>מחבת</b>": 2}}}' "isn't an answer"
answer "a word in Latin letters" '{"words": {"object": {"pan": 2}}}' "isn't an answer"
answer "a word of 31 characters" "{\"words\": {\"object\": {\"$(printf 'א%.0s' $(seq 31))\": 2}}}" "isn't an answer"
answer "too many words" "$(jq -n '{words: {object: ([range(201) | tostring | explode | map(. - 48 + 1488) | implode | "מח" + . | {(.): 2}] | add)}}')" "more than 200 words"
answer "too large" "{\"words\": {}$(printf ' %.0s' $(seq 50001))}" "couldn't read https://game.example/voted-words.json"
rm "$tmp/www/voted-words.json"
refused "an error from the server" "couldn't read https://game.example/voted-words.json"
serve object מחבת 3 object סיר 2
PORT=1
refused "the server is down" "couldn't read https://game.example/voted-words.json"
PORT=$real_port
FILTER="$tmp/none.mjs" refused "no filter" "the game's filter didn't run"
echo 'export const isBlocked = () => undefined;' >"$tmp/broken.mjs"
FILTER="$tmp/broken.mjs" refused "a filter that doesn't answer" "the game's filter didn't answer"
: >"$STATE/calls"
if collect 'git remote set-url origin file:///nowhere'; then bad "a branch that can't be looked up: went on"; else ok; fi
has "a branch that can't be looked up isn't taken for none" "couldn't look for the branch" "$(out)"

# fails <name> <the call that fails>: the second job stops there, and the next run finishes it
fails() {
  local rc=0
  printf '%s' "$2" >"$STATE/fail"
  collect || bad "$1: the first job failed: $(out)"
  propose && rc=1
  is "$1: the run fails" 0 "$rc"
  rm "$STATE/fail"
}
for call in 'GET pulls*' 'GET git/matching-refs/*' 'GET compare/*' 'POST git/trees' 'POST git/commits' 'PATCH git/refs/*'; do
  fails "$call fails" "$call"
  is "$call fails: the branch is as it was" "$kept" "$(tip)"
done
touch "$STATE/other-files"
collect
if propose; then bad "other files written than were checked: the run passed"; else ok; fi
has "other files written than were checked" "GitHub wrote other files" "$(out)"
is "other files written than were checked: the branch is as it was" "$kept" "$(tip)"
rm "$STATE/other-files"
touch "$STATE/someone-pushes"
collect
if propose; then bad "a push in between: the run passed"; else ok; fi
is "a push in between isn't overwritten" "$kept a reviewer" "$(o rev-parse words/voted^) $(o log -1 --format=%s words/voted)"
rm "$STATE/someone-pushes"

# stops <name> <text its output must hold>: the second job stops before it writes anything
stops() {
  local at
  at="$(o for-each-ref refs/heads/words)"
  : >"$STATE/calls"
  if propose; then bad "$1: went on: $(out)"; else ok; fi
  has "$1" "$2" "$(out)"
  is "$1: nothing written" "0 $at" "$(calls) $(o for-each-ref refs/heads/words)"
}
# auto_merge <jq program>: what GitHub says of the open pull request
auto_merge() { jq "$1" "$STATE/pull.json" >"$STATE/pull.new" && mv "$STATE/pull.new" "$STATE/pull.json"; }
auto_merge '.auto_merge = {merge_method: "squash"}'
collect
stops "auto-merge is on" "#7 has auto-merge on"
auto_merge 'del(.auto_merge)'
stops "GitHub doesn't say whether it is" "#7 has auto-merge on"
auto_merge '.auto_merge = null'

# Between the two jobs, a reviewer corrects a word: the first job's files still have it as it was
read_at="$(tip)"
edit words/voted '.lists[1].words = ["מחבת ברזל"]' data/categories/object.json
stops "an edit between the two jobs" "was at $read_at when the words were collected, and is at $(tip) now"
is "an edit between the two jobs stays" "מחבת ברזל" "$(voted object)"
collect
o update-ref -d refs/heads/words/voted
stops "the branch was deleted between the two jobs" "and is at none now"
o update-ref refs/heads/words/voted "$read_at"

fails "the pull request's text can't be updated" 'PATCH pulls/7'
is "the pull request's text can't be updated: the words are on the branch" מחבת,סיר "$(voted object)"
run "the next run"
has "the next run finishes it" "| \`object\` | סיר | 2 |" "$(body)"
rm "$STATE/pull.json"
run "a pull request someone closed"
is "a pull request someone closed is opened again: words are turned down in the file" 7 "$(jq .number "$STATE/pull.json")"

# --- Part 4: what the first job hands over
# tampered <name> <commands in the folder> <text the output must hold>
tampered() {
  world
  serve object מחבת 3
  collect || bad "$1: the first job failed: $(out)"
  (cd "$STATE/handed" && eval "$2")
  if propose; then bad "$1: proposed: $(out)"; else ok; fi
  has "$1" "$3" "$(out)"
  is "$1: nothing written" "0 " "$(calls) $(o for-each-ref refs/heads/words/voted)"
}
object=data/categories/object.json
export object
tampered "a script" 'mkdir data/tools; echo "print()" >data/tools/check_data.py' "isn't a file this proposes"
tampered "a file that isn't there on main" 'jq ".id = \"evil\"" "$object" >data/categories/evil.json' "the change is more than added words"
tampered "a link" 'ln -s /etc/passwd data/categories/city.json' "isn't a file this proposes"
tampered "a word taken off" 'jq ".lists[0].words = [\"כיסא\"]" "$object" >x && mv x "$object"' "the change is more than added words"
tampered "a word that isn't clean" 'jq ".lists[1].words = [\"מחבת \"]" "$object" >x && mv x "$object"' "don't pass the check"
tampered "nothing" 'rm -r data' "no changed file"
tampered "main's own file" "cp \"\$STATE/job1/data/voted-words-refused.json\" data/; git -C \"\$STATE/job1\" show \"HEAD:\$object\" >\"\$object\"" "changes nothing"
# The text is the second job's own: of the first one's, only games and two numbers get in, in a strict form
tampered "a word in the games that isn't one" 'echo "{\"words\": {\"object\": {\"מחבת @someone\": 3}}}" >voted.json' "isn't an answer"
tampered "games that aren't a number" 'echo "{\"words\": {\"object\": {\"מחבת\": \"<b>3</b>\"}}}" >voted.json' "couldn't write the pull request's text"
tampered "no games" 'rm voted.json' "couldn't write the pull request's text"
tampered "a text for a number" 'echo "{\"waiting\": \"@someone\", \"no_room\": 0}" >left-out.json' "aren't two numbers"
tampered "no place of the branch" 'rm branch' "doesn't say where the branch words/voted was"
tampered "another branch's name for its place" 'echo main >branch' "doesn't say where the branch words/voted was"
tampered "a branch where there's none" 'git -C "$STATE/origin.git" rev-parse main >branch' "and is at none now"
world
serve object מחבת 3
collect
echo "@someone https://example.invalid" >"$STATE/handed/body.md"
propose || bad "a text from the first job: the second failed: $(out)"
if body | grep -q 'someone\|example.invalid'; then bad "the pull request says what the first job wrote"; else ok; fi
world
serve object מחבת 3
collect
o update-ref refs/heads/words/voted "$(o rev-parse main)"
stops "someone made the branch between the two jobs" "was at none when the words were collected"

# --- Part 5: the workflow
# want <name> <yq expression> <expected>
want() { is "$1" "$3" "$(yq -r "$2" "$workflow")"; }
want "no permission but what a job asks for" '.permissions | length' 0
want "who may write: nobody, with the job's own token" '[.jobs[] | .permissions | to_entries[] | .key + ":" + .value] | unique | join(",")' contents:read
want "main's code only" '[.jobs.collect.if, (.jobs.propose.if | split(" && ") | .[0])] | unique | join(",")' "github.ref == 'refs/heads/main'"
want "nothing new: the second job doesn't run" '.jobs.propose.if | split(" && ") | .[1]' "needs.collect.outputs.changed == 'true'"
want "GitHub's own runners" '[.jobs[] | .["runs-on"] | select(.)] | unique | join(",")' "\${{ fromJSON(needs.runners.outputs.labels).gate.linux }}"
want "one run at a time" '.concurrency | [.group, .["cancel-in-progress"]] | join(",")' voted-words,false
want "started by the schedule or by hand" '.on | keys | join(",")' schedule,workflow_dispatch
want "every checkout is main's, and keeps no credential" \
  '[.jobs[].steps[] | select(.uses // "" | test("^actions/checkout@")) | [.with.ref, .with["persist-credentials"]] | join(":")] | unique | join(",")' main:false
want "the App's key is in the environment main alone may use" '.jobs.propose.environment' promotion
want "the job that runs npm has no secret" '.jobs.collect | [.. | select(tag == "!!str") | select(test("secrets\\."))] | length' 0
want "the App's token: contents and pull requests" \
  '[.jobs.propose.steps[] | select(.uses // "" | test("create-github-app-token@")) | .with | to_entries[] | select(.key | test("^permission-")) | .key + ":" + .value] | join(",")' \
  permission-contents:write,permission-pull-requests:write
want "the App's job runs no npm" '[.jobs.propose.steps[] | .run // "" | select(test("npm|node"))] | length' 0
minute="$(yq -r '.on.schedule[].cron | split(" ") | .[0]' "$workflow")"
if [[ $minute =~ ^[0-9]+$ ]] && [ "$minute" -gt 5 ] && [ "$minute" -lt 55 ]; then ok; else bad "the schedule is at the top of the hour: $minute"; fi
# The address is the server's domain and a path its Ingress publishes
domain="$(yq '.ports.websecure.http.tls.domains[0].main' "$root/deploy/platform/traefik/values-ovh.yaml")"
path="$(yq '.ingress.paths[] | select(.path == "/voted-words.json" and .pathType == "Exact") | .path' "$root/deploy/envs/ovh/validator/values.yaml")"
want "it reads what the server publishes" '.jobs.collect.steps[] | select(.env.VOTED_URL) | .env.VOTED_URL' "https://$domain$path"
if grep -nE 'gh pr|--auto|"?force"?: true|push ' "$here/propose-voted-words.sh"; then bad "the script merges, or forces a push"; else ok; fi

echo "propose-voted-words tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
