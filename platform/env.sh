#!/usr/bin/env bash
# Brings prod's EKS environment up, or tears it down, in the order docs/runbooks/eks.md explains.
#
#   bash platform/env.sh up     [--yes]   network, cluster, Argo CD and the root; then Argo CD deploys
#                                         everything else from git (ADR 0070); the game's origin (about 25 min)
#   bash platform/env.sh down   [--yes]   Postgres's last backup, then the services and their ALB, the logs'
#                                         and Postgres's volumes and Karpenter's nodes, prod's domain's record
#                                         to the ALB (when prod has a domain, ADR 0186), then Argo CD, the
#                                         cluster and the network, and the leak check (about 20 min)
#   bash platform/env.sh status           what exists now and the game's link (read-only)
#
# up and down change AWS, so a person runs them (CLAUDE.md rule 2), or the nightly teardown does down
# (.github/workflows/teardown.yml, ADR 0075): in WSL, from the repo root (mise's tools and
# .mise.local.toml), right after `aws login --profile rarebit`, so the login lasts the run. Without --yes,
# Terraform shows each plan and asks, and down asks once before it starts. --yes asks nothing, for
# unattended runs. Every step can run again: when a run stops part way, fix the cause and run the same
# command again. `plat env up` and `plat env down` call this script (ADR 0049).
set -euo pipefail
shopt -s inherit_errexit

region=eu-central-1
cluster=rarebit-prod
ctx=rarebit-prod
ns=rarebit
# AWS_PROFILE only where one is set up (a person's machine): CI takes its role from the environment.
export AWS_REGION="$region" AWS_PAGER=""
[ -n "${CI:-}" ] || export AWS_PROFILE=rarebit

die() {
  printf 'env: %s\n' "$*" >&2
  exit 2
}
usage() { die "usage: bash platform/env.sh up|down|status [--yes]"; }

current="start"
alerts_missing=0  # set by alert_destinations
trigger_missing=0 # set by teardown_trigger
step() {
  current="$*"
  printf '\n== %s  [%dm%02ds]\n' "$*" $((SECONDS / 60)) $((SECONDS % 60))
}

kc() { kubectl --context "$ctx" "$@"; }

# tg <unit> <apply|destroy>: one Terragrunt unit under infra/live/prod. In CI its output goes to a file
# only, since public logs would show what the plan prints: IAM user names, addresses (ADR 0075). A destroy
# in CI doesn't refresh first: the teardown's role can't read the SSM parameters' values, which a refresh
# reads, and what it destroys is what the state says.
tg() {
  local flags=() log
  [ "$yes" = 0 ] || flags=(-auto-approve)
  if [ -n "${CI:-}" ]; then
    [ "$2" != destroy ] || flags+=(-refresh=false)
    log="${RUNNER_TEMP:-/tmp}/terragrunt-$1-$2.log"
    # Terragrunt prefixes Terraform's lines ("18:20:10.211 STDERR terraform: Error: ..."), so neither
    # match is anchored to the line's start.
    if (cd "infra/live/prod/$1" && terragrunt "$2" "${flags[@]}" -no-color) >"$log" 2>&1; then
      grep -E '(^|terraform: )(Apply|Destroy) complete' "$log" || true
    else
      grep -E -A4 '(^|terraform: )(│ )?Error: ' "$log" | head -n 20 >&2 || true
      die "terragrunt $2 failed in $1 (the error's first lines are above)"
    fi
  else
    (cd "infra/live/prod/$1" && terragrunt "$2" "${flags[@]}")
  fi
}

# The cluster's status (ACTIVE, CREATING, DELETING...), or NONE when there's no cluster. Any other
# error stops the script: "couldn't read it" must not be taken for "it's gone".
cluster_status() {
  local out
  if out="$(aws eks describe-cluster --name "$cluster" --query cluster.status --output text 2>&1)"; then
    echo "$out"
  elif [[ $out == *ResourceNotFoundException* ]]; then
    echo NONE
  else
    die "couldn't read the cluster: $out"
  fi
}

cluster_answers() {
  aws eks update-kubeconfig --name "$cluster" --alias "$ctx" >/dev/null && kc get namespace kube-system >/dev/null
}
use_cluster() {
  cluster_answers || die "the cluster doesn't answer: is RAREBIT_ADMIN_CIDR still your address? (runbook: kubectl times out)"
}

# state_url <unit> [.tflock]: a prod unit's state in S3, or its lock. infra/live/root.hcl's state_bucket and
# remote_state key say where Terragrunt keeps it, and platform/test-env.sh checks that the two still agree: a
# state moved elsewhere would leave its old, empty object here, and a unit with resources would be skipped.
state_url() {
  printf 's3://rarebit-tfstate-%s-%s/prod/%s/terraform.tfstate%s' "$RAREBIT_AWS_ACCOUNT_ID" "$region" "$1" "${2:-}"
}

# unit_destroyed <unit>: 0 when the unit's state lists no managed resource, 1 when it lists one or isn't a state,
# 2 when it couldn't be read (no state, no access). It's read from S3, not through Terragrunt, which first reads
# the outputs of the unit's dependencies: a down that was cut off part way leaves a destroyed unit whose
# dependency has no outputs any more, and Terragrunt then refuses even `state list` (postmortem 2026-12-10).
# Only 0 is proof of a destroy. The state goes to jq only: it can hold values no log may show.
unit_destroyed() {
  local state
  state="$(aws s3 cp --only-show-errors "$(state_url "$1")" - 2>/dev/null)" || return 2
  jq -e '(.resources | type) == "array" and ([.resources[] | select(.mode == "managed")] | length) == 0' \
    <<<"$state" >/dev/null 2>&1 || return 1
}

