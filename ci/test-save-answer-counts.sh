#!/usr/bin/env bash
# Tests for ci/save-answer-counts.sh and .github/workflows/answer-counts.yml (ADR 0192), run by make check (the
# ci-tests hook). curl and gh are fakes here: nothing reaches the internet. The fake gh keeps the branch as a folder, and
# answers only the calls the script may make.
#   Part 1: what's saved: the first run, a second one, a new month, a word that left the lists, a new database.
#   Part 2: what isn't the counts is refused, and nothing is written.
#   Part 3: when GitHub or the server doesn't answer, nothing is overwritten.
#   Part 4: the workflow: only main's code writes, on GitHub's own runners, and reads the path the server publishes.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$here/.."
script="$here/save-answer-counts.sh"
workflow="$root/.github/workflows/answer-counts.yml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }

for tool in jq yq; do
  command -v "$tool" >/dev/null || { echo "test-save-answer-counts.sh: needs $tool (mise install)" >&2; exit 2; }
done

mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
[ -f "$STATE/server-down" ] && { echo "curl: (7) couldn't connect" >&2; exit 7; }
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift ;; https://*) url=$1 ;; esac; shift; done
[ "$url" = https://game.example/answer-counts.json ] || { echo "curl: unexpected $url" >&2; exit 6; }
cp "$STATE/served.json" "$out"
EOF
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
# gh api, over the folder $STATE/branch. Blob and file shas are git's own.
set -euo pipefail
[ "$1" = api ] || { echo "gh: unexpected $*" >&2; exit 1; }
shift
method=GET path="" jq="" input="" silent=""
while [ $# -gt 0 ]; do
  case $1 in
    -X) method=$2; shift ;;
    -H) shift ;;
    --jq) jq=$2; shift ;;
    --input) input="$(cat)"; [ "$method" = GET ] && method=POST; shift ;;
    --silent) silent=1 ;;
    *) path=${1#repos/o/r/} ;;
  esac
  shift
done
printf '%s %s\n' "$method" "$path" >>"$STATE/calls"
[ -f "$STATE/fail" ] && [[ "$method $path" == $(cat "$STATE/fail") ]] && { echo "gh: HTTP 502" >&2; exit 1; }
b="$STATE/branch"
sha() { git hash-object --no-filters "$1"; }
say() { if [ -n "$silent" ]; then :; elif [ -n "$jq" ]; then jq -r "$jq"; else cat; fi; }
case "$method $path" in
  "GET git/matching-refs/heads/answer-counts")
    # Another branch whose name starts the same way is in the list too
    { echo '{"ref": "refs/heads/answer-counts-old"}'; [ ! -d "$b" ] || echo '{"ref": "refs/heads/answer-counts"}'; } | jq -s . | say ;;
  "POST git/trees") jq -e -j '.tree[0] | select(.path == "README.md") | .content' <<<"$input" >"$STATE/readme"; echo '{"sha": "t1"}' | say ;;
  "POST git/commits") jq -e '.tree == "t1" and .parents == []' <<<"$input" >/dev/null; echo '{"sha": "c1"}' | say ;;
  "POST git/refs")
    jq -e '. == {ref: "refs/heads/answer-counts", sha: "c1"}' <<<"$input" >/dev/null
    [ ! -d "$b" ] || { echo "gh: HTTP 422" >&2; exit 1; }
    mkdir "$b"; cp "$STATE/readme" "$b/README.md" ;;
  "GET git/trees/answer-counts?recursive=1")
    (cd "$b" && find . -type f -printf '%P\n') | while IFS= read -r f; do jq -n --arg p "$f" --arg s "$(sha "$b/$f")" '{path: $p, type: "blob", sha: $s}'; done |
      jq -s --argjson t "$([ -f "$STATE/truncated" ] && echo true || echo false)" '{tree: ., truncated: $t}' | say ;;
  "GET git/blobs/"*)
    while IFS= read -r f; do [ "$(sha "$f")" != "${path##*/}" ] || { cat "$f"; exit 0; }; done < <(find "$b" -type f)
    echo "gh: HTTP 404" >&2; exit 1 ;;
  "PUT contents/"*)
    f="$b/${path#contents/}"
    jq -e '.branch == "answer-counts" and (.message | length > 0)' <<<"$input" >/dev/null
    have=""; [ ! -f "$f" ] || have="$(sha "$f")"
    [ "$(jq -r '.sha // ""' <<<"$input")" = "$have" ] || { echo "gh: HTTP 409" >&2; exit 1; }
    mkdir -p "$(dirname "$f")"; jq -r .content <<<"$input" | base64 -d >"$f"
    echo "$path" >>"$STATE/written" ;;
  *) echo "gh: unexpected $method $path" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/curl" "$tmp/bin/gh"

