#!/usr/bin/env bash
# Break-glass: builds the service images from a main commit on this machine, pushes them to GitHub's container
# registry as main-<sha7>, and writes each one's tag and digest into deploy/envs/<env>/<service>/image-tags.yaml.
#
#   bash deploy/push-images.sh <env> [<commit on origin/main>]   (default: origin/main)
#
# CI does this on every merge that changes an image (ADRs 0061, 0084, 0185). This is for when CI can't. It publishes
# images, so a person runs it
# (docs/runbooks/images.md). Main images come only from commits on origin/main, built in a clean checkout of that
# commit, so the tag always names what was built.
# Needs: docker, git, make, curl, jq, yq, and gh logged in with the right to write packages, which its usual login
# doesn't have: gh auth refresh --scopes write:packages (and --remove-scopes write:packages afterwards).
set -euo pipefail

die() {
  printf 'push-images: %s\n' "$*" >&2
  exit 2
}

env="${1:-}"
ref="${2:-origin/main}"
[[ $env =~ ^[a-z0-9-]+$ ]] || die "usage: push-images.sh <env> [<commit on origin/main>]"
owner=levtovhaim
registry="ghcr.io/$owner"
root="$(git rev-parse --show-toplevel)"
[ -d "$root/deploy/envs/$env" ] || die "no deploy/envs/$env"
for tool in docker make curl jq yq gh; do command -v "$tool" >/dev/null || die "needs $tool"; done

git -C "$root" fetch -q origin main
commit="$(git -C "$root" rev-parse --verify "$ref^{commit}")" || die "no commit $ref"
git -C "$root" merge-base --is-ancestor "$commit" origin/main || die "$ref isn't on origin/main: main images come only from main commits"
sha="${commit:0:7}"

# A clean checkout of exactly that commit, outside the repo, removed at the end
build="$(mktemp -d)"
trap 'git -C "$root" worktree remove --force "$build/src" >/dev/null 2>&1 || true; rm -rf "$build"' EXIT
git -C "$root" worktree add -q --detach "$build/src" "$commit"

# The registry login goes into a Docker config of its own in $build, removed with it at the end, and through files
# and stdin, never a command line. Builds keep the user's own config, so their builders and cache.
login="$build/docker-login"
mkdir -m 700 "$login"
user="$(gh api user --jq .login)" || die "gh isn't logged in"
# Written, not `docker login`: with an empty config that would put the token in the system's credential store, if it
# has one, where it would outlive this script.
(umask 077 && gh auth token | tr -d '\n' | jq -Rsc --arg u "$user" '{auths: {"ghcr.io": {auth: ($u + ":" + . | @base64)}}}' >"$login/config.json")
(umask 077 && printf 'user = "%s:%s"\n' "$user" "$(gh auth token)" >"$login/user")

# tag_status <image>: the registry's answer for this commit's tag, an HTTP status
tag_status() {
  local repo="$owner/rarebit/$1" token
  token="$(curl -sS --max-time 30 -K "$login/user" "https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull,push" | jq -r '.token // empty')"
  (umask 077 && printf 'header = "Authorization: Bearer %s"\n' "$token" >"$login/bearer")
  curl -sS --max-time 30 -K "$login/bearer" -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/$repo/manifests/main-$sha"
}

# Each image the services in deploy/apps run, as that commit has them (ci/services.sh, ADR 0102)
images="$(bash "$build/src/ci/services.sh" preview-images)" || die "couldn't list the images at $sha"
deployed="$(bash "$build/src/ci/services.sh" deployed)" || die "couldn't list the services at $sha"
for svc in $images; do
  # The services that run this image: the migrate Job runs the validator's own (render.sh checks it).
  mapfile -t users < <(awk -v image="$svc" '$2 == image { print $1 }' <<<"$deployed")
  # A re-run, after a failure part way: what this script already pushed and pinned is kept.
  pinned="$(yq '.image.tag // ""' "$root/deploy/envs/$env/${users[0]}/image-tags.yaml" 2>/dev/null || true)"
  if [[ $pinned =~ ^main-$sha@(sha256:[0-9a-f]{64})$ ]]; then
    digest="${BASH_REMATCH[1]}"
    echo "kept $registry/rarebit/$svc@$digest (pinned in $env already)"
  else
    # A tag someone else pushed isn't pushed over, and isn't trusted either: any job that may write packages can
    # move one. CI's own digest is in its run's summary and in the promotion pull request.
    status="$(tag_status "$svc")"
    [ "$status" != 200 ] || die "$registry/rarebit/$svc:main-$sha exists already: take its digest from main's CI run, not from here (docs/runbooks/images.md)"
    [ "$status" = 404 ] || die "ghcr.io answered $status for rarebit/$svc:main-$sha: does gh's login have write:packages?"
    local_image="rarebit-$svc:main-$sha"
    remote="$registry/rarebit/$svc:main-$sha"
    var="$(tr '[:lower:]' '[:upper:]' <<<"$svc")_IMAGE"
    make -C "$build/src" "$svc-image" "$var=$local_image"
    docker tag "$local_image" "$remote"
    DOCKER_CONFIG="$login" docker push -q "$remote"
    digest="$(docker image inspect "$remote" --format '{{range .RepoDigests}}{{println .}}{{end}}' |
      grep -m1 "^$registry/rarebit/$svc@" | cut -d@ -f2)"
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "no digest for $remote"
    echo "pushed $remote@$digest"
  fi
  for user in "${users[@]}"; do
    mkdir -p "$root/deploy/envs/$env/$user"
    printf '# Written by deploy/push-images.sh: %s, built from %s.\nimage:\n  tag: main-%s@%s\n' \
      "$user" "$commit" "$sha" "$digest" >"$root/deploy/envs/$env/$user/image-tags.yaml"
  done
done
