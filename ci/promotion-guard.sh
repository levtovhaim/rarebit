#!/usr/bin/env bash
# A promotion pull request changes image tags and nothing else (ADR 0084).
#
#   bash promotion-guard.sh <base> [<branch>]  ci.yml's ci-ok job, on a pull request from a promote/ branch, from
#                                      words/voted, or opened by the promoter App, with the base commit's own copy of
#                                      this script; <branch> is the pull request's
#   bash ci/promotion-guard.sh --stdin the changed paths one per line on stdin: ci/promote.sh, from main's own copy,
#                                      on GitHub's compare of a promotion branch with main (paths only)
#   bash ci/promotion-guard.sh --file <path>  one file's content: the deploy check (deploy/test/render.sh), on every
#                                      environment's pins
#
# From the branch words/voted, and from no other, a pull request adds the words players voted in instead (ADR 0195,
# ci/propose-voted-words.sh), and changes no image tag: see words_only.
#
# The promoter GitHub App opens those pull requests and turns on auto-merge, the files they change have no code owner
# (.github/CODEOWNERS), and no approval is required: they merge once ci-ok passes. This keeps that lane narrow:
#   - every path the branch adds, changes, deletes or renames is a deploy/envs/<env>/<service>/image-tags.yaml for a
#     service in deploy/apps (an environment's add-ons are never one), and still exists;
#   - each holds image.tag and nothing else, a main build by digest: main-<sha7>@sha256:<64 hex>. The repository
#     isn't the file's to say (deploy/apps/<service> names it). The digest is the promoter App's to get right: main's
#     and pull requests' images share a package (ADR 0185), so no check here can tell whose build a digest is. The
#     check matches the file's text, not what a parser makes of it: yq -o=json drops a merge key (<<) that Helm
#     applies.
# ci-ok runs the BASE commit's copy, not the pull request's: the App may write any file but a workflow, so a branch
# that also rewrote this script, or ci-ok.sh, still fails here.
#
# Exits 0 when the change is a promotion (or adds words), 1 when it isn't (each reason printed), 2 on bad input.
set -euo pipefail

die() {
  printf 'promotion-guard: %s\n' "$*" >&2
  exit 2
}

# The whole file: comment lines in printable ASCII (a lone CR or a Unicode line break would end the comment for a
# YAML parser), then exactly these two lines, as ci/promote.sh and deploy/push-images.sh write them.
pin=$'^(#[ -~]*\n)*image:\n  tag: main-[0-9a-f]{7}@sha256:[0-9a-f]{64}\n$'

# pin_only <file>: a regular file (no symlink) that holds an image pin and nothing else
pin_only() {
  local LC_ALL=C text
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  # read succeeds only when it meets a NUL byte; without one it reads the whole file and fails at the end.
  if IFS= read -r -d '' text <"$1"; then return 1; fi
  [[ $text =~ $pin ]]
}