export STATE="$tmp/state"
db1=0f0e0d0c-0b0a-4908-8706-050403020100
db2=1f0e0d0c-0b0a-4908-8706-050403020100
fresh() { rm -rf "$STATE"; mkdir -p "$STATE"; : >"$STATE/calls"; : >"$STATE/written"; }
# serve <database> <months, JSON>: what the server answers from now on
serve() { jq -n --arg d "$1" --argjson m "$2" '{database: $d, months: $m}' >"$STATE/served.json"; }
# save: one run. $rc is its exit code, $tmp/out what it said, $STATE/written the files it wrote
save() {
  : >"$STATE/written"
  rc=0
  PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY="${REPO-o/r}" COUNTS_URL="${URL-https://game.example/answer-counts.json}" GH_TOKEN=x \
    MAKE_BRANCH="${MAKE-false}" bash "$script" >"$tmp/out" 2>&1 || rc=$?
}
# holds <what> <file on the branch> <JSON>: the file is there and says exactly that
holds() {
  if [ -f "$STATE/branch/$2" ] && jq -e --argjson w "$3" '. == $w' "$STATE/branch/$2" >/dev/null 2>&1; then ok; else
    bad "$1: $2 is $(jq -c . "$STATE/branch/$2" 2>&1 | head -c 300), want $3"
  fi
}
# wrote <what> <exit code> <the paths it wrote, one line>
wrote() {
  local got
  got="$(sed 's|^contents/||' "$STATE/written" | paste -sd' ' -)"
  if [ "$rc" = "$2" ] && [ "$got" = "$3" ]; then ok; else bad "$1: exit $rc after writing '$got', want $2 and '$3': $(tail -n 3 "$tmp/out")"; fi
}

# ---- 1. What's saved ----------------------------------------------------------------------------------------------
fresh
serve "$db1" '{}'
save
wrote "no answers yet" 0 ""
if [ ! -s "$STATE/calls" ]; then ok; else bad "no answers yet: GitHub isn't asked anything"; fi

serve "$db1" '{"2026-12": {"country": {"ישראל": 3, "צרפת": 1}, "city": {"חיפה": 2}}, "2026-11": {"country": {"יוונ": 1}}}'
save
wrote "no branch in a scheduled run: it was deleted, or never made" 1 ""
if [ ! -d "$STATE/branch" ] && grep -q "isn't there: if it was deleted, put it back" "$tmp/out"; then ok; else bad "no branch in a scheduled run: it says so, and makes none"; fi
MAKE=true save
wrote "the first run, by hand, makes the branch and saves both months" 0 "2026-11/$db1.json 2026-12/$db1.json"
holds "the first run" "2026-12/$db1.json" '{"country": {"ישראל": 3, "צרפת": 1}, "city": {"חיפה": 2}}'
holds "the first run" "2026-11/$db1.json" '{"country": {"יוונ": 1}}'
if grep -q 'never merge it' "$STATE/branch/README.md"; then ok; else bad "the branch has a README that says what it is"; fi

save
wrote "the same counts again" 0 ""
if ! grep -q '^POST' <(tail -n 5 "$STATE/calls"); then ok; else bad "the branch is made once"; fi

# December grew; a word of November left the lists, and its count can't be served any more
serve "$db1" '{"2026-12": {"country": {"ישראל": 5, "צרפת": 1, "יפנ": 1}, "city": {"חיפה": 2}, "animal": {"כלב": 1}}, "2026-11": {"country": {"מלטה": 2}}}'
save
wrote "more answers" 0 "2026-11/$db1.json 2026-12/$db1.json"
holds "more answers" "2026-12/$db1.json" '{"country": {"ישראל": 5, "צרפת": 1, "יפנ": 1}, "city": {"חיפה": 2}, "animal": {"כלב": 1}}'
holds "a word that left the lists keeps its count" "2026-11/$db1.json" '{"country": {"יוונ": 1, "מלטה": 2}}'

# Lower counts (rows lost) change nothing; a month the server no longer serves stays
serve "$db1" '{"2026-12": {"country": {"ישראל": 2}}}'
save
wrote "lower counts" 0 ""
holds "lower counts" "2026-12/$db1.json" '{"country": {"ישראל": 5, "צרפת": 1, "יפנ": 1}, "city": {"חיפה": 2}, "animal": {"כלב": 1}}'

