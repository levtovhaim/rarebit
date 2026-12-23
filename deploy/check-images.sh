#!/usr/bin/env bash
# Checks that a cluster can pull every image of ours an environment pins, before anything starts (ADR 0185): each
# service in deploy/apps that runs one of our images has a pin in deploy/envs/<env>/<service>/image-tags.yaml, and
# GitHub's container registry serves that digest to anyone. The clusters have no registry login, so an image in a
# private package counts as missing.
#
#   bash deploy/check-images.sh <env>
#
# Read-only, with no login. Prints each image, or what's wrong with it. Exits 0 when all are there, 1 when one
# isn't, 2 on bad input. Needs curl, jq and mikefarah yq v4.
set -euo pipefail

die() {
  printf 'check-images: %s\n' "$*" >&2
  exit 2
}

root="${RAREBIT_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
[ $# -eq 1 ] || die "usage: bash deploy/check-images.sh <env>"
env=$1
[[ $env =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ && -d "$root/deploy/envs/$env" ]] || die "no environment '$env' in deploy/envs"
for tool in curl jq yq; do command -v "$tool" >/dev/null || die "needs $tool (mise install)"; done

# served <image> <digest>: 0 when anyone can pull it; otherwise prints why not
served() {
  local repo="levtovhaim/rarebit/$1" token status
  token="$(curl -sS --retry 3 --max-time 20 "https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull" | jq -r '.token // empty')" || token=""
  if [ -z "$token" ]; then
    echo "ghcr.io/$repo gives no access without a login: the package is private, or doesn't exist (docs/runbooks/images.md)"
    return 1
  fi
  status="$(curl -sS --retry 3 --max-time 20 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/$repo/manifests/$2")" || status="no answer"
  [ "$status" = 200 ] || {
    echo "ghcr.io/$repo@$2 isn't there (HTTP $status): merge a newer promotion (docs/runbooks/images.md)"
    return 1
  }
}

# Every service in deploy/apps that runs one of our images (ci/services.sh, ADR 0102). A new service has no pin
# until main's first build of it is promoted (ADR 0084).
deployed="$(RAREBIT_REPO_ROOT="$root" bash "$root/ci/services.sh" deployed)" || die "couldn't list the services (ci/services.sh)"
[ -n "$deployed" ] || die "no service in deploy/apps runs one of our images"
bad=0
while read -r svc img; do
  tag="$(yq '.image.tag // ""' "$root/deploy/envs/$env/$svc/image-tags.yaml" 2>/dev/null || true)"
  if ! [[ $tag =~ ^main-[0-9a-f]{7}@(sha256:[0-9a-f]{64})$ ]]; then
    printf '  %s: deploy/envs/%s/%s/image-tags.yaml pins no main-<sha7>@sha256 image (a new service: merge its promotion first)\n' "$svc" "$env" "$svc" >&2
    bad=1
  elif why="$(served "$img" "${BASH_REMATCH[1]}" </dev/null)"; then # </dev/null: the loop's stdin is the list
    printf '  %s: rarebit/%s:%s\n' "$svc" "$img" "$tag"
  else
    printf '  %s: %s\n' "$svc" "$why" >&2
    bad=1
  fi
done <<<"$deployed"
exit "$bad"