# check_lock <unit>: stops when the unit's state is locked. A run that was cut off (a power cut, a closed
# terminal) leaves its lock behind, and every later run of the unit stops on it. So does a run that's still
# going, an up's or the nightly teardown's: only a person can tell the two apart, so this prints the command
# that releases the lock and never runs it (rule 2). A lock it can't read is left to Terraform, which refuses
# to run past it anyway. Who holds it isn't printed: CI's log is public.
check_lock() {
  local lock id created
  lock="$(aws s3 cp --only-show-errors "$(state_url "$1" .tflock)" - 2>/dev/null)" || return 0
  id="$(jq -r '.ID // empty' <<<"$lock" 2>/dev/null)" || id=""
  created="$(jq -r '.Created // empty' <<<"$lock" 2>/dev/null)" || created=""
  [[ $id =~ ^[0-9a-f-]{36}$ ]] || id="<the lock's ID>"
  [[ $created =~ ^[0-9][0-9T:.Z+-]+$ ]] || created="an unknown time"
  die "prod/$1 is locked since $created (it's $(date -u +%Y-%m-%dT%H:%M:%SZ) now). A run may still hold it: another up or down, or the teardown in CI (gh run list --workflow teardown.yml). Only if none is running, a run that was cut off left it: release it with
  cd infra/live/prod/$1 && terragrunt run -- force-unlock -force $id
then run the same command again (runbook eks.md: an up or down that was cut off)"
}

# destroy_unit <unit>: stops at a lock, skips a unit that's already destroyed (without Terragrunt: see
# unit_destroyed), and destroys the rest, a unit whose state couldn't be read included: Terraform says why.
# So a down that was cut off goes on from where it stopped.
destroy_unit() {
  check_lock "$1"
  if unit_destroyed "$1"; then
    echo "  prod/$1 is already destroyed: skipped" >&2
    return 0
  fi
  tg "$1" destroy
}

# forget_releases: takes the gitops unit's Helm releases (Argo CD and the bootstrap) out of its state, so that its
# destroy deletes only what it holds in AWS (the passwords in SSM) and runs no Helm uninstall. They go with the
# cluster: the uninstall deleted nothing the cluster's own deletion doesn't (Argo CD's controllers are already
# stopped, the root Application has no finalizer, and nothing of theirs is in AWS), and it needed Argo CD's
# Secrets, which the nightly teardown's rights leave out (deploy/platform/teardown-access, ADR 0151). The addresses
# come from the state in S3 (unit_destroyed says why), so a run cut off after this step finds none and goes on;
# a state it can't read is left to the destroy, which says why. In CI the output goes to a file only, as tg's.
forget_releases() {
  local state releases=() log
  state="$(aws s3 cp --only-show-errors "$(state_url gitops)" - 2>/dev/null)" || return 0
  # (tr: Windows' jq ends its lines with CRLF)
  mapfile -t releases < <(jq -r '.resources[]? | select(.mode == "managed" and .type == "helm_release") |
    (if .module then .module + "." else "" end) + .type + "." + .name' <<<"$state" 2>/dev/null | tr -d '\r')
  [ "${#releases[@]}" -gt 0 ] || return 0
  echo "  the gitops unit forgets ${releases[*]}: they go with the cluster" >&2
  if [ -n "${CI:-}" ]; then
    log="${RUNNER_TEMP:-/tmp}/terragrunt-gitops-state-rm.log"
    if ! (cd infra/live/prod/gitops && terragrunt run -- state rm -no-color "${releases[@]}") >"$log" 2>&1; then
      grep -E -A4 '(^|terraform: )(│ )?Error: ' "$log" | head -n 20 >&2 || true
      die "terragrunt state rm failed in gitops (the error's first lines are above)"
    fi
  else
    (cd infra/live/prod/gitops && terragrunt run -- state rm "${releases[@]}") ||
      die "terragrunt state rm failed in gitops"
  fi
}

# What the LB controller made outside Terraform that still exists: the ALB, its target groups and its
# security groups. Prints nothing when they're all gone. Each call checks its own exit status: errexit
# doesn't apply inside a function called on the left of ||.
controller_leftovers() {
  aws elbv2 describe-load-balancers --output text \
    --query "LoadBalancers[?starts_with(LoadBalancerName, 'k8s-rarebit')].LoadBalancerName" || return 1
  aws elbv2 describe-target-groups --output text \
    --query "TargetGroups[?starts_with(TargetGroupName, 'k8s-')].TargetGroupName" || return 1
  aws ec2 describe-security-groups --output text --filters "Name=tag:elbv2.k8s.aws/cluster,Values=$cluster" \
    --query 'SecurityGroups[].GroupId' || return 1
}

# The instances Karpenter started for this cluster (ADR 0072): outside Terraform, like the ALB. Karpenter
# tags each with the cluster's ownership tag and its NodePool.
karpenter_instances() {
  aws ec2 describe-instances --output text --query 'Reservations[].Instances[].InstanceId' \
    --filters "Name=tag:kubernetes.io/cluster/$cluster,Values=owned" "Name=tag-key,Values=karpenter.sh/nodepool" \
    Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down
}

wait_gone() { # wait_gone <what> <seconds> <command...>: until the command prints nothing
  local what="$1" limit="$2" left
  local end=$((SECONDS + limit))
  shift 2
  while :; do
    left="$("$@")" || die "couldn't check $what"
    left="$(tr -s '[:space:]' ' ' <<<"$left" | sed 's/^ //; s/ $//')"
    [ -n "$left" ] || return 0
    [ "$SECONDS" -lt "$end" ] || die "$what still there after ${limit}s: $left"
    printf '  waiting for %s: %s\n' "$what" "$left"
    sleep 10
  done
}

# wait_synced <minutes> <application...>: until each Argo CD Application is Synced and Healthy. A cold
# start pulls every add-on's image, starts Karpenter's nodes, and retries syncs that wait on a CRD.
wait_synced() {
  local end=$((SECONDS + $1 * 60)) app state waiting
  shift
  while :; do
    waiting=()
    for app in "$@"; do
      state="$(kc -n argocd get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
      [ "$state" = Synced/Healthy ] || waiting+=("$app=${state:-not created yet}")
    done
    [ "${#waiting[@]}" -eq 0 ] && return 0
    [ "$SECONDS" -lt "$end" ] || die "not Synced and Healthy after $1 min: ${waiting[*]} (runbook: An Application stays Progressing)"
    printf '  waiting: %s\n' "${waiting[*]}"
    sleep 20
  done
}

# Everything that bills by the hour, or blocks the next up. Returns 1 when something is left.
leftovers() {
  local found=0 what out
  check() { # check <what> <aws arguments...>
    what="$1"
    shift
    out="$(aws "$@" --output text)" || die "couldn't check $what"
    out="$(tr -s '[:space:]' ' ' <<<"$out" | sed 's/^ //; s/ $//')"
    if [ -n "$out" ] && [ "$out" != None ]; then
      printf '  found: %s: %s\n' "$what" "$out"
      found=1
    else
      printf '  none: %s\n' "$what"
    fi
  }
  check "EKS clusters" eks list-clusters --query clusters
  check "load balancers" elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'
  check "target groups" elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupName'
  check "instances" ec2 describe-instances --query 'Reservations[].Instances[].InstanceId' \
    --filters Name=instance-state-name,Values=pending,running,stopping,stopped
  check "unattached volumes" ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].VolumeId'
  check "public addresses" ec2 describe-addresses --query 'Addresses[].AllocationId'
  check "the VPC" ec2 describe-vpcs --filters Name=tag:Project,Values=rarebit --query 'Vpcs[].VpcId'
  check "NAT gateways" ec2 describe-nat-gateways --filter Name=state,Values=pending,available,deleting --query 'NatGateways[].NatGatewayId'
  check "interface endpoints" ec2 describe-vpc-endpoints --filters Name=vpc-endpoint-type,Values=Interface --query 'VpcEndpoints[].VpcEndpointId'
  return "$found"
}