# A new disk: another database, counting from zero
serve "$db2" '{"2026-12": {"country": {"ישראל": 1}}}'
save
wrote "a new database" 0 "2026-12/$db2.json"
holds "a new database starts its own file" "2026-12/$db2.json" '{"country": {"ישראל": 1}}'
holds "a new database leaves the old one's" "2026-12/$db1.json" '{"country": {"ישראל": 5, "צרפת": 1, "יפנ": 1}, "city": {"חיפה": 2}, "animal": {"כלב": 1}}'

# Ten databases in a month: one more is refused, one of the ten isn't, nor is another month
for i in 2 3 4 5 6 7 8 9; do cp "$STATE/branch/2026-12/$db2.json" "$STATE/branch/2026-12/${i}f0e0d0c-0b0a-4908-8706-050403020100.json"; done
serve af0e0d0c-0b0a-4908-8706-050403020100 '{"2026-12": {"country": {"ישראל": 1}}}'
save
wrote "an eleventh database in a month" 1 ""
if grep -q 'already has the counts of 10 databases' "$tmp/out"; then ok; else bad "an eleventh database: it says why: $(cat "$tmp/out")"; fi
serve "$db2" '{"2026-12": {"country": {"ישראל": 2}}, "2027-01": {"country": {"ישראל": 1}}}'
save
wrote "one of the ten, and a new month" 0 "2026-12/$db2.json 2027-01/$db2.json"

# As many words as the lists could ever have: too long for a command line, so they never go on one
fresh
jq -n --arg d "$db1" '{database: $d, months: {"2026-12": {country: ([range(40000) | {key: "מלהארוכהמאוד\(.)", value: 7}] | from_entries)}}}' >"$STATE/served.json"
MAKE=true save
wrote "40,000 words" 0 "2026-12/$db1.json"
if grep -q '280000 answers, 40000 words' "$tmp/out"; then ok; else bad "40,000 words: all of them are saved: $(cat "$tmp/out")"; fi

# ---- 2. What isn't the counts -------------------------------------------------------------------------------------
# refuse <what> <what the server answers, raw>
refuse() {
  fresh
  printf '%s' "$2" >"$STATE/served.json"
  save
  wrote "refused: $1" 1 ""
  if [ ! -s "$STATE/calls" ]; then ok; else bad "refused: $1: before GitHub is asked anything"; fi
  # By the check, not because the check itself is broken
  if grep -q "isn't the counts" "$tmp/out" && ! grep -qE 'compile|syntax error, unexpected|not defined' "$tmp/out"; then ok; else
    bad "refused: $1: by the check: $(tail -n 2 "$tmp/out")"
  fi
}
month() { printf '{"database": "%s", "months": {%s}}' "$db1" "$1"; }
refuse "a page" '<!doctype html><title>x</title>'
refuse "nothing" ''
refuse "a list" '[]'
refuse "another key" "{\"database\": \"$db1\", \"months\": {}, \"more\": 1}"
refuse "a database that's a path" '{"database": "../../main", "months": {"2026-12": {"country": {"ישראל": 1}}}}'
refuse "a database with a newline" "{\"database\": \"$db1\\n\", \"months\": {\"2026-12\": {\"country\": {\"ישראל\": 1}}}}"
refuse "a month that's a path" "$(month '"../x": {"country": {"ישראל": 1}}')"
refuse "a month with a newline" "$(month '"2026-12\n": {"country": {"ישראל": 1}}')"
refuse "a thirteenth month" "$(month '"2026-13": {"country": {"ישראל": 1}}')"
refuse "four months" "$(month '"2026-09": {}, "2026-10": {}, "2026-11": {}, "2026-12": {}')"
refuse "a category that isn't one" "$(month '"2026-12": {"Country!": {"ישראל": 1}}')"
refuse "a word with a space" "$(month '"2026-12": {"country": {"שלום לכם": 1}}')"
refuse "a word that's markup" "$(month '"2026-12": {"country": {"<b>": 1}}')"
refuse "a very long word" "$(month "\"2026-12\": {\"country\": {\"$(printf 'א%.0s' {1..129})\": 1}}")"
refuse "a count of zero" "$(month '"2026-12": {"country": {"ישראל": 0}}')"
refuse "half an answer" "$(month '"2026-12": {"country": {"ישראל": 1.5}}')"
refuse "a count that's text" "$(month '"2026-12": {"country": {"ישראל": "1"}}')"
refuse "a count that's a list" "$(month '"2026-12": {"country": {"ישראל": [1]}}')"
refuse "a count past a billion" "$(month '"2026-12": {"country": {"ישראל": 1e12}}')"
refuse "a word that isn't a count but holds one" "$(month '"2026-12": {"country": {"ישראל": {"a": 1}}}')"
refuse "a second document after it" "$(month '"2026-12": {"country": {"ישראל": 1}}')[]"
refuse "a second document before it" "[]$(month '"2026-12": {"country": {"ישראל": 1}}')"

