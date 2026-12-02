#!/usr/bin/env bash
# Publishes a pull request's preview state once its images are pushed (ADR 0082), from ci.yml's preview job.
#
#   bash ci/preview-state.sh <digests dir>
#
# Environment: GH_TOKEN (the job's GITHUB_TOKEN: contents and pull requests, write), GITHUB_REPOSITORY,
# PR_NUMBER, HEAD_SHA (the commit the images were built from: the pull request's head).
#
# 1. Reads the digests the push jobs left (<dir>/<image>: <tag>@sha256:<digest>) for every image a preview runs
#    (ci/services.sh preview-images: those of the services in deploy/apps), and checks each one is this pull
#    request's, from this commit: pr-<n>-<sha7>@sha256:<64 hex>.
# 2. Writes pr-<n>.yaml on the previews branch (made the first time, with no history of main's): the commit and
#    the images. The previews ApplicationSets read it (deploy/argocd/apps/previews.yaml); until it exists, or
#    while it names an older commit, the preview runs what it names, never images that aren't pushed yet.
# 3. The first time only, labels the pull request preview, which asks for the preview. Later pushes leave the
#    label as it is: a person who removed it ended the preview, and a push doesn't bring it back.
set -euo pipefail

die() {
  printf 'preview-state: %s\n' "$*" >&2
  exit 2
}

[ $# -eq 1 ] || die "usage: bash ci/preview-state.sh <digests dir>"
dir=$1
[[ ${PR_NUMBER:-} =~ ^[1-9][0-9]{0,6}$ ]] || die "PR_NUMBER isn't a pull request number"
[[ ${HEAD_SHA:-} =~ ^[0-9a-f]{40}$ ]] || die "HEAD_SHA isn't a commit"
[[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY isn't owner/name"
repo=$GITHUB_REPOSITORY
branch=previews
file="pr-$PR_NUMBER.yaml"
sha7=${HEAD_SHA:0:7}

# 1. The images, one per image a preview runs (the migrate Job runs the validator's).
want="$(bash "$(dirname "$0")/services.sh" preview-images)" || die "couldn't list the images a preview runs"
[ -n "$want" ] || die "no service in deploy/apps runs one of our images"
images=""
for svc in $want; do
  [ -f "$dir/$svc" ] || die "no digest for $svc: a preview needs every image it runs ($(paste -sd' ' <<<"$want"))"
  ref="$(tr -d '[:space:]' <"$dir/$svc")"
  [[ $ref =~ ^pr-$PR_NUMBER-$sha7@sha256:[0-9a-f]{64}$ ]] || die "$svc's image isn't pr-$PR_NUMBER-$sha7 by digest: $ref"
  images+="    $svc: $ref"$'\n'
done
content="# Written by CI (ci/preview-state.sh) after the images were pushed: the preview of pull request #$PR_NUMBER runs
# this commit, with these images (ADR 0082).
preview:
  sha: $HEAD_SHA
  images:
$images"

# 2. The branch, once: a commit with no parent, holding only a README.
if ! gh api "repos/$repo/branches/$branch" --silent 2>/dev/null; then
  readme="The previews' state (ADR 0082): one file per pull request, written by CI. Not code: never merge it."
  tree="$(jq -n --arg r "$readme" '{tree: [{path: "README.md", mode: "100644", type: "blob", content: $r}]}' |
    gh api "repos/$repo/git/trees" --input - --jq .sha)"
  commit="$(jq -n --arg t "$tree" '{message: "chore: the previews state branch (ADR 0082)", tree: $t, parents: []}' |
    gh api "repos/$repo/git/commits" --input - --jq .sha)"
  # Another pull request's job may have made it meanwhile: then theirs stays.
  jq -n --arg s "$commit" --arg r "refs/heads/$branch" '{ref: $r, sha: $s}' |
    gh api "repos/$repo/git/refs" --input - --silent 2>/dev/null ||
    gh api "repos/$repo/branches/$branch" --silent || die "couldn't make the $branch branch"
fi

# The file, with a few tries: two pull requests' jobs writing at once race for the branch's head.
existed=false
for try in 1 2 3 4 5; do
  # A missing file is a 404, whose body gh still prints: the call's status and a blob's 40 hex digits decide.
  if current="$(gh api "repos/$repo/contents/$file?ref=$branch" --jq .sha 2>/dev/null)" && [[ $current =~ ^[0-9a-f]{40}$ ]]; then
    existed=true
  else
    current=""
  fi
  body="$(jq -n --arg m "chore: preview of #$PR_NUMBER at $sha7" --arg c "$(printf '%s' "$content" | base64 -w0)" \
    --arg b "$branch" --arg s "$current" '{message: $m, content: $c, branch: $b} + (if $s == "" then {} else {sha: $s} end)')"
  if gh api -X PUT "repos/$repo/contents/$file" --input - --silent <<<"$body"; then
    printf 'preview-state: %s on %s: commit %s\n' "$file" "$branch" "$sha7"
    break
  fi
  [ "$try" = 5 ] && die "couldn't write $file on $branch"
  sleep $((try * 2))
done

# 3. The label, the first time.
if [ "$existed" = false ]; then
  jq -n '{labels: ["preview"]}' | gh api "repos/$repo/issues/$PR_NUMBER/labels" --input - --silent
  printf 'preview-state: labeled #%s preview\n' "$PR_NUMBER"
fi