preflight() {
  local tool account mine
  for tool in aws terragrunt terraform kubectl curl jq; do
    command -v "$tool" >/dev/null || die "$tool isn't on PATH: run this in WSL from the repo root, after mise install"
  done
  [[ ${RAREBIT_AWS_ACCOUNT_ID:-} =~ ^[0-9]{12}$ ]] || die "RAREBIT_AWS_ACCOUNT_ID isn't set (.mise.local.toml)"
  account="$(aws sts get-caller-identity --query Account --output text)" ||
    die "AWS doesn't know you: aws login --profile rarebit"
  [ "$account" = "$RAREBIT_AWS_ACCOUNT_ID" ] || die "logged in to another AWS account: this runs only in the project account"
  mine="$(curl -fsS --max-time 5 https://checkip.amazonaws.com)/32" || die "couldn't read your public address"
  [ "${RAREBIT_ADMIN_CIDR:-}" = "$mine" ] ||
    die "RAREBIT_ADMIN_CIDR is ${RAREBIT_ADMIN_CIDR:-not set}, but your address is now $mine: set it in .mise.local.toml, then run again"
}

# Where alerts go (ADR 0110): the Slack webhook's URL and the heartbeat check's, which the _global/alerting
# unit writes and External Secrets reads into Alertmanager's Secrets. Both are optional: without one, alerts
# still show in Alertmanager and Grafana, and that destination gets nothing. Prints a warning for each that's
# missing (from the parameters' names and metadata only, never their values) and never stops the up.
alert_destinations() {
  local name out missing=0
  for name in /rarebit/global/alerting/slack-webhook-url /rarebit/global/alerting/heartbeat-url; do
    if ! out="$(aws ssm describe-parameters --parameter-filters "Key=Name,Option=Equals,Values=$name" \
      --query 'Parameters[].Name' --output text 2>&1)"; then
      printf '  warning: couldn'\''t check %s: %s\n' "$name" "$out"
      missing=1
    elif [ -z "$out" ] || [ "$out" = None ]; then
      printf '  warning: %s is missing: its alerts reach no one (docs/runbooks/alerts.md: Turn delivery on)\n' "$name"
      missing=1
    else
      printf '  %s\n' "$name"
    fi
  done
  alerts_missing=$missing
}

# The nightly teardown's own trigger (ADR 0118): the GitHub App's ID and key, which the _global/teardown-trigger
# unit writes and External Secrets reads into the CronJob that starts teardown.yml. Optional like the alert
# destinations: without them, only GitHub's own schedule is left, which often doesn't fire. Warns, from the
# parameters' names only, and never stops the up.
teardown_trigger() {
  local name out missing=0
  for name in /rarebit/global/teardown-trigger/app-id /rarebit/global/teardown-trigger/private-key; do
    if ! out="$(aws ssm describe-parameters --parameter-filters "Key=Name,Option=Equals,Values=$name" \
      --query 'Parameters[].Name' --output text 2>&1)"; then
      printf '  warning: couldn'\''t check %s: %s\n' "$name" "$out"
      missing=1
    elif [ -z "$out" ] || [ "$out" = None ]; then
      printf '  warning: %s is missing: prod won'\''t take itself down at night (docs/runbooks/eks.md: The nightly teardown)\n' "$name"
      missing=1
    else
      printf '  %s\n' "$name"
    fi
  done
  trigger_missing=$missing
}

