#!/usr/bin/env bash
# Opens the promotion pull request after a main build (ADR 0084), from ci.yml's promote job.
#
#   bash ci/promote.sh <digests dir>      from the repository root, at the main commit that was built
#
# Environment: GH_TOKEN (the promoter GitHub App's token: contents and pull requests, write), GITHUB_REPOSITORY,
# MAIN_SHA (the commit the images were built from), REGISTRY_TOKEN (the job's own token: packages, read) and
# GITHUB_ACTOR.
#
# 1. Reads the digests the push jobs left (<dir>/<image>: main-<sha7>@sha256:<digest>) and, for each service in
#    deploy/apps that runs that image (the migrate Job runs the validator's), each environment whose images git
#    pins: deploy/envs/<env>/<service>/image-tags.yaml for every environment but kind (its bootstrap builds its
#    images) and preview (CI's state file names them). A new service's first pin makes the file (ADR 0102).
#    Each digest must be what main-<sha7> names in the registry: any job of the run can replace the files the push
#    jobs left, and pull requests' images are in the same packages (ADR 0185), but only a job that may write packages
#    can move a tag.
# 2. Starts a branch promote/main-<sha7> from the newest open promotion pull request, which carries what hasn't
#    merged yet, or else from main, and writes each file whose pin is older than this commit: a promotion never
#    moves an environment back, whichever build finishes first.
# 3. Opens the pull request, turns on auto-merge (squash), and closes the one it started from as superseded. ci-ok
#    then runs on it like on any pull request (the deploy check renders every environment with the new pins, and
#    ci/promotion-guard.sh keeps the branch to image-tags files), and it merges itself when ci-ok passes.
# Commits go through the contents API, so GitHub signs them as the App's.
set -euo pipefail

die() {
  printf 'promote: %s\n' "$*" >&2
  exit 2
}

