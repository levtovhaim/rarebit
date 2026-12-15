#!/usr/bin/env bash
# The services, as the repository's folders say (ADR 0102): what CI, kind and prod's scripts build, deploy and
# check, without a list of names to keep up to date by hand.
#
#   bash ci/services.sh images           the services CI builds an image of: each apps/<name>/Dockerfile
#   bash ci/services.sh deployed         "<service> <image>" for each service in deploy/apps that runs one of our
#                                        images (rarebit/<image>, no registry of its own): validator-migrate runs
#                                        the validator's
#   bash ci/services.sh preview-images   the images a preview runs: those of the deployed services
#   bash ci/services.sh add-on-kinds <environment>
#                                        "<service> <kind>" for each object the shared chart renders only once an
#                                        add-on's CRDs are in: a ServiceMonitor, a ScaledObject (ADRs 0055, 0101)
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

# The values as Argo CD layers them (deploy/argocd/apps/services.yaml): the chart's defaults, the service's, the
# environment's. The render test checks this list against what the chart renders (deploy/test/render.sh).
add_on_kinds() {
  local env=$1 f svc layers asks mode monitor scaled
  [[ $env =~ $name_re && -d "$root/deploy/envs/$env" ]] || die "no environment '$env' in deploy/envs"
  for f in "$root"/deploy/apps/*/values.yaml; do
    svc="$(basename "$(dirname "$f")")"
    [[ $svc =~ $name_re ]] || die "deploy/apps/$svc isn't a service name"
    layers=("$root/deploy/charts/service/values.yaml" "$f")
    [ ! -f "$root/deploy/envs/$env/$svc/values.yaml" ] || layers+=("$root/deploy/envs/$env/$svc/values.yaml")
    # shellcheck disable=SC2016 # yq's own variable
    asks="$(yq ea -N '. as $layer ireduce ({}; . * $layer) |
      [.mode, .serviceMonitor.enabled, .autoscaling.enabled] | join(" ")' "${layers[@]}")"
    read -r mode monitor scaled <<<"$asks"
    [[ $mode =~ ^[a-z]+$ && $monitor =~ ^(true|false)$ && $scaled =~ ^(true|false)$ ]] ||
      die "deploy/apps/$svc in $env: can't read mode, serviceMonitor.enabled and autoscaling.enabled: '$asks'"
    [ "$mode" = deployment ] || continue
    [ "$monitor" = false ] || echo "$svc servicemonitors.monitoring.coreos.com"
    [ "$scaled" = false ] || echo "$svc scaledobjects.keda.sh"
  done | sort
}

usage="usage: bash ci/services.sh images | deployed | preview-images | add-on-kinds <environment>"
if [ "${1:-}" = add-on-kinds ]; then [ $# -eq 2 ] || die "$usage"; else [ $# -eq 1 ] || die "$usage"; fi
command -v yq >/dev/null || die "needs yq"
case "$1" in
  images) images ;;
  deployed) deployed ;;
  preview-images)
    out="$(deployed)"
    cut -d' ' -f2 <<<"$out" | sort -u | grep . || true
    ;;
  add-on-kinds) add_on_kinds "$2" ;;
  *) die "unknown list '$1': images, deployed, preview-images or add-on-kinds" ;;
esac