# The Argo CD Applications prod has: one per add-on file, one per service (deploy/argocd/apps)
applications() {
  local f
  for f in deploy/envs/prod/platform/*.yaml; do sed -n 's/^addon: *//p' "$f"; done
  for f in deploy/apps/*/; do basename "$f"; done
}

# Prod has a domain only when shared.hcl's prod_domain names one, and it's empty by default (ADR 0186): the game is
# then on the load balancer's own address over HTTP, and nothing here reads or writes a DNS record. With one (ADR
# 0125), the Ingresses name it as their host, and players open https://<domain>. The domain's A records are then a
# failover pair (ADR 0161): _global/standby-page owns the SECONDARY one, to the standby page, and env.sh the PRIMARY
# one, to prod's load balancer. Each up makes a new load balancer and points the PRIMARY at it, with
# EvaluateTargetHealth, so the page shows until the game's targets are healthy; down deletes the PRIMARY once the
# load balancer is gone.

# domain_zone <domain>: the domain's public hosted zone ID (/hostedzone/Z...), or nothing when there's none.
# Zones are listed from that name on: a private zone of the same name may come first, so a few, then filtered.
domain_zone() {
  aws route53 list-hosted-zones-by-name --dns-name "$1." --max-items 5 \
    --query "HostedZones[?Name=='$1.' && Config.PrivateZone==\`false\`] | [0].Id" --output text
}

# a_records <zone> <domain>: the domain's A records but the standby page's SECONDARY, as a JSON array. Filtered here,
# not in --query, so the tests' stubs go through the same filter.
a_records() {
  local all
  all="$(aws route53 list-resource-record-sets --hosted-zone-id "$1" --start-record-name "$2." --start-record-type A \
    --max-items 20 --query ResourceRecordSets --output json)" || return 1
  jq -ce --arg name "$2." '[.[] | select(.Name == $name and .Type == "A" and .Failover != "SECONDARY")]' <<<"$all"
}

# records_to_prod: of a_records' array on stdin, those an up wrote: aliases to the load balancer the controller makes
# for the IngressGroup rarebit (k8s-rarebit-...), the PRIMARY or the simple record from before ADR 0161. A record to
# anything else, another server's address, is never ours to change (ADR 0186).
records_to_prod() {
  jq -ce '[.[] | select((.AliasTarget.DNSName // "") | test("^(dualstack\\.)?k8s-rarebit-[a-z0-9-]+\\.[a-z0-9-]+\\.elb\\.amazonaws\\.com\\.?$"; "i"))]'
}

# The domain this up deploys is the one gitops has just written on Argo CD's cluster Secret. The web Ingress
# names it only once Argo CD has synced, and on a cluster that was already up, that comes after gitops
# returns: the first up after a domain was set read the old Ingress 2 s too early and pointed nothing
# (prod, 2026-12-08). So this waits until the Ingress names the Secret's domain, or none when it has none.
domain_wait=600 # seconds
point_domain() { # point_domain <the ALB's address>: sets the caller's host and origin
  local alb="$1" want zone lb_zone all old batch change end=$((SECONDS + domain_wait))
  # The address comes from the Ingress's status and goes into a query and the domain's record: an ALB's only.
  [[ $alb =~ ^[a-z0-9-]+\.[a-z0-9-]+\.elb\.amazonaws\.com$ ]] || die "the web Ingress's address isn't an ALB's: $alb"
  want="$(kc -n argocd get secret in-cluster -o jsonpath='{.metadata.annotations.rarebit/domain}')" ||
    die "can't read Argo CD's cluster Secret (argocd/in-cluster)"
  while :; do
    host="$(kc -n "$ns" get ingress web -o jsonpath='{.spec.rules[0].host}')"
    [ "$host" != "$want" ] || break
    [ "$SECONDS" -lt "$end" ] ||
      die "the web Ingress names '${host:-no host}', not '${want:-no host}', after $((domain_wait / 60)) min: is Argo CD syncing web? (runbook eks.md: The domain)"
    printf '  waiting for Argo CD to give the web Ingress its host: %s (now %s)\n' "${want:-none}" "${host:-none}"
    sleep 10
  done
  origin="http://$alb"
  [ -n "$host" ] || return 0
  step "The domain: $host to the ALB"
  [[ $host =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "the web Ingress's host isn't a domain: $host"
  zone="$(domain_zone "$host")"
  [[ $zone =~ ^/hostedzone/Z[A-Z0-9]+$ ]] || die "no hosted zone for $host (runbook eks.md: The domain)"
  lb_zone="$(aws elbv2 describe-load-balancers --query "LoadBalancers[?DNSName=='$alb'] | [0].CanonicalHostedZoneId" --output text)"
  [[ $lb_zone =~ ^Z[A-Z0-9]+$ ]] || die "no load balancer named $alb"
  all="$(a_records "$zone" "$host")" || die "couldn't read the domain's records in $zone"
  old="$(records_to_prod <<<"$all")" || die "couldn't read the domain's records in $zone"
  # Another server's record: Route 53 would refuse the failover pair beside it, and it isn't ours to delete.
  [ "$(jq length <<<"$all")" = "$(jq length <<<"$old")" ] ||
    die "$host has an A record that no up wrote, so it stays: another server answers for the domain. Remove it with the unit that made it (_global/dns: RAREBIT_SERVER_IP unset), then run again (runbook aws-on-demand.md: Go back to AWS)"
  # One batch, which Route 53 applies whole or not at all. It deletes any other record to prod first: the simple
  # record an up wrote before ADR 0161 (a simple record and failover records can't share a name and type), or a
  # PRIMARY under another set identifier (a failover pair has one).
  batch="$(jq -c --arg name "$host." --arg zone "$lb_zone" --arg alb "$alb." '{
    Comment: "rarebit: the domain to the ALB of this up, the standby page while it is unhealthy (ADRs 0125, 0161)",
    Changes: ([.[] | select(.SetIdentifier != "prod") | {Action: "DELETE", ResourceRecordSet: .}] + [{
      Action: "UPSERT",
      ResourceRecordSet: {Name: $name, Type: "A", SetIdentifier: "prod", Failover: "PRIMARY",
        AliasTarget: {HostedZoneId: $zone, DNSName: $alb, EvaluateTargetHealth: true}}
    }])
  }' <<<"$old")" || die "couldn't build the domain's change"
  change="$(aws route53 change-resource-record-sets --hosted-zone-id "$zone" --query ChangeInfo.Id --output text --change-batch "$batch")"
  aws route53 wait resource-record-sets-changed --id "$change"
  origin="https://$host"
}

# unpoint_domain: deletes prod's domain's records to prod once the load balancer is gone (ADR 0161), so Route 53
# answers with the standby page's SECONDARY record alone. The domain is shared.hcl's prod_domain: down may run
# without a cluster to read it from. Returns 1 on any failure, which down only reports: prod goes down either way,
# and the PRIMARY's target health has already sent players to the page. CI's teardown role may delete these A
# records only.
shared_hcl=infra/live/_global/shared.hcl
unpoint_domain() {
  local host zone all old batch change
  # The line is always there: without it, "prod has no domain" would be a guess.
  host="$(grep -E '^  prod_domain *= *"[^"]*"' "$shared_hcl")" || {
    echo "  no prod_domain in $shared_hcl" >&2
    return 1
  }
  host="$(sed -n 's/^  prod_domain *= *"\([^"]*\)".*$/\1/p' <<<"$host")"
  if [ -z "$host" ]; then
    echo "  prod has no domain (prod_domain in $shared_hcl is empty): no record is read or changed"
    return 0
  fi
  [[ $host =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || {
    echo "  the domain in $shared_hcl isn't one: $host" >&2
    return 1
  }
  zone="$(domain_zone "$host")" || return 1
  [[ $zone =~ ^/hostedzone/Z[A-Z0-9]+$ ]] || {
    echo "  no hosted zone for $host" >&2
    return 1
  }
  all="$(a_records "$zone" "$host")" || return 1
  old="$(records_to_prod <<<"$all")" || return 1
  if [ "$old" = "[]" ]; then
    echo "  $host has no record to prod: nothing to delete"
    return 0
  fi
  batch="$(jq -c '{Comment: "rarebit: prod is down, the domain to the standby page (ADR 0161)",
    Changes: [.[] | {Action: "DELETE", ResourceRecordSet: .}]}' <<<"$old")" || return 1
  change="$(aws route53 change-resource-record-sets --hosted-zone-id "$zone" --query ChangeInfo.Id --output text \
    --change-batch "$batch")" || return 1
  aws route53 wait resource-record-sets-changed --id "$change" || return 1
  echo "  deleted $host's record to prod: the standby page answers"
}

# aws_enabled: an up starts only while AWS is on for CI too: the repository variable AWS_ENABLED (ADR 0186). While
# it's off, the nightly teardown does nothing, so a forgotten prod would bill until someone noticed. A variable
# that can't be read counts as off.
aws_enabled() {
  local value
  command -v gh >/dev/null || die "gh isn't on PATH: run this in WSL from the repo root, after mise install"
  if value="$(gh variable get AWS_ENABLED 2>&1)" && [ "$value" = true ]; then return 0; fi
  die "the repository variable AWS_ENABLED isn't true (gh says: ${value:-nothing}), so the nightly teardown is off and a forgotten prod would keep billing. Turn AWS on for CI, then run again (runbook aws-on-demand.md: Go back to AWS):
  gh variable set AWS_ENABLED --body true"
}

up() {
  step "AWS is on for CI, the nightly teardown included"
  aws_enabled

  # A lock on any unit stops the up at once, as in down: Terraform would wait up to 10 minutes for it
  # (-lock-timeout in infra/live/root.hcl) and then stop without saying how to release one that a run that
  # was cut off left behind.
  step "No unit is locked"
  local unit
  for unit in network eks gitops; do check_lock "$unit"; done

  # Before anything bills: every image prod pins must be in ECR, or the rollouts wait for nothing.
  step "Images"
  # Every service in deploy/apps that runs one of our images (ci/services.sh, ADR 0102). A new service has no
  # pin until main's first build of it is promoted (ADR 0084): up waits for that.
  local svc img tag repo deployed
  deployed="$(bash ci/services.sh deployed)" || die "couldn't list the services (ci/services.sh)"
  [ -n "$deployed" ] || die "no service in deploy/apps runs one of our images"
  while read -r svc img; do
    tag="$(sed -n 's/^ *tag: *//p' "deploy/envs/prod/$svc/image-tags.yaml" 2>/dev/null || true)"
    [[ $tag =~ ^main-[0-9a-f]{7}@(sha256:[0-9a-f]{64})$ ]] ||
      die "deploy/envs/prod/$svc/image-tags.yaml pins no main-<sha7>@sha256 image (a new service: merge its promotion first)"
    repo="rarebit/$img"
    # </dev/null: the loop's stdin is the list, which aws mustn't read
    aws ecr describe-images --repository-name "$repo" --image-ids "imageDigest=${BASH_REMATCH[1]}" </dev/null >/dev/null ||
      die "$repo@${BASH_REMATCH[1]} isn't in ECR: run bash deploy/push-images.sh prod"
    echo "  $repo:$tag"
  done <<<"$deployed"
  # Argo CD reads git from GitHub: the branch it deploys must be there.
  local revision="${RAREBIT_PROD_REVISION:-main}"
  [ -n "$(git ls-remote origin "refs/heads/$revision")" ] || die "origin has no branch $revision: push it first"
  echo "  Argo CD deploys: $revision"
  step "Where alerts go (optional)"
  alert_destinations
  step "The nightly teardown's trigger (optional)"
  teardown_trigger

  step "Network (about 3 min)"
  tg network apply
  step "Cluster (about 15 min)"
  tg eks apply
  step "kubectl"
  use_cluster
  kc wait node --all --for=condition=Ready --timeout=10m
  # The app namespace, once, before Argo CD's first sync, as kind's bootstrap does (ADR 0051): with its
  # labels before any pod runs in it. Argo CD's namespace Application owns it after, but reports its own
  # destination namespace as Synced while it's missing, so it never creates it (prod, 2026-11-30).
  step "The app namespace"
  kc get namespace "$ns" >/dev/null 2>&1 || kc apply -f deploy/platform/namespace/namespace.yaml
  # From here on, Terraform installs Argo CD and the root, and stops (ADR 0070). Argo CD deploys the rest
  # from git: the operators, Karpenter's nodes, Postgres (restored from its last backup, ADR 0073), the
  # secrets from SSM (ADR 0071) and the services.
  step "Argo CD and the root (about 3 min)"
  tg gitops apply

  # The game refuses WebSockets from any other origin, and only reads it at start: its pods wait for this
  # ConfigMap, which can name the ALB only once the ALB exists (the web UI's Ingress has its address).
  step "The ALB (5 to 15 min: the controller, then the ALB)"
  local alb=""
  local end=$((SECONDS + 1200))
  while [ -z "$alb" ]; do
    alb="$(kc -n "$ns" get ingress web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    [ -n "$alb" ] && break
    [ "$SECONDS" -lt "$end" ] || die "the ALB has no address after 20 min (runbook: No ALB appears)"
    printf '  waiting for the ALB: %s\n' "$(kc -n argocd get application aws-load-balancer-controller web \
      -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status} {end}' 2>/dev/null || true)"
    sleep 20
  done
  local host origin
  point_domain "$alb"

  step "The game's origin"
  if ! kc -n "$ns" get configmap game-origin >/dev/null 2>&1; then
    kc -n "$ns" create configmap game-origin --from-literal=origins="$origin"
  elif [ "$(kc -n "$ns" get configmap game-origin -o jsonpath='{.data.origins}')" != "$origin" ]; then
    kc -n "$ns" patch configmap game-origin --type merge -p "{\"data\":{\"origins\":\"$origin\"}}"
    kc -n "$ns" rollout restart deploy/game
    # The canary sends that origin (ADR 0140): left on the old one, the game would refuse every game it plays.
    if kc -n "$ns" get deploy canary >/dev/null 2>&1; then kc -n "$ns" rollout restart deploy/canary; fi
  fi

  step "Argo CD syncs everything from git"
  mapfile -t apps < <(applications)
  wait_synced 25 root "${apps[@]}"

  # A new ALB's name takes a minute or two to resolve. The domain's own name may still be cached as missing
  # here, from before this up: its check goes straight to the ALB, with the domain's name and certificate.
  step "Check"
  local via=()
  [ -z "$host" ] || via=(--connect-to "$host:443:$alb:443")
  curl -fsS ${via[@]+"${via[@]}"} --retry 30 --retry-delay 10 --retry-all-errors --max-time 10 "$origin/" | grep -q 'id="root"' ||
    die "the page at $origin doesn't answer"
  if [ -n "$host" ]; then
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: $host" "http://$alb/")" = 301 ] ||
      die "HTTP on the ALB doesn't redirect to HTTPS"
    curl -fsSI "${via[@]}" --max-time 10 "$origin/" | grep -qi '^strict-transport-security:' ||
      die "the page at $origin has no Strict-Transport-Security header"
  fi
  # An Application without its ServiceMonitor or ScaledObject is Synced and Healthy all the same (ADR 0183).
  step "Each service has its metrics and its scaling"
  bash deploy/wait-add-on-kinds.sh "$ctx" prod || exit 1
  printf '\nRarebit is up: %s\n' "$origin"
  [ -z "$host" ] ||
    printf 'A browser that asked for the domain in the last minute may still get the standby page (DNS answers live 60 s)\n'
  printf 'It costs about %s/h until: bash platform/env.sh down, or the nightly teardown (docs/cost.md)\n' "\$0.37"
  [ "$alerts_missing" = 0 ] ||
    printf 'Alerts: a destination is missing (warning above): alerts still show in Alertmanager and Grafana, and reach no one there\n'
  [ "$trigger_missing" = 0 ] ||
    printf 'Teardown: the nightly trigger is missing (warning above): take prod down yourself; GitHub'\''s schedule alone often skips a night\n'
  printf 'Argo CD: kubectl --context %s -n argocd port-forward svc/argocd-server 8091:80, then http://127.0.0.1:8091 as admin\n' "$ctx"
  printf '         (password: kubectl --context %s -n argocd get secret argocd-initial-admin-secret -o jsonpath={.data.password} | base64 -d)\n' "$ctx"
  printf 'Grafana: kubectl --context %s -n monitoring port-forward svc/kube-prometheus-stack-grafana 8092:80, then http://127.0.0.1:8092 as admin\n' "$ctx"
  printf '         (password: aws ssm get-parameter --name /rarebit/prod/grafana-admin-password --with-decryption --query Parameter.Value --output text)\n'
}