[ $# -eq 1 ] || die "usage: bash ci/promote.sh <digests dir>"
dir=$1
[[ ${MAIN_SHA:-} =~ ^[0-9a-f]{40}$ ]] || die "MAIN_SHA isn't a commit"
[[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY isn't owner/name"
# The promoter App's own login: only pull requests it opened, from this repository, are promotions.
[[ ${PROMOTER_LOGIN:-} =~ ^[a-z0-9-]+\[bot\]$ ]] || die "PROMOTER_LOGIN isn't a GitHub App's bot login"
[ -d deploy/envs ] && [ -d deploy/apps ] || die "run it from the repository root"
repo=$GITHUB_REPOSITORY
owner=${repo%%/*}
sha7=${MAIN_SHA:0:7}
branch="promote/main-$sha7"

# lane_ok <commit>: every file main...<commit> adds, changes, deletes or renames is an image-tags file for a service
# in deploy/apps (ci/promotion-guard.sh --stdin, main's copy, from this checkout). Nothing outside the lane gets
# auto-merge or a successor; what each file holds is this script's own writing, and ci-ok checks it again.
lane_ok() {
  local files
  # Fails closed: a compare GitHub can't answer, or one that changes nothing, isn't a promotion.
  files="$(gh api "repos/$repo/compare/main...$1" --jq '.files[] | .filename, (.previous_filename // empty)')" || return 1
  [ -n "$files" ] || return 1
  bash ci/promotion-guard.sh --stdin <<<"$files"
}

# registry_digest <image>: the digest main-<sha7> names in the registry, from the bytes the registry serves. The token
# goes through files, never a command line.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
registry_digest() {
  local path="$owner/rarebit/$1" token status
  token="$(curl -sS --retry 3 --max-time 30 -K "$work/user" "https://ghcr.io/token?service=ghcr.io&scope=repository:$path:pull" |
    jq -r '.token // empty')" || token=""
  printf 'header = "Authorization: Bearer %s"\n' "$token" >"$work/login"
  status="$(curl -sS --retry 3 --max-time 30 -K "$work/login" -o "$work/manifest" -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/$path/manifests/main-$sha7")" || status="no answer"
  [ "$status" = 200 ] || { printf 'nothing (the registry answered %s)' "$status"; return 1; }
  printf 'sha256:%s' "$(sha256sum "$work/manifest" | cut -d' ' -f1)"
}
(umask 077 && printf 'user = "%s:%s"\n' "${GITHUB_ACTOR:-ci}" "${REGISTRY_TOKEN:?the job token that reads packages}" >"$work/user")

# 1. What to pin where: file -> image reference
declare -A pins=()
for f in "$dir"/*; do
  [ -f "$f" ] || continue
  image="$(basename "$f")"
  [[ $image =~ ^[a-z0-9-]+$ ]] || die "unexpected digest file name: $image"
  ref="$(tr -d '[:space:]' <"$f")"
  [[ $ref =~ ^main-$sha7@sha256:[0-9a-f]{64}$ ]] || die "$image's image isn't main-$sha7 by digest: $ref"
  held="$(registry_digest "$image")" || true
  [ "$held" = "${ref#*@}" ] ||
    die "$image: main-$sha7 is $held in the registry, not ${ref#*@}: the digest file was replaced, or the tag was moved (docs/runbooks/images.md)"
  for svc_dir in deploy/apps/*/; do
    svc="$(basename "$svc_dir")"
    [ "$(yq '.image.repository // ""' "$svc_dir/values.yaml")" = "rarebit/$image" ] || continue
    for env_dir in deploy/envs/*/; do
      env="$(basename "$env_dir")"
      case "$env" in kind | preview) continue ;; esac
      pins["deploy/envs/$env/$svc/image-tags.yaml"]=$ref
    done
  done
done
if [ "${#pins[@]}" = 0 ]; then
  echo "promote: no environment pins these images: nothing to promote"
  exit 0
fi
# The files it may write, checked before any branch exists: each an image-tags file of a service in deploy/apps.
printf '%s\n' "${!pins[@]}" | bash ci/promotion-guard.sh --stdin || die "a pin would land outside the promotion lane"

# The promotions open now: the App's own, from this repository's promote/main-* branches. A fork can name its branch
# the same (a sha7 is public as soon as it's on main), so the head is matched with its owner, and the author exactly.
mine=".user.login == \"$PROMOTER_LOGIN\" and .head.repo.full_name == \"$repo\" and (.head.ref | startswith(\"promote/main-\"))"

# A re-run of this job: the pull request is open already.
read -r existing existing_head < <(gh api "repos/$repo/pulls?state=open&head=$owner:$branch" \
  --jq "[.[] | select($mine)] | first // {} | \"\(.html_url // \"\") \(.head.sha // \"\")\"")
if [ -n "${existing:-}" ]; then
  lane_ok "$existing_head" || die "$existing changes more than image tags: no auto-merge"
  gh pr merge --repo "$repo" --auto --squash "$existing"
  printf 'promote: %s is open already, with auto-merge\n' "$existing"
  exit 0
fi

# 2. Where to start: the newest open promotion pull request, if it holds only image tags, or main.
read -r previous previous_head < <(gh api "repos/$repo/pulls?state=open&base=main&per_page=100" \
  --jq "[.[] | select($mine)] | sort_by(.number) | last // {} | \"\(.number // \"\") \(.head.sha // \"\")\"")
if [ -n "${previous_head:-}" ] && lane_ok "$previous_head"; then
  start=$previous_head
  printf 'promote: starting from #%s, still open\n' "$previous"
else
  [ -n "${previous_head:-}" ] && printf 'promote: #%s changes more than image tags: starting from main, and leaving it open\n' "$previous" >&2
  previous=""
  start="$(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha)"
fi
[[ $start =~ ^[0-9a-f]{40}$ ]] || die "no commit to start from"
jq -n --arg r "refs/heads/$branch" --arg s "$start" '{ref: $r, sha: $s}' | gh api "repos/$repo/git/refs" --input - --silent

changed=()
errors="$work/errors"
for tags in $(printf '%s\n' "${!pins[@]}" | sort); do
  ref=${pins[$tags]}
  # The file as the branch has it: its blob (to replace it) and its pin. The API wraps base64 at 60 columns. A
  # 404 is a service's first promotion in that environment, which makes the file; any other error stops here.
  blob="" current=""
  if found="$(gh api "repos/$repo/contents/$tags?ref=$branch" --jq '.sha + " " + (.content | gsub("\n"; ""))' 2>"$errors")"; then
    read -r blob encoded <<<"$found"
    [[ $blob =~ ^[0-9a-f]{40}$ ]] || die "couldn't read $tags on $branch"
    current="$(base64 -d <<<"$encoded" | yq '.image.tag // ""')"
  elif grep -q 'Not Found (HTTP 404)' "$errors"; then
    echo "promote: $tags is new: the service's first pin there"
  else
    die "couldn't read $tags on $branch: $(head -c 300 "$errors")"
  fi
  [ "$current" = "$ref" ] && continue
  # Only forward: the pinned build must be an ancestor of this one.
  if [[ $current =~ ^main-([0-9a-f]{7})@ ]]; then
    status="$(gh api "repos/$repo/compare/${BASH_REMATCH[1]}...$MAIN_SHA" --jq .status)"
    if [ "$status" != ahead ]; then
      printf 'promote: %s pins %s, not older than main-%s (%s): kept\n' "$tags" "$current" "$sha7" "$status"
      continue
    fi
  fi
  svc="$(basename "$(dirname "$tags")")"
  content="# Promoted by CI (ci/promote.sh, ADR 0084): $svc, built from $MAIN_SHA.
image:
  tag: $ref
"
  jq -n --arg m "chore: promote $svc to main-$sha7 in $(basename "$(dirname "$(dirname "$tags")")")" \
    --arg c "$(printf '%s' "$content" | base64 -w0)" --arg b "$branch" --arg s "$blob" \
    '{message: $m, content: $c, branch: $b} + (if $s == "" then {} else {sha: $s} end)' | gh api -X PUT "repos/$repo/contents/$tags" --input - --silent
  changed+=("$tags")
done

if [ "${#changed[@]}" = 0 ]; then
  gh api -X DELETE "repos/$repo/git/refs/heads/$branch" --silent
  echo "promote: every environment pins main-$sha7 or newer already: nothing to promote"
  exit 0
fi

# 3. The pull request, merged by itself once ci-ok passes.
envs="$(printf '%s\n' "${changed[@]}" | cut -d/ -f3 | sort -u | paste -sd, - | sed 's/,/, /g')"
# shellcheck disable=SC2016 # Markdown's backticks, printed as they are
body="Promotes main-$sha7 ($MAIN_SHA), built and scanned by CI, to $envs (ADR 0084):

$(for t in "${changed[@]}"; do printf -- '- `%s`: `%s`\n' "$t" "${pins[$t]}"; done)

${previous:+Supersedes #$previous, which it includes.
}Opened by ci/promote.sh. It merges by itself once ci-ok passes; Argo CD then rolls the environment out from git."
url="$(gh pr create --repo "$repo" --base main --head "$branch" --title "chore: promote main-$sha7 to $envs" --body "$body")"
lane_ok "$(gh api "repos/$repo/git/ref/heads/$branch" --jq .object.sha)" || die "$url changes more than image tags: no auto-merge"
gh pr merge --repo "$repo" --auto --squash "$url"
printf 'promote: %s, with auto-merge\n' "$url"
if [ -n "${previous:-}" ]; then
  gh pr close --repo "$repo" "$previous" --delete-branch --comment "Superseded by $url, which includes it."
fi