fresh
serve "$db1" '{"2026-12": {"country": {"ישראל": 1}}}'
URL=http://game.example/answer-counts.json save
wrote "refused: a plain HTTP address" 1 ""
URL=https://game.example/metrics save
wrote "refused: another path" 1 ""
REPO="o/r/../x" save
wrote "refused: a repository that isn't owner/name" 1 ""

# ---- 3. When something doesn't answer -----------------------------------------------------------------------------
fresh
serve "$db1" '{"2026-12": {"country": {"ישראל": 4}}}'
MAKE=true save
kept="$(cat "$STATE/branch/2026-12/$db1.json")"
serve "$db1" '{"2026-12": {"country": {"ישראל": 9}}}'
# fails <what> <the call that fails, a pattern> <what the run says>: the run fails there, and the branch is as it was
fails() {
  printf '%s' "$2" >"$STATE/fail"
  save
  rm -f "$STATE/fail"
  wrote "$1" 1 ""
  if grep -q "save-answer-counts: $3" "$tmp/out"; then ok; else bad "$1: it says '$3': $(tail -n 2 "$tmp/out")"; fi
  if [ "$(cat "$STATE/branch/2026-12/$db1.json")" = "$kept" ]; then ok; else bad "$1: the saved file is as it was"; fi
}
fails "GitHub doesn't say whether the branch is there" "GET git/matching-refs/*" "couldn't look for the branch"
fails "GitHub doesn't list the files" "GET git/trees/*" "couldn't list the branch"
fails "GitHub doesn't give the saved file" "GET git/blobs/*" "couldn't read 2026-12/$db1.json"
fails "GitHub doesn't take the new file" "PUT *" "couldn't write 2026-12/$db1.json"
touch "$STATE/truncated"
save
rm -f "$STATE/truncated"
wrote "a list of files that's cut short" 1 ""
touch "$STATE/server-down"
save
rm -f "$STATE/server-down"
wrote "the server doesn't answer" 1 ""
printf '[]' >"$STATE/branch/2026-12/$db1.json"
save
wrote "a saved file that isn't one of ours" 1 ""
printf '%s\n' "$kept" >"$STATE/branch/2026-12/$db1.json"
save
wrote "and the next run catches up" 0 "2026-12/$db1.json"
holds "the next run" "2026-12/$db1.json" '{"country": {"ישראל": 9}}'

# ---- 4. The workflow ----------------------------------------------------------------------------------------------
# want <what> <yq expression> <value>
want() {
  local got
  got="$(yq "$2" "$workflow")"
  if [ "$got" = "$3" ]; then ok; else bad "the workflow: $1: '$got', want '$3'"; fi
}
want "started by the clock or by hand, never by a pull request" '.on | keys | sort | join(",")' schedule,workflow_dispatch
want "no permission it doesn't name" '.permissions | length' 0
want "main's code only" '.jobs.save.if' "github.ref == 'refs/heads/main'"
want "the only write is the repository's contents" '.jobs.save.permissions | to_entries | map(.key + "=" + .value) | join(",")' contents=write
want "on GitHub's own runners" '.jobs.save["runs-on"]' "\${{ fromJSON(needs.runners.outputs.labels).gate.linux }}"
want "one writer at a time" '.concurrency | [.group, .["cancel-in-progress"]] | join(",")' answer-counts,false
want "only a run a person started makes the branch" '.jobs.save.steps[] | select(.env.COUNTS_URL) | .env.MAKE_BRANCH' "\${{ github.event_name == 'workflow_dispatch' }}"
want "the checkout keeps no credential" '[.jobs.save.steps[] | select(.uses // "" | test("^actions/checkout@")) | .with["persist-credentials"]] | join(",")' false
# The address is the server's domain and a path its Ingress publishes
domain="$(yq '.ports.websecure.http.tls.domains[0].main' "$root/deploy/platform/traefik/values-ovh.yaml")"
path="$(yq '.ingress.paths[] | select(.path == "/answer-counts.json" and .pathType == "Exact") | .path' "$root/deploy/envs/ovh/validator/values.yaml")"
want "it reads what the server publishes" '.jobs.save.steps[] | select(.env.COUNTS_URL) | .env.COUNTS_URL' "https://$domain$path"

echo "save-answer-counts tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