# A base backup of Postgres right before the cluster goes (ADR 0073): the WAL archive already holds every
# change but the last few minutes, and this ends with a switch to a new WAL file, so the next cluster
# restores up to now. Returns 1 when it didn't finish.
backup_postgres() {
  local name phase end
  kc -n "$ns" get cluster.postgresql.cnpg.io rarebit-pg >/dev/null 2>&1 || {
    echo "  no Postgres cluster: nothing to back up"
    return 0
  }
  [ -n "$(kc -n "$ns" get cluster.postgresql.cnpg.io rarebit-pg -o jsonpath='{.spec.backup.barmanObjectStore.destinationPath}')" ] || {
    echo "  this Postgres cluster has no backups set"
    return 0
  }
  # CloudNativePG runs one backup at a time, and a backup that found the WAL archive failing stays in
  # walArchivingFailing for good: it never started and holds nothing, but it blocks every later one
  # (prod, 2026-11-30). It goes first.
  local stuck
  stuck="$(kc -n "$ns" get backups.postgresql.cnpg.io \
    -o jsonpath='{range .items[?(@.status.phase=="walArchivingFailing")]}{.metadata.name}{" "}{end}')"
  if [ -n "$stuck" ]; then
    echo "  deleting backups stuck in walArchivingFailing (never started, nothing in S3): $stuck"
    # shellcheck disable=SC2086 # one name per word
    kc -n "$ns" delete backups.postgresql.cnpg.io $stuck
  fi
  name="before-down-$(date -u +%Y%m%d%H%M%S)"
  kc apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $name
  namespace: $ns
spec:
  method: barmanObjectStore
  cluster:
    name: rarebit-pg
EOF
  end=$((SECONDS + 900))
  while :; do
    phase="$(kc -n "$ns" get backup.postgresql.cnpg.io "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in
      completed)
        echo "  $name: completed"
        return 0
        ;;
      failed)
        echo "  $name: failed: $(kc -n "$ns" get backup.postgresql.cnpg.io "$name" -o jsonpath='{.status.error}')" >&2
        return 1
        ;;
    esac
    [ "$SECONDS" -lt "$end" ] || {
      echo "  $name: not completed after 15 min (phase ${phase:-none})" >&2
      return 1
    }
    printf '  %s: %s\n' "$name" "${phase:-pending}"
    sleep 10
  done
}

