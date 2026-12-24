#!/usr/bin/env bash
# shellcheck disable=SC2016 # each case's commands are single-quoted on purpose: eval runs them in the case's repository
# Tests for ci/promotion-guard.sh, run by make check (the ci-tests hook): a promotion pull request may change
# image-tags files and nothing else (ADR 0084), and one from words/voted adds words to the word lists and nothing else
# (ADR 0195). Each case is a throwaway repository with a base commit and a branch commit on top.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
guard="$here/promotion-guard.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

# Pins as a promotion writes them: main-<sha7>@sha256:<64 hex digits>
digest="$(printf 'a%.0s' $(seq 64))"
old="main-0000000@sha256:$digest"
new="main-1234567@sha256:$digest"
export digest old new
# pin <tag>: the file's content, as ci/promote.sh writes it
pin() { printf 'image:\n  tag: %s\n' "$1"; }
game=deploy/envs/prod/game/image-tags.yaml
export game

# case <name> <expected exit> <commands run in the repository after the base commit>
case_() {
  local name=$1 want=$2 cmds=$3 repo rc=0
  repo="$(mktemp -d "$tmp/repo.XXXX")"
  (
    cd "$repo" || exit 99
    git init -q -b main
    git config user.email test@example.invalid
    git config user.name test
    mkdir -p deploy/apps/game deploy/apps/web deploy/envs/prod/game deploy/envs/prod/web deploy/envs/prod/platform
    echo 'image: {repository: rarebit/game}' >deploy/apps/game/values.yaml
    echo 'image: {repository: rarebit/web}' >deploy/apps/web/values.yaml
    pin "$old" >"$game"
    pin "$old" >deploy/envs/prod/web/image-tags.yaml
    echo 'addon: x' >deploy/envs/prod/platform/x.yaml
    echo 'x' >README.md
    git add -A && git commit -qm base
    eval "$cmds"
    git add -A && git commit -qm change --allow-empty
  ) >/dev/null 2>&1 || { bad "$name: setup failed"; return; }
  (cd "$repo" && bash "$guard" HEAD~1) >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$want" ]; then
    pass=$((pass + 1))
  else
    bad "$name: exit $rc, want $want"
    sed 's/^/    /' "$tmp/out" >&2
  fi
}

