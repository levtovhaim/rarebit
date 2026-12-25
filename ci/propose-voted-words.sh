#!/usr/bin/env bash
# Proposes the words players voted in for the word lists, in one pull request that a person reads and merges by hand
# (ADR 0195), from .github/workflows/voted-words.yml. Two jobs, so the promoter App's key is never in one that runs
# code from npm:
#
#   bash ci/propose-voted-words.sh collect <dir>   no credentials. Reads what the server publishes, adds the words to
#                                                  data/ (data/tools/voted_words.py says which), and leaves in <dir>
#                                                  the changed files, the server's answer, how many words wait, and
#                                                  the commit the branch was at
#   bash ci/propose-voted-words.sh propose <dir>   with the App's token. Checks those files as ci-ok will, puts them on
#                                                  the branch words/voted, and opens or updates its pull request
#
# propose writes the pull request's text itself, from the files it checked: no text comes from the job that ran code
# from npm. Of what that job hands over, the text takes only the games of each word, read as strictly as the server's
# answer was, and two numbers.
#
# Both run from the root of a checkout of main, which they change. Environment:
#   collect: VOTED_URL (https://<domain>/voted-words.json), FILTER (the game's filter, built: default
#            apps/game/dist/filter/filter.js), GITHUB_OUTPUT (gets changed=true or false)
#   propose: GITHUB_REPOSITORY, GH_TOKEN (contents and pull requests, write)
#
# It never merges, never turns on auto-merge and never forces a push: a commit someone made on the branch stays. The
# words on the branch are kept too, so a reviewer can correct one. propose stops before it writes anything when the
# branch isn't where collect read it (a reviewer's edit in between would be undone), and when the pull request has
# auto-merge on (words would merge that nobody read). A run that fails changes nothing it didn't finish, and the next
# one catches up.
set -euo pipefail

die() {
  printf 'propose-voted-words: %s\n' "$*" >&2
  exit 1
}