if [ "${1:-}" = --file ]; then
  [ $# -eq 2 ] || die "usage: bash ci/promotion-guard.sh --file <path>"
  pin_only "$2" && exit 0
  printf 'promotion-guard: %q must hold image.tag and nothing else, a main build by digest\n' "$2" >&2
  exit 1
fi

# What the branch words/voted may change (ADR 0195): words added to the list "Voted in by players" of a category file
# that main has, and words added to data/voted-words-refused.json. Nothing removed, no other field or list changed, no
# other file. Both sides are read from git, as regular files, and the new text must be one JSON document, as jq prints
# it: a key written twice, which one parser could read differently from another, isn't. Of two documents, the rules
# below would judge the last alone.
words_only() {
  local base=$1 n=0 bad=0 meta path old new status before="$work/before" after="$work/after"
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    n=$((n + 1))
    read -r old new _ _ status <<<"${meta#:}"
    if ! [[ $path =~ ^data/(categories/[a-z][a-z0-9-]*|voted-words-refused)\.json$ ]]; then
      printf 'promotion-guard: %q is not a word list: the branch words/voted adds words only\n' "$path" >&2
      bad=1
      continue
    fi
    if [ "$old $new $status" != "100644 100644 M" ] && [ "$path $old $new $status" != "data/voted-words-refused.json 000000 100644 A" ]; then
      printf 'promotion-guard: %q is new, deleted, or not a regular file: the branch words/voted adds words to the lists there are\n' "$path" >&2
      bad=1
      continue
    fi
    printf '{}\n' >"$before"
    if [ "$status" = M ]; then git show "$base:$path" >"$before" || die "couldn't read $path at $base"; fi
    git show "HEAD:$path" >"$after" || die "couldn't read $path"
    if ! jq -se 'length == 1' "$after" >/dev/null 2>&1 || ! jq . "$after" 2>/dev/null | cmp -s - "$after"; then
      printf 'promotion-guard: %q is not written as data/tools/check_data.py --fix writes it, one JSON document\n' "$path" >&2
      bad=1
    elif [ "$path" = data/voted-words-refused.json ]; then
      jq -e --slurpfile before "$before" --arg ids "$(git ls-tree --full-tree --name-only "$base" data/categories/)" "$words_jq"'
        . as $after | ($ids | split("\n") | map(ltrimstr("data/categories/") | rtrimstr(".json"))) as $known |
        type == "object" and all(to_entries[]; (.key | IN($known[])) and (.value | words)) and
        all($before[0] | to_entries[]; .value - ($after[.key] // []) == [])' "$after" >/dev/null 2>&1 || {
        printf 'promotion-guard: %q may only get more words, of categories there are\n' "$path" >&2
        bad=1
      }
    else
      jq -e --slurpfile before "$before" "$words_jq"'
        def voted: [.lists[] | select(.source == "Voted in by players")];
        def rest: .lists |= map(select(.source != "Voted in by players"));
        rest == ($before[0] | rest) and (voted | length) == 1 and
        (voted[0] | keys == ["license", "source", "words"] and .license == "MIT" and (.words | words)) and
        ($before[0] | [voted[].words[]]) - voted[0].words == []' "$after" >/dev/null 2>&1 || {
        printf 'promotion-guard: %q may only get more words, on its list "Voted in by players"\n' "$path" >&2
        bad=1
      }
    fi
  done < <(git diff --raw --no-abbrev --no-renames -z "$base" HEAD)
  # Fails closed: nothing to check is never a proposal.
  [ "$n" -gt 0 ] || die "no changed path to check"
  [ "$bad" = 0 ] && printf 'promotion-guard: words added to %d file(s), nothing else\n' "$n"
  return "$bad"
}
# A list of words: Hebrew letters, spaces, hyphens, geresh and gershayim (data/tools/check_data.py says the rest)
words_jq='def words: type == "array" and length > 0 and all(.[]; type == "string" and test("\\A[א-ת][א-ת \"\u0027׳״-]{1,59}\\z"));'

[ $# -eq 1 ] || { [ $# -eq 2 ] && [ "$1" != --stdin ]; } ||
  die "usage: bash ci/promotion-guard.sh <base> [<branch>] | --stdin | --file <path>"
root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "run it inside the repository"
if [ "${2:-}" = words/voted ]; then
  git rev-parse --verify --quiet "$1^{commit}" >/dev/null || die "no commit $1"
  command -v jq >/dev/null || die "needs jq"
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  words_only "$1" || exit 1
  exit 0
fi
contents=false
if [ "$1" = --stdin ]; then
  mapfile -t paths
else
  base=$1
  git rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "no commit $base"
  contents=true
  # Both sides of a rename count: -z keeps any name intact, --no-renames lists each side as its own path.
  mapfile -d '' paths < <(git diff --name-only --no-renames -z "$base" HEAD)
fi
# Fails closed: nothing to check is never a promotion.
[ "${#paths[@]}" -gt 0 ] && [ -n "${paths[*]}" ] || die "no changed path to check"

bad=0
for p in "${paths[@]}"; do
  if ! [[ $p =~ ^deploy/envs/([a-z0-9-]+)/([a-z0-9-]+)/image-tags\.yaml$ ]] ||
    [ "${BASH_REMATCH[2]}" = platform ] || [ ! -d "$root/deploy/apps/${BASH_REMATCH[2]}" ]; then
    printf 'promotion-guard: %q is not an image-tags file: a promotion changes image tags only\n' "$p" >&2
    bad=1
    continue
  fi
  [ "$contents" = true ] || continue
  if [ ! -e "$root/$p" ] && [ ! -L "$root/$p" ]; then
    printf 'promotion-guard: %q is deleted: a promotion changes a pin, never removes one\n' "$p" >&2
    bad=1
  elif ! pin_only "$root/$p"; then
    printf 'promotion-guard: %q must hold image.tag and nothing else, a main build by digest (main-<sha7>@sha256:<digest>), as ci/promote.sh writes it\n' "$p" >&2
    bad=1
  fi
done
[ "$bad" = 0 ] && printf 'promotion-guard: %d image-tags file(s), each a main build by digest, nothing else\n' "${#paths[@]}"
exit "$bad"