case_ "one image tag" 0 'pin "$new" >deploy/envs/prod/game/image-tags.yaml'
case_ "two image tags, with a comment" 0 'printf "# promoted\nimage:\n  tag: %s\n" "$new" >deploy/envs/prod/game/image-tags.yaml; pin "$new" >deploy/envs/prod/web/image-tags.yaml'
case_ "a new image-tags file for a service" 0 'mkdir -p deploy/envs/staging/game; pin "$new" >deploy/envs/staging/game/image-tags.yaml'
case_ "an image tag and a workflow" 1 'pin "$new" >deploy/envs/prod/game/image-tags.yaml; mkdir -p .github/workflows; echo x >.github/workflows/x.yml'
case_ "an image tag and this guard, rewritten" 1 'pin "$new" >deploy/envs/prod/game/image-tags.yaml; mkdir -p ci; echo "exit 0" >ci/promotion-guard.sh'
# What each file holds: image.tag only, a main build by digest
case_ "a tag without a digest" 1 'pin main-1234567 >"$game"'
case_ "a pull request build" 1 'pin "pr-12-1234567@sha256:$digest" >"$game"'
case_ "a short digest" 1 'pin main-1234567@sha256:abc >"$game"'
case_ "a repository beside the tag" 1 '(pin "$new"; echo "  repository: someone/game") >"$game"'
case_ "a registry beside the tag" 1 '(pin "$new"; echo "  registry: docker.io") >"$game"'
case_ "another key beside image" 1 '(pin "$new"; echo "replicas: 9") >"$game"'
case_ "a tag that isn't a string" 1 'pin "[$new]" >"$game"'
case_ "a file that isn't YAML" 1 'pin "{" >"$game"'
# What a YAML parser or Helm would read differently from the text: the check matches the text
case_ "a merge key at the top level" 1 '(echo "<<: {env: [{name: X, value: y}]}"; pin "$new") >"$game"'
case_ "a merge key after the tag" 1 '(pin "$new"; echo "<<: {env: [{name: X, value: y}]}") >"$game"'
case_ "a merge key inside image" 1 '(pin "$new"; echo "  <<: {registry: docker.io}") >"$game"'
case_ "an anchor on the tag" 1 'pin "&a $new" >"$game"'
case_ "the same pin in flow style" 1 'echo "image: {tag: $new}" >"$game"'
case_ "a second document" 1 '(pin "$new"; echo ---; echo "replicas: 9") >"$game"'
case_ "a first document before it" 1 '(echo "replicas: 9"; echo ---; pin "$new") >"$game"'
case_ "a second image key" 1 '(pin "$new"; pin "$old") >"$game"'
case_ "a comment after the pin" 1 '(pin "$new"; echo "# x") >"$game"'
case_ "a carriage return that ends a comment" 1 '(printf "# x\rreplicas: 9\n"; pin "$new") >"$game"'
case_ "a Unicode line break that ends a comment" 1 '(printf "# x\xe2\x80\xa8replicas: 9\n"; pin "$new") >"$game"'
case_ "CRLF line endings" 1 'pin "$new" | sed "s/\$/\r/" >"$game"'
case_ "a NUL byte" 1 '(pin "$new"; printf "\0") >"$game"'
case_ "an empty file" 1 ': >"$game"'
case_ "a symlink to a pin" 1 'pin "$new" >pin.yaml; git add pin.yaml; git commit -qm target; ln -sf ../../../../pin.yaml "$game"; git rm -q --cached pin.yaml'
case_ "a deleted image-tags file" 1 'git rm -q deploy/envs/prod/web/image-tags.yaml'
case_ "an environment's values" 1 'echo "replicas: 9" >deploy/envs/prod/game/values.yaml'
case_ "an add-on named image-tags.yaml" 1 'echo "addon: image-tags" >deploy/envs/prod/platform/image-tags.yaml'
case_ "a service that isn't in deploy/apps" 1 'mkdir -p deploy/envs/prod/evil; echo "image: {tag: x}" >deploy/envs/prod/evil/image-tags.yaml'
case_ "an image-tags file one level too deep" 1 'mkdir -p deploy/envs/prod/game/x; echo "image: {tag: x}" >deploy/envs/prod/game/x/image-tags.yaml'
case_ "a deleted file elsewhere" 1 'git rm -q README.md'
case_ "a rename out of the lane" 1 'git mv deploy/envs/prod/game/image-tags.yaml deploy/envs/prod/game/values.yaml'
case_ "nothing changed" 2 ':'

rc=0
bash "$guard" no-such-commit >/dev/null 2>&1 || rc=$?
if [ "$rc" = 2 ]; then pass=$((pass + 1)); else bad "an unknown base: exit $rc, want 2"; fi

# The branch words/voted (ADR 0195): words added to the word lists, and nothing else.
# words_case <name> <branch> <expected exit> <commands run in the repository after the base commit> [text the output holds]
city=data/categories/city.json
refused=data/voted-words-refused.json
export city refused
# change <file> <jq program>: a file as the job writes it
change() { jq "$2" "$1" >"$tmp/changed" && cat "$tmp/changed" >"$1"; }
words_case() {
  local name=$1 branch=$2 want=$3 cmds=$4 repo rc=0
  repo="$(mktemp -d "$tmp/words.XXXX")"
  (
    cd "$repo" || exit 99
    git init -q -b main
    git config user.email test@example.invalid
    git config user.name test
    mkdir -p data/categories data/tools ci deploy/apps/game deploy/envs/prod/game
    echo 'image: {repository: rarebit/game}' >deploy/apps/game/values.yaml
    pin "$old" >"$game"
    jq -n '{id: "city", name: "עיר", kind: "regular", lists: [
      {source: "Rarebit contributors", license: "MIT", words: ["חיפה", "צפת"]},
      {source: "Voted in by players", license: "MIT", words: ["כפר הים"]},
      {source: "Wikidata", license: "CC0-1.0", words: ["עכו"]}]}' >"$city"
    jq -n '{id: "food", name: "מאכל", kind: "regular", refuses: ["plant"], lists: [
      {source: "Rarebit contributors", license: "MIT", words: ["עוגה"]}]}' >data/categories/food.json
    echo '{"city": ["אי שם"]}' | jq . >"$refused"
    echo 'print()' >data/tools/check_data.py
    cp "$guard" ci/
    git add -A && git commit -qm base
    set -e
    eval "$cmds"
    git add -A && git commit -qm change --allow-empty
  ) >"$tmp/setup" 2>&1 || { bad "$name: setup failed: $(cat "$tmp/setup")"; return; }
  (cd "$repo" && bash "$guard" HEAD~1 "$branch") >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$want" ] && grep -qF -- "${5:-}" "$tmp/out"; then
    pass=$((pass + 1))
  else
    bad "$name: exit $rc, want $want with '${5:-}'"
    sed 's/^/    /' "$tmp/out" >&2
  fi
}
add='change "$city" ".lists[1].words += [\"תל הגמד\"]"'
words_case "words/voted: a word" words/voted 0 "$add" "words added to 1 file(s)"
words_case "words/voted: a word in a category's first voted list, and one turned down" words/voted 0 \
  "$add"'; change data/categories/food.json ".lists += [{source: \"Voted in by players\", license: \"MIT\", words: [\"קרמבו\"]}]"; change "$refused" ".city += [\"שום מקום\"] | .food = [\"נייר\"]"' "words added to 3 file(s)"
