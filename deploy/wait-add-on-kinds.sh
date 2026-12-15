#!/usr/bin/env bash
# Waits until each service has the objects the shared chart renders only once an add-on's CRDs are in: its
# ServiceMonitor (Prometheus scrapes it) and its ScaledObject (KEDA scales it). An Application without them is
# still Synced and Healthy, because Argo CD renders them only for the kinds it knows: on a new cluster it can miss
# one (ADR 0183). platform/env.sh and deploy/kind/kind.sh run this at the end of their up.
#
#   bash deploy/wait-add-on-kinds.sh <kubectl context> <environment> [minutes]
#
# It only reads. The list comes from this checkout's values (ci/services.sh add-on-kinds). Exits 1 with what's
# missing and what to do after the wait: 10 minutes by default, since Argo CD works through a new cluster's CRDs
# one at a time, and then renders each service again within about 90 seconds.
set -euo pipefail

die() {
  printf 'wait-add-on-kinds: %s\n' "$*" >&2
  exit 1
}

[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: bash deploy/wait-add-on-kinds.sh <kubectl context> <environment> [minutes]"
ctx=$1 env=$2 minutes=${3:-10}
[[ $minutes =~ ^[0-9]{1,3}$ ]] || die "not a number of minutes: $minutes"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ns=rarebit

wanted="$(bash "$here/../ci/services.sh" add-on-kinds "$env")" || die "couldn't list what the services should have (ci/services.sh)"
[ -n "$wanted" ] || die "no service in $env asks for a ServiceMonitor or a ScaledObject: is $env an environment with the add-ons?"

end=$((SECONDS + minutes * 60))
while :; do
  missing=() error=""
  while read -r svc kind; do
    # </dev/null: the loop's stdin is the list, which kubectl mustn't read
    if ! out="$(kubectl --context "$ctx" -n "$ns" get "$kind" "$svc" -o name </dev/null 2>&1)"; then
      missing+=("$svc (${kind%%.*})")
      error="$out"
    fi
  done <<<"$wanted"
  if [ "${#missing[@]}" -eq 0 ]; then
    printf '  %s\n' "every service has its ServiceMonitor and ScaledObject ($(grep -c . <<<"$wanted") in all)"
    exit 0
  fi
  [ "$SECONDS" -lt "$end" ] || break
  printf '  waiting for: %s\n' "$(printf '%s, ' "${missing[@]}" | sed 's/, $//')"
  sleep 15
done
{
  printf 'wait-add-on-kinds: still missing after %s min: %s\n' "$minutes" "$(printf '%s, ' "${missing[@]}" | sed 's/, $//')"
  printf 'The last answer: %s\n' "$error"
  printf 'Without them a service has no metrics and no alerts, and the game stays at its minimum of pods. Most likely\n'
  printf 'Argo CD missed the kind when its CRD was installed: restart its controller, which reads the kinds again at\n'
  printf 'start, then run up again (runbook: A service has no ServiceMonitor or ScaledObject):\n'
  printf '  kubectl --context %s -n argocd rollout restart statefulset argocd-application-controller\n' "$ctx"
} >&2
exit 1