# Whether this cluster's generation already has a finished base backup: then its WAL archive holds every
# change but the last few minutes, even without the last backup (ADR 0073).
postgres_has_a_backup() {
  [ -n "$(kc -n "$ns" get cluster.postgresql.cnpg.io rarebit-pg -o jsonpath='{.status.firstRecoverabilityPoint}' 2>/dev/null)" ]
}

# Keeps Postgres's volume when its data is nowhere else: its PersistentVolume is set to Retain, so deleting
# the cluster leaves the EBS volume (2 GiB, cents a month). Prints the volume's ID.
keep_postgres_volume() {
  local pv volume
  pv="$(kc -n "$ns" get pvc -l cnpg.io/cluster=rarebit-pg -o jsonpath='{.items[0].spec.volumeName}')" || return 1
  [ -n "$pv" ] || return 1
  kc patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null || return 1
  volume="$(kc get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}')" || return 1
  echo "$volume"
}

# delete_scaledobjects: the services' ScaledObjects (ADR 0101), before their Deployments, so KEDA doesn't scale
# a Deployment that's being deleted. KEDA holds each with a finalizer it removes itself; with KEDA down (its
# operator out of memory, its pod not scheduled) the delete would wait forever, and so would every later down,
# the nightly one included, with the cluster billing. After 2 minutes the finalizers are cleared instead: the
# cluster goes too, and a ScaledObject holds nothing outside it.
delete_scaledobjects() {
  local sel=app.kubernetes.io/part-of=rarebit,app.kubernetes.io/managed-by=Helm left
  kc -n "$ns" delete scaledobject -l "$sel" --ignore-not-found --wait=false >/dev/null
  kc -n "$ns" wait scaledobject -l "$sel" --for=delete --timeout=2m >/dev/null 2>&1 && return 0
  for left in $(kc -n "$ns" get scaledobject -l "$sel" -o name); do
    echo "  $left: KEDA didn't release it within 2 minutes; clearing its finalizers" >&2
    kc -n "$ns" patch "$left" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  done
}