words_case "words/voted: the first refused word" words/voted 0 'git rm -q "$refused"; git commit -qm "none yet"; echo "{\"city\": [\"אי שם\"]}" | jq . >"$refused"'
words_case "words/voted: no list where main has none" words/voted 1 'change data/categories/food.json ".lists[0].words += [\"קרמבו\"]"' "may only get more words"
# Everything else is refused, whatever comes with it
for c in \
  'an image tag|pin "$new" >"$game"|is not a word list' \
  'a script|echo "exit 0" >ci/promotion-guard.sh|is not a word list' \
  'a workflow|mkdir -p .github/workflows; echo x >.github/workflows/x.yml|is not a word list' \
  'the checks of the word lists|echo "exit()" >data/tools/check_data.py|is not a word list' \
  'a new category|jq ".id = \"nowhere\"" "$city" >data/categories/nowhere.json|is new, deleted' \
  'a category file one level too deep|mkdir data/categories/x; cp "$city" data/categories/x/city.json|is not a word list' \
  'a deleted category|git rm -q data/categories/food.json|is new, deleted' \
  'a deleted refused file|git rm -q "$refused"|is new, deleted' \
  'a renamed category|git mv data/categories/food.json data/categories/meal.json|is new, deleted' \
  'a symlink to a list|cp data/categories/food.json data/food.txt; git add data/food.txt; git commit -qm target; ln -sf ../food.txt data/categories/food.json|not a regular file' \
  'an executable list|git update-index --chmod=+x data/categories/food.json; chmod +x data/categories/food.json|not a regular file'; do
  IFS='|' read -r what cmds text <<<"$c"
  words_case "words/voted: a word and $what" words/voted 1 "$add; $cmds" "$text"
done
for c in \
  'a word taken off the voted list|.lists[1].words = ["תל הגמד"]' \
  'a word taken off another list|.lists[0].words = ["חיפה"] | .lists[1].words += ["תל הגמד"]' \
  'a word added to another list|.lists[0].words += ["תל הגמד"]' \
  'the voted list taken out|del(.lists[1])' \
  'another list taken out|del(.lists[2]) | .lists[1].words += ["תל הגמד"]' \
  'a second voted list|.lists += [{source: "Voted in by players", license: "MIT", words: ["תל הגמד"]}]' \
  'a changed name|.name = "כפר" | .lists[1].words += ["תל הגמד"]' \
  'a changed license|.lists[1].license = "CC0-1.0"' \
  'another list with a changed license|.lists[2].license = "MIT"' \
  'a field more on the list|.lists[1].url = "https://example.invalid"' \
  'a field more|.refuses = ["food"]' \
  'a word that is an object|.lists[1].words += [{}]' \
  'a word in Latin letters|.lists[1].words += ["city"]' \
  'a word with a newline|.lists[1].words += ["תל הגמד\n"]' \
  'a word with a mark for the direction of text|.lists[1].words += ["תל\u202eהגמד"]'; do
  IFS='|' read -r what program <<<"$c"
  export program
  words_case "words/voted: $what" words/voted 1 'change "$city" "$program"' "may only get more words"
