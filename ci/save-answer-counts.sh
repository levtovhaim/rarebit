#!/usr/bin/env bash
# Saves how often each word was answered on the branch answer-counts (ADR 0192), from
# .github/workflows/answer-counts.yml: the counts outlive the server's disk, and nobody's computer has to be on.
#
#   bash ci/save-answer-counts.sh
#
# Environment: COUNTS_URL (https://<domain>/answer-counts.json), MAKE_BRANCH (true: make the branch when it isn't there),
# GITHUB_REPOSITORY, and GH_TOKEN for gh (the job's GITHUB_TOKEN: contents, write).
#
# 1. Reads the counts of the last three months, and refuses anything that isn't exactly that: the file comes from the
#    internet, and what's saved is public for good.
# 2. Makes the branch the first time, with no history of main's: only in a run a person started. A branch that's gone
#    in a scheduled run was deleted, with the only copy of the older counts, so the run fails instead of starting over.
# 3. Writes each month that changed to <month>/<database>.json. A saved count never goes down: a word that left the
#    lists, or a database that lost rows, keeps what was counted. A new database has a new name, so its counts go
#    beside the old one's.
#
# A run that fails saves nothing it didn't finish, and the next one catches up.
set -euo pipefail

die() {
  printf 'save-answer-counts: %s\n' "$*" >&2
  exit 1
}

[[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY isn't owner/name"
[[ ${COUNTS_URL:-} =~ ^https://[a-z0-9.-]+/answer-counts\.json$ ]] || die "COUNTS_URL isn't https://<domain>/answer-counts.json"
repo=$GITHUB_REPOSITORY
branch=answer-counts
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. The counts. 5 MB is twice three months in which every word of the lists was answered.
curl -fsS --proto '=https' --connect-timeout 10 --max-time 60 --max-filesize 5000000 --retry 3 --retry-all-errors \
  -H 'Accept: application/json' -o "$tmp/counts.json" "$COUNTS_URL" || die "couldn't read $COUNTS_URL"
# \A and \z, not ^ and $: those also match beside a newline, and a month becomes a file's path. A word's key is
# Hebrew letters, a-z and 0-9 (native/hebrew-normalize/README.md).
jq -es '
  def each(key; value): type == "object" and (to_entries | all(.[]; (.key | key) and (.value | value)));
  def count: type == "number" and . == floor and . >= 1 and . <= 1000000000;
  def words: each(test("\\A[א-תa-z0-9]{1,128}\\z"); count);
  def categories: each(test("\\A[a-z][a-z0-9_-]{0,63}\\z"); words);
  def months: each(test("\\A20[0-9]{2}-(0[1-9]|1[0-2])\\z"); categories) and length <= 3;
  def database: type == "string" and test("\\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\z");
  length == 1 and (.[0] | type == "object" and keys == ["database", "months"] and (.database | database) and (.months | months))' \
  "$tmp/counts.json" >/dev/null 2>"$tmp/why" || die "what $COUNTS_URL serves isn't the counts: nothing saved $(head -c 300 "$tmp/why")"
database="$(jq -r .database "$tmp/counts.json")"
months="$(jq -r '.months | keys[]' "$tmp/counts.json")"
if [ -z "$months" ]; then
  echo "save-answer-counts: no answers in the last three months: nothing to save"
  exit 0
fi

# 2. The branch, once: a commit with no parent, holding only a README. The list of refs says whether it's there; an
# error is never taken for "not there".
there="$(gh api "repos/$repo/git/matching-refs/heads/$branch" --jq "[.[] | select(.ref == \"refs/heads/$branch\")] | length")" ||
  die "couldn't look for the branch $branch"
if [ "$there" = 0 ]; then
  [ "${MAKE_BRANCH:-}" = true ] || die "the branch $branch isn't there: if it was deleted, put it back (docs/runbooks/validator.md#answercountsnotsaved); to make it, start this workflow by hand"
  readme="# How often each word was answered

Written by a scheduled job (.github/workflows/answer-counts.yml on main, ADR 0192). Not code: never merge it.

<month>/<database>.json holds, per category, how many valid answers of that month (UTC) matched each word of the
lists. A word is written as the game compares it: no niqqud, spaces or final letters. Nothing here says who answered,
in which room, or at what hour; the history shows the day, since only days that are over are counted. A month's total
is the sum of its files: a new database starts a file of its own."
  tree="$(jq -n --arg r "$readme" '{tree: [{path: "README.md", mode: "100644", type: "blob", content: ($r + "\n")}]}' |
    gh api "repos/$repo/git/trees" --input - --jq .sha)" || die "couldn't make the branch $branch"
  commit="$(jq -n --arg t "$tree" '{message: "chore: the branch of the answer counts (ADR 0192)", tree: $t, parents: []}' |
    gh api "repos/$repo/git/commits" --input - --jq .sha)" || die "couldn't make the branch $branch"
  jq -n --arg s "$commit" --arg r "refs/heads/$branch" '{ref: $r, sha: $s}' |
    gh api "repos/$repo/git/refs" --input - --silent || die "couldn't make the branch $branch"
fi

# 3. The months that changed. One list of the branch's files: a file that isn't in it doesn't exist.
gh api "repos/$repo/git/trees/$branch?recursive=1" >"$tmp/tree.json" || die "couldn't list the branch $branch"
[ "$(jq -r .truncated "$tmp/tree.json")" = false ] || die "the list of the branch's files is cut short"
for month in $months; do
  file="$month/$database.json"
  sha="$(jq -r --arg p "$file" '[.tree[] | select(.path == $p and .type == "blob") | .sha] | first // ""' "$tmp/tree.json")"
  printf '{}\n' >"$tmp/saved.json"
  # A database is made with a server. Ten in a month isn't that: it's something else answering for it.
  others="$(jq --arg p "$month/" '[.tree[] | select(.type == "blob" and (.path | startswith($p)))] | length' "$tmp/tree.json")"
  [ -n "$sha" ] || [ "$others" -lt 10 ] || die "$month already has the counts of $others databases: not saving another's"
  if [ -n "$sha" ]; then
    gh api -H 'Accept: application/vnd.github.raw+json' "repos/$repo/git/blobs/$sha" >"$tmp/saved.json" ||
      die "couldn't read $file on $branch"
  fi
  jq -S --arg m "$month" --slurpfile saved "$tmp/saved.json" '
    reduce (.months[$m] | to_entries[]) as $c ($saved[0];
      reduce ($c.value | to_entries[]) as $w (.;
        .[$c.key][$w.key] = ([.[$c.key][$w.key] // 0, $w.value] | max)))' "$tmp/counts.json" >"$tmp/new.json" ||
    die "couldn't add the counts to $file"
  if jq -e --slurpfile saved "$tmp/saved.json" '. == $saved[0]' "$tmp/new.json" >/dev/null; then
    echo "save-answer-counts: $file: nothing new"
    continue
  fi
  # The file's own sha: if anything else wrote it meanwhile, GitHub refuses this, and the next run starts from that.
  jq -n --arg m "data: the answer counts of $month" --rawfile c "$tmp/new.json" --arg b "$branch" --arg s "$sha" \
    '{message: $m, content: ($c | @base64), branch: $b} + (if $s == "" then {} else {sha: $s} end)' |
    gh api -X PUT "repos/$repo/contents/$file" --input - --silent || die "couldn't write $file on $branch"
  echo "save-answer-counts: $file: $(jq '[.[] | add] | add' "$tmp/new.json") answers, $(jq '[.[] | length] | add' "$tmp/new.json") words"
done