# delete_logs: Loki's StatefulSet and its claims (ADR 0139), so the volume goes while the EBS CSI driver still
# runs. The claim would go with the StatefulSet anyway (its retention policy, deploy/platform/loki); deleting
# every claim of the logging namespace (Loki's only) covers a StatefulSet made without that policy. The logs go
# with the volume, as the privacy notice says.
delete_logs() {
  local out
  # No logging namespace (its add-on never synced): nothing to delete. The teardown's role has rights there only
  # in a namespace that exists (deploy/platform/teardown-access, ADR 0151), so the delete itself would be refused.
  # Any other error stops here: a claim left behind would keep its volume after the cluster goes.
  if ! out="$(kc get namespace logging -o name 2>&1)"; then
    [[ $out == *NotFound* ]] || die "couldn't read the logging namespace: $out"
    echo "  no logging namespace: no logs to delete"
    return 0
  fi
  kc -n logging delete statefulset loki --ignore-not-found --wait --timeout=5m
  kc -n logging delete pvc --all --ignore-not-found --wait --timeout=5m
}

# logs_volumes: the volumes bound to claims of the logging namespace, one name per line
logs_volumes() {
  kc get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="logging")]}{.metadata.name}{"\n"}{end}'
}

down() {
  if [ "$yes" = 0 ]; then
    local answer
    read -r -p "Tear prod down? The game goes offline; Postgres is backed up first, the rest is deleted. Type down to continue: " answer
    [ "$answer" = down ] || die "stopped; nothing changed"
  fi

  # What the controllers made (the ALB, Postgres's volume, Karpenter's nodes) is deleted by the same
  # controllers, so it goes while they still run, and before the cluster. Without a cluster, there's
  # nothing of theirs left to delete this way.
  local state incluster=0 kept_volume="" unit gitops_destroyed=0
  # A lock on any unit stops the down before it deletes anything: an up may be applying that unit right now,
  # and the in-cluster cleanup below would take a quarter of an hour before Terraform found the lock.
  step "No unit is locked"
  for unit in gitops eks network; do check_lock "$unit"; done
  state="$(cluster_status)"
  if [ "$state" != NONE ]; then
    step "kubectl"
    # The cluster's destroy deletes the access entries before the cluster: when it stopped part way, kubectl
    # no longer gets in, and the rerun goes straight to Terraform (postmortems 2026-12-01 and 2026-12-10).
    if cluster_answers; then
      incluster=1
    else
      # kubectl's own error is just above: a timeout (the address), or Forbidden (the nightly teardown's rights,
      # deploy/platform/teardown-access, ADR 0151).
      unit_destroyed gitops || gitops_destroyed=$?
      case "$gitops_destroyed" in
        0) echo "  kubectl can't get in, and the gitops unit is already destroyed, so the in-cluster cleanup ran: on to the cluster" >&2 ;;
        2) die "the cluster doesn't answer, and the gitops unit's state couldn't be read (no state, or no access to the bucket): is RAREBIT_ADMIN_CIDR still your address? (runbook: kubectl times out)" ;;
        *) die "the cluster doesn't answer, and the gitops unit isn't destroyed yet: is RAREBIT_ADMIN_CIDR still your address, or, in the nightly teardown, did the add-on teardown-access sync? (runbook: kubectl times out; Forbidden from kubectl)" ;;
      esac
    fi
  fi
  if [ "$incluster" = 1 ]; then
    # Since ADR 0058 a deleted Application leaves its workloads, and Argo CD would put back what's deleted
    # below: its controllers stop first.
    step "Argo CD stops syncing"
    if kc get namespace argocd >/dev/null 2>&1; then
      kc -n argocd scale statefulset argocd-application-controller --replicas=0
      kc -n argocd scale deployment argocd-applicationset-controller --replicas=0
      # Gone already counts: wait fails when no pod matches.
      kc -n argocd wait pod -l 'app.kubernetes.io/name in (argocd-application-controller,argocd-applicationset-controller)' \
        --for=delete --timeout=2m 2>/dev/null || [ -z "$(kc -n argocd get pod -o name \
        -l 'app.kubernetes.io/name in (argocd-application-controller,argocd-applicationset-controller)')" ] ||
        die "Argo CD's controllers still run: what's deleted next would come back"
    fi
    # The kinds the rarebit project allows (deploy/argocd/apps/projects.yaml; deploy/test/render.sh
    # checks this list against it), so nothing of a service is left: its Ingress takes the ALB with it.
    # Only the shared chart's objects (managed-by Helm): CloudNativePG's own Services and service account,
    # which carry part-of too, stay until the cluster goes, so its last backup still has its role.
    # A kind from an add-on's CRD is left out when the cluster doesn't serve it (the add-on never synced):
    # kubectl refuses a delete that names an unknown kind, whole, so every later down would stop here too.
    # The core kinds are always named: skipping the Ingress on a passing API error would leave the ALB behind.
    # ScaledObjects go first, on their own (delete_scaledobjects).
    step "Services, and the ALB with their Ingresses"
    local kinds=scaledobject,deployment,job,service,serviceaccount,ingress,poddisruptionbudget,servicemonitor
    local -A crd_of=([scaledobject]=scaledobjects.keda.sh [servicemonitor]=servicemonitors.monitoring.coreos.com)
    local served="" kind
    for kind in ${kinds//,/ }; do
      if [ -n "${crd_of[$kind]:-}" ] && ! kc get crd "${crd_of[$kind]}" >/dev/null 2>&1; then
        echo "  no ${kind}s to delete: the cluster doesn't serve the kind" >&2
        continue
      fi
      if [ "$kind" = scaledobject ]; then
        delete_scaledobjects
        continue
      fi
      served+="${served:+,}$kind"
    done
    kc -n "$ns" delete "$served" -l app.kubernetes.io/part-of=rarebit,app.kubernetes.io/managed-by=Helm \
      --ignore-not-found --wait --timeout=5m
    wait_gone "the ALB, its target groups and security groups" 600 controller_leftovers
    # The services are gone, so nothing writes any more: the last backup holds everything (ADR 0073).
    step "Postgres's last backup"
    if ! backup_postgres; then
      [ "$yes" = 1 ] || die "the backup didn't finish (runbook: Postgres's backup fails). Fix it and run again, or run with --yes to go on without it"
      if postgres_has_a_backup; then
        echo "  going on without it (--yes): this generation's earlier backup and its WAL archive hold all but the last few minutes" >&2
      else
        # Nothing of this generation is in S3: its data is only on the volume, which stays.
        kept_volume="$(keep_postgres_volume)" || die "the backup failed, this generation has none, and Postgres's volume couldn't be kept: stopping before anything is deleted"
        echo "  kept Postgres's volume $kept_volume: this generation has no backup (runbook: Postgres's volume was kept)" >&2
      fi
    fi
    # Its own wait: the one below for every volume is skipped when Postgres's volume is kept.
    step "The logs and their volume"
    delete_logs
    wait_gone "the logs' volume" 600 logs_volumes
    step "Postgres and its volume"
    if kc get crd clusters.postgresql.cnpg.io >/dev/null 2>&1; then
      kc -n "$ns" delete cluster.postgresql.cnpg.io rarebit-pg --ignore-not-found --wait --timeout=5m
    fi
    [ -n "$kept_volume" ] || wait_gone "Postgres's volume" 600 kc get pv -o name
    # Karpenter drains and terminates its nodes, then removes the instance profile it made for them,
    # which would otherwise stop the node role's deletion (ADR 0072).
    step "Karpenter's nodes"
    if kc get crd nodepools.karpenter.sh >/dev/null 2>&1; then
      kc delete nodepools.karpenter.sh --all --wait --timeout=10m
      wait_gone "Karpenter's node claims" 600 kc get nodeclaims.karpenter.sh -o name
      kc delete ec2nodeclasses.karpenter.k8s.aws --all --wait --timeout=5m
    fi
    wait_gone "Karpenter's instances" 600 karpenter_instances
  fi

  # An ALB or instance left in the VPC makes the network's destroy hang, and nothing would delete it any more.
  step "Nothing the controllers made is left"
  local left
  left="$({ controller_leftovers && karpenter_instances; } | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  [ -z "$left" ] || die "still there: $left. Delete them by hand (runbook: Tear down, leak check), then run again"

  # The ALB is gone: the record of prod's domain to it goes too, when prod has a domain, and the standby page answers
  # alone (ADRs 0161, 0186). A failure only warns: it must never leave prod up, billing.
  step "Prod's domain"
  local domain_left=0
  unpoint_domain || {
    domain_left=1
    echo "  warning: the domain's record to prod is still there (runbook eks.md: Tear down, the domain)" >&2
  }

  if [ "$incluster" = 1 ]; then
    step "The gitops unit (Argo CD goes with the cluster)"
    forget_releases
    destroy_unit gitops
  elif [ "$state" = NONE ]; then
    echo "no cluster: skipping the gitops unit (runbook: the cluster went before the gitops unit)" >&2
  fi
  step "Cluster (about 10 min)"
  destroy_unit eks
  step "Network (about 3 min)"
  destroy_unit network
  step "Leak check"
  local kept=""
  [ -z "$kept_volume" ] || kept=". The Postgres volume $kept_volume is kept on purpose: its data has no backup (runbook: Postgres's volume was kept)"
  leftovers || die "something is left, and it may bill (runbook: Tear down, leak check)$kept"
  printf '\nprod is down. Nothing that bills by the hour is left; Postgres waits in S3 for the next up.\n'
  [ "$domain_left" = 0 ] ||
    printf 'The domain: its record to the deleted ALB is still there (warning above): delete it by hand (runbook eks.md: Tear down, the domain), or players may get an error instead of the standby page\n'
}

