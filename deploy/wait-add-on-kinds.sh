#!/usr/bin/env bash
# Waits until each service has the objects the shared chart renders only once an add-on's CRDs are in: its
# ServiceMonitor (Prometheus scrapes it) and its ScaledObject (KEDA scales it). An Application without them is
# still Synced and Healthy, because Argo CD renders them only for the kinds it knows: on a new cluster it can miss
# one (ADR 0183). platform/env.sh and deploy/kind/kind.sh run this at the end of their up.
#
#   bash deploy/wait-add-on-kinds.sh <kubectl context> <environment> [minutes]
#
# It only reads. The list comes from this checkout's values (ci/services.sh add-on-kinds). After the wait it exits 3
# when an object is missing, and 1 when it can't tell: the cluster couldn't be read. It says which. 10 minutes by
# default: Argo CD works through a new cluster's CRDs one at a time, then renders each service again within about 90
# seconds.
set -euo pipefail

say() { printf 'wait-add-on-kinds: %s\n' "$*" >&2; }
die() {
  say "$@"
  exit 1
}

[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: bash deploy/wait-add-on-kinds.sh <kubectl context> <environment> [minutes]"
ctx=$1 env=$2 minutes=${3:-10}
[[ $minutes =~ ^[0-9]{1,3}$ ]] || die "not a number of minutes: $minutes"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ns=rarebit

wanted="$(bash "$here/../ci/services.sh" add-on-kinds "$env")" || die "couldn't list what the services should have (ci/services.sh)"
[ -n "$wanted" ] || die "no service in $env asks for a ServiceMonitor or a ScaledObject: is $env an environment with the add-ons?"

end=$((SECONDS + 10#$minutes * 60))
while :; do
  missing=() unread=""
  while read -r svc kind; do
    # timeout: kubectl retries an address that doesn't answer for minutes, past this wait's own end.
    # </dev/null: the loop's stdin is the list, which kubectl mustn't read.
    out="$(timeout 20 kubectl --context "$ctx" -n "$ns" get "$kind" "$svc" -o name </dev/null 2>&1)" && continue
    case "$out" in
      *"(NotFound)"* | *"doesn't have a resource type"*) missing+=("$svc (${kind%%.*})") ;;
      # Anything else says nothing about the object (an expired login, no route): the rest isn't asked this round.
      *) unread="${out:-no answer within 20 s}" && break ;;
    esac
  done <<<"$wanted"
  if [ -z "$unread" ] && [ "${#missing[@]}" -eq 0 ]; then
    printf '  %s\n' "every service has its ServiceMonitor and ScaledObject ($(grep -c . <<<"$wanted") in all)"
    exit 0
  fi
  names="$(printf '%s, ' ${missing[@]+"${missing[@]}"} | sed 's/, $//')"
  [ "$SECONDS" -lt "$end" ] || break
  if [ -n "$unread" ]; then printf "  can't read the cluster: %s\n" "$unread"; else printf '  waiting for: %s\n' "$names"; fi
  sleep 15
done

if [ -n "$unread" ]; then
  say "couldn't read the cluster after $minutes min, so this says nothing about the services: $unread"
  say "Check the login and the address (RAREBIT_ADMIN_CIDR in AWS), then: bash deploy/wait-add-on-kinds.sh $ctx $env"
  exit 1
fi
say "still missing after $minutes min: $names"
cat >&2 <<END
Without them a service has no metrics of its own, and the game stays at its minimum of pods. Most likely Argo CD missed
the kind when its CRD was installed. Keep its controller's log, then restart it: it reads the kinds again at start
(runbook: a service has no ServiceMonitor or ScaledObject).
  kubectl --context $ctx -n argocd logs argocd-application-controller-0 > controller.log
  kubectl --context $ctx -n argocd rollout restart statefulset argocd-application-controller
Then run up again, or only this check: bash deploy/wait-add-on-kinds.sh $ctx $env
If the cluster deploys another branch than this checkout, that branch's values may ask for less.
END
exit 3