done
words_case "words/voted: a key written twice" words/voted 1 'sed -i "s/^  \"name\": .*/  \"name\": \"כפר\",\n&/" "$city"' "is not written as"
words_case "words/voted: JSON on one line" words/voted 1 'jq -c ".lists[1].words += [\"תל הגמד\"]" "$city" >"$tmp/line"; cat "$tmp/line" >"$city"' "is not written as"
words_case "words/voted: not JSON" words/voted 1 'echo x >>"$city"' "is not written as"
words_case "words/voted: an empty file" words/voted 1 ': >"$city"' "is not written as"
words_case "words/voted: another document before a list that only got a word" words/voted 1 \
  "$add"'; cp "$city" "$tmp/good"; change "$city" ".name = \"כפר\" | .lists = []"; cat "$tmp/good" >>"$city"' "is not written as"
words_case "words/voted: another document before the refused words" words/voted 1 \
  'cp "$refused" "$tmp/good"; echo "{}" >"$refused"; jq ".city += [\"שום מקום\"]" "$tmp/good" >>"$refused"' "is not written as"
for c in \
  'a refused word taken out|.city = ["שום מקום"]' \
  'a refused category taken out|{food: ["נייר"]}' \
  'a refused category that is not one|.nowhere = ["נייר"]' \
  'a refused category with a path for a name|.["../tools/check_data"] = ["נייר"]' \
  'a refused category with no words|.food = []' \
  'a refused word that is not one|.food = [7]' \
  'a list for a refused file|[]'; do
  IFS='|' read -r what program <<<"$c"
  export program
  words_case "words/voted: $what" words/voted 1 'change "$refused" "$program"' "may only get more words, of categories there are"
done
words_case "words/voted: nothing changed" words/voted 2 ':'
# From any other branch, today's rule: image tags only
for branch in promote/main-1234567 words/voted2 words/votedx main "" WORDS/VOTED "words/voted "; do
  words_case "a word from the branch '$branch'" "$branch" 1 "$add" "is not an image-tags file"
done
words_case "an image tag from a promotion's branch" promote/main-1234567 0 'pin "$new" >"$game"' "image-tags file(s)"
words_case "an image tag alone from words/voted" words/voted 1 'pin "$new" >"$game"' "is not a word list"
rc=0
bash "$guard" no-such-commit words/voted >/dev/null 2>&1 || rc=$?
if [ "$rc" = 2 ]; then pass=$((pass + 1)); else bad "words/voted, an unknown base: exit $rc, want 2"; fi

# --stdin: the paths ci/promote.sh reads from GitHub's compare, one per line, checked in the repository it runs in.
repo="$(mktemp -d "$tmp/stdin.XXXX")"
(cd "$repo" && git init -q -b main && mkdir -p deploy/apps/game deploy/apps/web) >/dev/null 2>&1
stdin_case() { # stdin_case <name> <expected exit> <paths>
  local rc=0
  (cd "$repo" && printf '%s' "$3" | bash "$guard" --stdin) >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$2" ]; then pass=$((pass + 1)); else bad "--stdin, $1: exit $rc, want $2"; sed 's/^/    /' "$tmp/out" >&2; fi
}
stdin_case "two image tags" 0 $'deploy/envs/prod/game/image-tags.yaml\ndeploy/envs/prod/web/image-tags.yaml\n'
stdin_case "an image tag and the guard itself" 1 $'deploy/envs/prod/game/image-tags.yaml\nci/promotion-guard.sh\n'
stdin_case "a renamed file's old name outside the lane" 1 $'deploy/envs/prod/game/image-tags.yaml\ndeploy/envs/prod/game/values.yaml\n'
stdin_case "a service not in deploy/apps" 1 $'deploy/envs/prod/evil/image-tags.yaml\n'
stdin_case "nothing" 2 ''
stdin_case "an empty line" 2 $'\n'

# --file: the deploy check's use, on one file (no repository needed)
file_case() { # file_case <name> <expected exit> <file>
  local rc=0
  bash "$guard" --file "$3" >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$2" ]; then pass=$((pass + 1)); else bad "--file, $1: exit $rc, want $2"; sed 's/^/    /' "$tmp/out" >&2; fi
}
(echo "# promoted"; pin "$new") >"$tmp/good.yaml"
(echo "<<: {replicas: 9}"; pin "$new") >"$tmp/merge.yaml"
ln -s good.yaml "$tmp/link.yaml"
file_case "a pin" 0 "$tmp/good.yaml"
file_case "a merge key" 1 "$tmp/merge.yaml"
file_case "a symlink to a pin" 1 "$tmp/link.yaml"
file_case "no such file" 1 "$tmp/none.yaml"

echo "promotion-guard tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