status() {
  local state
  state="$(cluster_status)"
  echo "cluster $cluster: $state"
  if [ "$state" = ACTIVE ]; then
    use_cluster
    kc get nodes --no-headers -L karpenter.sh/capacity-type,node.kubernetes.io/instance-type
    local alb host
    alb="$(kc -n "$ns" get ingress web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    host="$(kc -n "$ns" get ingress web -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true)"
    if [ -n "$alb" ] && [ -n "$host" ]; then echo "link: https://$host (the ALB: $alb)"
    elif [ -n "$alb" ]; then echo "link: http://$alb"
    else echo "link: none (no Ingress yet)"; fi
    echo "Argo CD:"
    kc -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status --no-headers 2>/dev/null ||
      echo "  no Argo CD yet"
  fi
  echo "what exists:"
  leftovers || echo "(it bills while it's up: about \$0.37/h, docs/cost.md)"
}

cmd="${1:-}"
[ $# -eq 0 ] || shift
yes=0
for arg in "$@"; do
  case "$arg" in
    --yes | -y) yes=1 ;;
    *) usage ;;
  esac
done
case "$cmd" in
  up | down | status) ;;
  *) usage ;;
esac
[ "$yes" = 0 ] || export TG_NON_INTERACTIVE=true
cd "$(dirname "$0")/.."

on_exit() {
  local rc=$?
  [ "$rc" = 0 ] || [ "$current" = start ] || printf '\nenv: %s stopped at: %s [%dm%02ds]. Fix the cause, then run the same command again.\n' \
    "$cmd" "$current" $((SECONDS / 60)) $((SECONDS % 60)) >&2
}
trap on_exit EXIT

preflight
"$cmd"