branch=words/voted
title="data: add words the players voted in"
[ $# -eq 2 ] || die "usage: bash ci/propose-voted-words.sh collect|propose <dir>"
dir=$2
[ -d data/categories ] && [ -f ci/promotion-guard.sh ] || die "run it from the repository's root"
[ -z "$(git status --porcelain -- data)" ] || die "data/ has changes of its own: run it on a clean checkout of main"
export PYTHONDONTWRITEBYTECODE=1
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

collect() {
  local heads from=none branch_dir=() path
  [[ ${VOTED_URL:-} =~ ^https://[a-z0-9.-]+/voted-words\.json$ ]] || die "VOTED_URL isn't https://<domain>/voted-words.json"
  # 50 kB is three times the longest answer: 200 words of 30 letters
  curl -fsS --proto '=https' --connect-timeout 10 --max-time 60 --max-filesize 50000 --retry 3 --retry-all-errors \
    -H 'Accept: application/json' -o "$tmp/voted.json" "$VOTED_URL" || die "couldn't read $VOTED_URL"

  # What the open proposal holds. An error is never taken for "no branch".
  heads="$(git ls-remote --heads origin "refs/heads/$branch")" || die "couldn't look for the branch $branch"
  if [ -n "$heads" ]; then
    git fetch --quiet --no-tags --depth=1 origin "refs/heads/$branch" || die "couldn't fetch the branch $branch"
    from="$(git rev-parse FETCH_HEAD)"
    mkdir -p "$tmp/branch/data/categories"
    for path in data/categories/*.json data/voted-words-refused.json; do
      [ -n "$(git ls-tree FETCH_HEAD -- "$path")" ] || continue
      git show "FETCH_HEAD:$path" >"$tmp/branch/$path" || die "couldn't read $path on $branch"
    done
    branch_dir=(--branch "$tmp/branch")
  fi

  python data/tools/voted_words.py add "$tmp/voted.json" --filter "${FILTER:-apps/game/dist/filter/filter.js}" \
    --left-out "$tmp/left-out.json" "${branch_dir[@]}" || die "nothing proposed"
  if [ -z "$(git status --porcelain -- data)" ]; then
    echo "propose-voted-words: no new word: nothing to propose"
    echo "changed=false" >>"${GITHUB_OUTPUT:-/dev/null}"
    return
  fi
  python data/tools/check_data.py || die "the lists with the new words don't pass the check: nothing proposed"
  mkdir -p "$dir/data/categories"
  while IFS= read -r -d '' path; do cp "$path" "$dir/$path"; done < <(git diff --name-only -z -- data)
  cp "$tmp/voted.json" "$tmp/left-out.json" "$dir/"
  printf '%s\n' "$from" >"$dir/branch"
  echo "changed=true" >>"${GITHUB_OUTPUT:-/dev/null}"
}

propose() {
  local repo path main files from head="" compare behind have want tree commit pull number
  [[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY isn't owner/name"
  repo=$GITHUB_REPOSITORY
  from="$(cat "$dir/branch" 2>/dev/null || true)"
  [[ $from =~ ^(none|[0-9a-f]{40})$ ]] || die "$dir doesn't say where the branch $branch was"

  # 1. The files, checked again: the job that made them ran code from npm. Main may have moved since, too: then the
  #    check fails, and the next run starts from there. The guard is the one ci-ok runs on the pull request.
  main="$(git rev-parse HEAD)"
  files="$(cd "$dir" && { find data ! -type d 2>/dev/null || true; } | LC_ALL=C sort)"
  [ -n "$files" ] || die "no changed file in $dir"
  while IFS= read -r path; do
    [[ $path =~ ^data/(categories/[a-z][a-z0-9-]*|voted-words-refused)\.json$ ]] && [ -f "$dir/$path" ] && [ ! -L "$dir/$path" ] ||
      die "$path isn't a file this proposes"
    cp "$dir/$path" "$path"
  done <<<"$files"
  python data/tools/check_data.py || die "the lists with the new words don't pass the check"
  git add -- data
  git -c user.name=voted-words -c user.email=voted-words@users.noreply.github.com commit --quiet -m "$title" ||
    die "$dir changes nothing"
  bash ci/promotion-guard.sh "$main" "$branch" || die "the change is more than added words"

  # 2. The pull request's text: the words these files add to main's.
  mkdir -p "$tmp/main/data/categories"
  while IFS= read -r path; do
    [[ $path != data/categories/* ]] || git show "$main:$path" >"$tmp/main/$path" || die "couldn't read main's $path"
  done <<<"$files"
  python data/tools/voted_words.py text "$dir/voted.json" --left-out "$dir/left-out.json" --main "$tmp/main" --body "$tmp/body.md" ||
    die "couldn't write the pull request's text"

  # 3. The pull request that's open, if any: nothing is written while GitHub may merge it by itself.
  pull="$(gh api "repos/$repo/pulls?state=open&base=main&head=${repo%%/*}:$branch" \
    --jq "[.[] | select(.head.ref == \"$branch\" and .head.repo.full_name == \"$repo\")] | first | if . then {number, body, by_hand: (has(\"auto_merge\") and .auto_merge == null)} else {} end")" ||
    die "couldn't look for the pull request"
  number="$(jq -r '.number // ""' <<<"$pull")"
  [ -z "$number" ] || [ "$(jq -r .by_hand <<<"$pull")" = true ] ||
    die "#$number has auto-merge on, and a person must read every word: turn it off. Nothing is written until then"

  # 4. The branch, where the first job read it: an edit made since would be undone. It's up to date when it changes the
  #    same files to the same content, whatever main changed elsewhere.
  head="$(gh api "repos/$repo/git/matching-refs/heads/$branch" --jq "[.[] | select(.ref == \"refs/heads/$branch\") | .object.sha] | first // \"\"")" ||
    die "couldn't look for the branch $branch"
  [ "${head:-none}" = "$from" ] ||
    die "the branch $branch was at $from when the words were collected, and is at ${head:-none} now: nothing is written, and the next run starts from there"
  want="$(while IFS= read -r path; do printf '%s %s\n' "$path" "$(git rev-parse "HEAD:$path")"; done <<<"$files" | LC_ALL=C sort)"
  have="" behind=0
  if [ -n "$head" ]; then
    compare="$(gh api "repos/$repo/compare/$main...$head" --jq '{behind: .behind_by, files: [.files[] | "\(.filename) \(.sha)"] | sort | join("\n")}')" ||
      die "couldn't compare $branch with main"
    have="$(jq -r .files <<<"$compare" | LC_ALL=C sort)"
    behind="$(jq -r .behind <<<"$compare")"
  fi
  if [ "$have" = "$want" ]; then
    echo "propose-voted-words: the branch $branch is up to date"
  else
    tree="$(while IFS= read -r path; do jq -n --arg p "$path" --rawfile c "$path" '{path: $p, mode: "100644", type: "blob", content: $c}'; done <<<"$files" |
      jq -s --arg b "$(git rev-parse "$main^{tree}")" '{base_tree: $b, tree: .}' | gh api "repos/$repo/git/trees" --input - --jq .sha)" ||
      die "couldn't write the files"
    [ "$tree" = "$(git rev-parse 'HEAD^{tree}')" ] || die "GitHub wrote other files than these"
    # On top of the branch, with main merged in when it has moved: never over a commit that's there
    commit="$(jq -n --arg m "$title" --arg t "$tree" --arg h "$head" --arg main "$main" --argjson behind "$behind" \
      '{message: $m, tree: $t, parents: (if $h == "" then [$main] elif $behind == 0 then [$h] else [$h, $main] end)}' |
      gh api "repos/$repo/git/commits" --input - --jq .sha)" || die "couldn't make the commit"
    if [ -z "$head" ]; then
      jq -n --arg r "refs/heads/$branch" --arg s "$commit" '{ref: $r, sha: $s}' |
        gh api "repos/$repo/git/refs" --input - --silent || die "couldn't make the branch $branch"
    else
      jq -n --arg s "$commit" '{sha: $s, force: false}' |
        gh api -X PATCH "repos/$repo/git/refs/heads/$branch" --input - --silent || die "couldn't move the branch $branch"
    fi
    echo "propose-voted-words: $branch is at $commit"
  fi

  # 5. Its pull request
  if [ -z "$number" ]; then
    jq -n --arg t "$title" --arg h "$branch" --rawfile b "$tmp/body.md" '{title: $t, head: $h, base: "main", body: $b}' |
      gh api "repos/$repo/pulls" --input - --jq '"propose-voted-words: opened \(.html_url)"' || die "couldn't open the pull request"
  elif jq -e --rawfile b "$tmp/body.md" '(.body // "" | gsub("\r"; "") | rtrimstr("\n")) == ($b | rtrimstr("\n"))' <<<"$pull" >/dev/null; then
    echo "propose-voted-words: #$number says the same already"
  else
    jq -n --rawfile b "$tmp/body.md" '{body: $b}' | gh api -X PATCH "repos/$repo/pulls/$number" --input - --silent ||
      die "couldn't update #$number"
    echo "propose-voted-words: updated #$number"
  fi
}

case $1 in
  collect) collect ;;
  propose) propose ;;
  *) die "usage: bash ci/propose-voted-words.sh collect|propose <dir>" ;;
esac
