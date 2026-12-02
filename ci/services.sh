#!/usr/bin/env bash
# The services, as the repository's folders say (ADR 0102): what CI, kind and prod's scripts build, deploy and
# check, without a list of names to keep up to date by hand.
#
#   bash ci/services.sh images           the services CI builds an image of: each apps/<name>/Dockerfile
#   bash ci/services.sh deployed         "<service> <image>" for each service in deploy/apps that runs one of our
#                                        images (rarebit/<image>, no registry of its own): validator-migrate runs
#                                        the validator's
#   bash ci/services.sh preview-images   the images a preview runs: those of the deployed services
#
# One per line, sorted. Run it from anywhere in the repository; needs mikefarah yq v4.
set -euo pipefail

die() {
  printf 'services: %s\n' "$*" >&2
  exit 2
}

# The checkout whose folders it reads: the one it sits in, or RAREBIT_REPO_ROOT. CI's preview job runs the base
# branch's copy of this script from outside the checkout, on the pull request's own deploy/apps (ci.yml).
root="${RAREBIT_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
[ -d "$root/deploy/apps" ] || die "no deploy/apps in $root"
name_re='^[a-z][a-z0-9]*(-[a-z0-9]+)*$'

images() {
  local f name
  for f in "$root"/apps/*/Dockerfile; do
    [ -f "$f" ] || continue
    name="$(basename "$(dirname "$f")")"
    [[ $name =~ $name_re ]] || die "apps/$name isn't a service name"
    echo "$name"
  done | sort
}

deployed() {
  local f svc repo
  for f in "$root"/deploy/apps/*/values.yaml; do
    [ -f "$f" ] || continue
    svc="$(basename "$(dirname "$f")")"
    [[ $svc =~ $name_re ]] || die "deploy/apps/$svc isn't a service name"
    [ -z "$(yq '.image.registry // ""' "$f")" ] || continue # an upstream image (redis)
    repo="$(yq '.image.repository // ""' "$f")"
    [[ $repo == rarebit/* && ${repo#rarebit/} =~ $name_re ]] ||
      die "deploy/apps/$svc: image.repository isn't rarebit/<image>: '$repo'"
    echo "$svc ${repo#rarebit/}"
  done | sort
}

[ $# -eq 1 ] || die "usage: bash ci/services.sh images | deployed | preview-images"
command -v yq >/dev/null || die "needs yq"
case "$1" in
  images) images ;;
  deployed) deployed ;;
  preview-images)
    out="$(deployed)"
    cut -d' ' -f2 <<<"$out" | sort -u | grep . || true
    ;;
  *) die "unknown list '$1': images, deployed or preview-images" ;;
esac
