#!/usr/bin/env bash
# Empties the AWS account of what costs money while the game runs elsewhere (ADR 0186). For a person only: never
# CI, never an agent (docs/runbooks/aws-on-demand.md → Empty the account).
#
#   bash platform/aws-empty.sh list     what can bill, in every enabled region, and a verdict (read-only)
#   bash platform/aws-empty.sh empty    destroys the standby page, the image repositories, Postgres's backups, the
#                                       audit trail and the domain's hosted zone, with everything in them, after one
#                                       typed confirmation; then list. It can't be undone. The zone stays while
#                                       anybody is still sent to it, and a later run takes it.
#
# empty exits 0 when all five are gone, 3 when only the zone had to stay, and anything else when it stopped.
# list exits 0 when nothing it knows of can bill, 1 when something can, and 2 when a check failed: "couldn't check"
# is never taken for "nothing there".
#
# In WSL, from the repo root (mise's tools and .mise.local.toml), right after `aws login --profile rarebit`. Every
# step can run again: a run that was cut off goes on from where it stopped, since what's left is read from each
# unit's state. The units' code stays, so any of them comes back with an apply; what they held doesn't.
#
# Left alone on purpose, because they cost nothing: github-oidc, cost-alerts, alerting, teardown-trigger, and the
# state bucket (kilobytes), which remembers all of them.
# shellcheck disable=SC2016 # jq programs, and their variables, in single quotes throughout
set -euo pipefail
shopt -s inherit_errexit

region=eu-central-1
export AWS_REGION="$region" AWS_PAGER="" AWS_PROFILE=rarebit

# What empty destroys, in this order: the hosted zone last, since it may have to wait. platform/env.sh down takes care
# of prod. infra/live/root.hcl's destroyable lists the same units.
empty_units=(_global/standby-page _global/ecr _global/backups _global/audit)
dns_unit=_global/dns
shared_hcl=infra/live/_global/shared.hcl

die() {
  printf 'aws-empty: %s\n' "$*" >&2
  exit 2
}
usage() { die "usage: bash platform/aws-empty.sh list|empty"; }

current=start
step() {
  current="$*"
  printf '\n== %s  [%dm%02ds]\n' "$*" $((SECONDS / 60)) $((SECONDS % 60))
}

# hide: the account's ID out of what this script prints. Terraform's own output, during a destroy, still names it
hide() { printf '%s' "${1//$RAREBIT_AWS_ACCOUNT_ID/<account>}"; }

at_a_terminal() { [ -t 0 ] && [ -t 1 ]; }

# confirm <what to type>: nothing is destroyed without it
confirm() {
  local answer=""
  at_a_terminal || die "a person at a terminal runs this: nothing changed"
  read -r -p "Type \"$1\" to go on: " answer || true
  [ "$answer" = "$1" ] || die "stopped; nothing changed"
}

preflight() {
  local tool account
  [ -z "${CI:-}" ] || die "a person runs this, never CI"
  # Claude Code sets CLAUDECODE in the shells it runs commands in. Not a barrier, a reminder: the rule is CLAUDE.md's
  [ "$cmd" = list ] || [ -z "${CLAUDECODE:-}" ] || die "a person runs $cmd in their own terminal, never an agent (CLAUDE.md, rule 2)"
  for tool in aws terragrunt terraform curl jq; do
    command -v "$tool" >/dev/null || die "$tool isn't on PATH: run this in WSL from the repo root, after mise install"
  done
  [[ ${RAREBIT_AWS_ACCOUNT_ID:-} =~ ^[0-9]{12}$ ]] || die "RAREBIT_AWS_ACCOUNT_ID isn't set (.mise.local.toml)"
  account="$(aws sts get-caller-identity --query Account --output text)" ||
    die "AWS doesn't know you: aws login --profile rarebit"
  [ "$account" = "$RAREBIT_AWS_ACCOUNT_ID" ] || die "logged in to another AWS account: this runs only in the project account"
}

# ---- The units and their state -----------------------------------------------------------------------

state_bucket() { printf 'rarebit-tfstate-%s-%s' "$RAREBIT_AWS_ACCOUNT_ID" "$region"; }

# read_state <unit>: the unit's state from S3, as infra/live/root.hcl stores it, checked to be one. An object that
# doesn't exist is a unit that was never applied: an empty state. Anything else that goes wrong stops the script. The
# caller has checked that the bucket is there, which a missing object alone doesn't say.
read_state() {
  local out err status=0
  err="$(mktemp)"
  out="$(aws s3 cp --only-show-errors "s3://$(state_bucket)/$1/terraform.tfstate" - 2>"$err")" || status=$?
  if [ "$status" != 0 ]; then
    if grep -qE '\(404\)|NoSuchKey' "$err"; then
      out='{"resources":[]}'
    else
      out="$(hide "$(cat "$err")")"
      rm -f "$err"
      die "couldn't read the state of $1, so nothing was assumed: $out"
    fi
  fi
  rm -f "$err"
  jq -e '(.resources | type) == "array"' <<<"$out" >/dev/null 2>&1 || die "the state of $1 isn't a Terraform state"
  printf '%s' "$out"
}

state_bucket_exists() {
  aws s3api head-bucket --bucket "$(state_bucket)" >/dev/null 2>&1 ||
    die "couldn't read the state bucket, which knows what each unit made: nothing changed"
}

# addresses <state> [jq condition on the resource and its attributes]: the managed resources in it, one per line
# (tr: Windows' jq ends its lines with CRLF)
addresses() {
  jq -r '.resources[] | select(.mode == "managed") | . as $r | (.instances // [])[] | (.attributes // {}) as $a | select('"${2:-true}"') |
    (if $r.module then $r.module + "." else "" end) + $r.type + "." + $r.name +
    (if .index_key == null then "" else "[" + (.index_key | tojson) + "]" end)' <<<"$1" | tr -d '\r'
}

# check_lock <unit>: stops when the unit's state is locked. A run that was cut off leaves its lock behind; so does one
# that still runs, and only a person can tell, so this prints the command and never runs it (CLAUDE.md, rule 2).
# Only a missing object means there's no lock: prod's may be all that shows an up that has saved no state yet.
check_lock() {
  local lock id err status=0
  err="$(mktemp)"
  lock="$(aws s3 cp --only-show-errors "s3://$(state_bucket)/$1/terraform.tfstate.tflock" - 2>"$err")" || status=$?
  if [ "$status" != 0 ]; then
    if grep -qE '\(404\)|NoSuchKey' "$err"; then
      rm -f "$err"
      return 0
    fi
    lock="$(hide "$(cat "$err")")"
    rm -f "$err"
    die "couldn't tell whether $1 is locked, so nothing was assumed: $lock"
  fi
  rm -f "$err"
  id="$(jq -r '.ID // empty' <<<"$lock" 2>/dev/null)" || id=""
  [[ $id =~ ^[0-9a-f-]{36}$ ]] || id="<the lock's ID>"
  die "$1 is locked: another run may still hold it. Only if none is running, a run that was cut off left the lock: release it with
  cd infra/live/$1 && terragrunt run -- force-unlock -force $id
then run the same command again"
}

# tg <unit> <apply|destroy> [argument...]: one command that names its unit, the only way past the guards on a _global
# unit (infra/live/root.hcl's destroying). Its own plan isn't asked about again: the confirmation covered it.
tg() {
  local unit=$1
  shift
  (cd "infra/live/$unit" && RAREBIT_DESTROY_UNIT="$unit" TG_NON_INTERACTIVE=true terragrunt "$1" -auto-approve "${@:2}")
}

# destroy_unit <unit>: from wherever an earlier run stopped.
#   1. A bucket, repository or hosted zone that would refuse to go with what it holds is told not to, in an apply of
#      that resource alone: Terraform reads force_destroy and force_delete from the state, not from the code. Only what
#      the state still has, so an interrupted run never makes one again.
#   2. The destroy. Then the state is read again: Terragrunt ends with success, having done nothing, when a guard
#      leaves the unit out.
destroy_unit() {
  local unit=$1 state left forced targets=()
  check_lock "$unit"
  state="$(read_state "$unit")"
  left="$(addresses "$state")"
  if [ -z "$left" ]; then
    echo "  $unit: nothing left of it, skipped"
    return 0
  fi
  forced="$(addresses "$state" '(($r.type == "aws_s3_bucket" or $r.type == "aws_route53_zone") and $a.force_destroy != true) or ($r.type == "aws_ecr_repository" and $a.force_delete != true)')"
  if [ -n "$forced" ]; then
    mapfile -t targets <<<"$forced"
    tg "$unit" apply "${targets[@]/#/-target=}" || die "$unit: the apply before its destroy failed; nothing of it was destroyed"
  fi
  tg "$unit" destroy || die "$unit: its destroy stopped part way"
  state="$(read_state "$unit")"
  left="$(addresses "$state")"
  [ -z "$left" ] || die "$unit: Terragrunt says it's done, but its state still has: $(tr '\n' ' ' <<<"$left")"
  echo "  $unit: destroyed"
}

# ---- list: what can bill ------------------------------------------------------------------------------

# Each check writes records: "found|kept|unknown <tab> where <tab> what <tab> which", and check_region ends with "done".
record() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$(printf '%s' "$4" | tr '\n\t' '  ')"; }

# ask <region> <what> <jq filter: one line for each thing found> <aws arguments...>
# In JSON, filtered here, so the tests' stubs go through the same filters. A call that fails is "unknown", but for a
# service the account never turned on, or one AWS keeps from a free account (registering domains): there's nothing of
# it. A call that succeeds with an empty answer prints nothing at all, not {}: that's how the CLI says there is none.
ask() {
  local where=$1 what=$2 filter=$3 out lines line err="$work/$BASHPID.err"
  shift 3
  if ! out="$(aws "$@" --region "$where" --output json 2>"$err")"; then
    grep -qE 'OptInRequired|SubscriptionRequiredException|Free Tier accounts are not supported for this service' "$err" ||
      record unknown "$where" "$what" "$(tail -c 300 "$err")"
    return 0
  fi
  [ -n "$out" ] || out='{}'
  if ! lines="$(jq -er "[$filter] | if length == 0 then \"\" else .[] end" <<<"$out" 2>"$err")"; then
    record unknown "$where" "$what" "an answer that couldn't be read"
    return 0
  fi
  while IFS= read -r line; do
    [ -z "$line" ] || record found "$where" "$what" "$line"
  done <<<"$(tr -d '\r' <<<"$lines")"
}

# The account's own keys only: AWS's managed ones are free, and list-keys doesn't tell them apart.
ask_keys() {
  local where=$1 keys key what="KMS key, by the month" err="$work/$BASHPID.err"
  if ! keys="$(aws kms list-keys --region "$where" --output json 2>"$err")" ||
    ! keys="$(jq -er '[(.Keys // [])[] | .KeyId] | join(" ")' <<<"${keys:-"{}"}" 2>>"$err")"; then
    record unknown "$where" "$what" "$(tail -c 300 "$err")"
    return 0
  fi
  for key in $keys; do
    ask "$where" "$what" '.KeyMetadata | select(.KeyManager != "AWS" and .KeyState != "PendingDeletion") | .KeyId' \
      kms describe-key --key-id "${key%$'\r'}"
  done
}

# What the project could have made, and the usual ways an account bills when nobody looks
check_region() {
  local r=$1
  ask "$r" "EKS cluster, by the hour" '(.clusters // [])[]' eks list-clusters
  ask "$r" "EC2 instance, by the hour" '(.Reservations // [])[].Instances[] | "\(.InstanceId) \(.InstanceType)"' \
    ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped
  ask "$r" "EBS volume, by the GB" '(.Volumes // [])[] | "\(.VolumeId), \(.Size) GiB"' ec2 describe-volumes
  ask "$r" "EBS snapshot, by the GB" '(.Snapshots // [])[] | "\(.SnapshotId), \(.VolumeSize) GiB"' \
    ec2 describe-snapshots --owner-ids self
  ask "$r" "public IPv4 address, by the hour" '(.Addresses // [])[] | .AllocationId // .PublicIp' ec2 describe-addresses
  ask "$r" "NAT gateway, by the hour" '(.NatGateways // [])[] | .NatGatewayId' \
    ec2 describe-nat-gateways --filter Name=state,Values=pending,available,deleting
  ask "$r" "VPC endpoint, by the hour" '(.VpcEndpoints // [])[] | select(.VpcEndpointType != "Gateway") | .VpcEndpointId' \
    ec2 describe-vpc-endpoints
  ask "$r" "load balancer, by the hour" '(.LoadBalancers // [])[] | .LoadBalancerName' elbv2 describe-load-balancers
  ask "$r" "classic load balancer, by the hour" '(.LoadBalancerDescriptions // [])[] | .LoadBalancerName' \
    elb describe-load-balancers
  ask "$r" "RDS database, by the hour" '(.DBInstances // [])[] | .DBInstanceIdentifier' rds describe-db-instances
  ask "$r" "RDS or Aurora cluster, by the hour" '(.DBClusters // [])[] | .DBClusterIdentifier' rds describe-db-clusters
  ask "$r" "RDS snapshot, by the GB" '(.DBSnapshots // [])[] | .DBSnapshotIdentifier' \
    rds describe-db-snapshots --snapshot-type manual
  ask "$r" "Aurora snapshot, by the GB" '(.DBClusterSnapshots // [])[] | .DBClusterSnapshotIdentifier' \
    rds describe-db-cluster-snapshots --snapshot-type manual
  ask "$r" "ElastiCache cluster, by the hour" '(.CacheClusters // [])[] | .CacheClusterId' elasticache describe-cache-clusters
  ask "$r" "ElastiCache serverless cache, by the hour" '(.ServerlessCaches // [])[] | .ServerlessCacheName' \
    elasticache describe-serverless-caches
  ask "$r" "EFS file system, by the GB" '(.FileSystems // [])[] | .FileSystemId' efs describe-file-systems
  ask "$r" "DynamoDB table, by the GB and request" '(.TableNames // [])[]' dynamodb list-tables
  ask "$r" "ECR repository, its images by the GB" '(.repositories // [])[] | .repositoryName' ecr describe-repositories
  ask "$r" "CloudWatch logs, by the GB" '(.logGroups // [])[] | select((.storedBytes // 0) > 0) | "\(.logGroupName), \(.storedBytes) bytes"' \
    logs describe-log-groups
  ask "$r" "secret in Secrets Manager, by the month" '(.SecretList // [])[] | .Name' secretsmanager list-secrets
  ask "$r" "advanced SSM parameter, by the month" '(.Parameters // [])[] | .Name' \
    ssm describe-parameters --parameter-filters Key=Tier,Option=Equals,Values=Advanced
  ask "$r" "CloudTrail Lake store, by the GB" '(.EventDataStores // [])[] | .Name // .EventDataStoreArn' \
    cloudtrail list-event-data-stores
  ask_keys "$r"
  # Everything Terraform makes here is tagged with the project's name (default_tags): whatever none of the checks
  # above covers, but for what's free.
  ask "$r" "something else tagged rarebit" '(.ResourceTagMappingList // [])[] | .ResourceARN | select((split(":")[2]) as $s |
    ["acm", "backup", "budgets", "ce", "cloudfront", "cloudtrail", "dynamodb", "ec2", "ecr", "eks", "elasticache", "elasticfilesystem",
     "elasticloadbalancing", "iam", "kms", "logs", "rds", "route53", "s3", "secretsmanager", "ssm"] | index($s) == null)' \
    resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=rarebit
  echo 'done'
}

# What belongs to no region. The calls go to us-east-1, where these services answer, but for the buckets'.
check_global() {
  local r=us-east-1 bucket size out
  ask "$r" "hosted zone, \$0.50 a month from its first day" '(.HostedZones // [])[] | .Name' route53 list-hosted-zones
  ask "$r" "Route 53 health check, by the month" '(.HealthChecks // [])[] | .Id' route53 list-health-checks
  ask "$r" "registered domain, renewed by the year" '(.Domains // [])[] | .DomainName' route53domains list-domains
  ask "$r" "CloudFront distribution, by the request" '(.DistributionList.Items // [])[] | .Id' cloudfront list-distributions
  # Trails: one copy of the management events is free, its files in S3 and the data events aren't
  ask "$region" "CloudTrail trail, its files and data events" '(.Trails // [])[] | "\(.Name) (\(.HomeRegion))"' cloudtrail list-trails
  bucket="$(state_bucket)"
  ask "$region" "S3 bucket, by the GB" '(.Buckets // [])[] | .Name' s3api list-buckets |
    while IFS= read -r out; do
      [ "${out##*$'\t'}" = "$bucket" ] || { printf '%s\n' "$out" && continue; }
      if size="$(aws s3api list-object-versions --bucket "$bucket" --output json 2>/dev/null |
        jq -er '[(.Versions // [])[].Size] | add // 0 | . / 1024 | ceil')"; then
        record kept "$region" "the state bucket" "${size%$'\r'} KB, well under \$0.01 a month"
      else
        record unknown "$region" "the state bucket's size" "couldn't be read"
      fi
    done
  echo 'done'
}

# The account's plan: a free one can't be charged at all, and ends by itself. For information: the verdict doesn't
# lean on it.
account_plan() {
  local plan
  plan="$(aws freetier get-account-plan-state --region us-east-1 --output json 2>/dev/null |
    jq -er '"\(.accountPlanType) (\(.accountPlanStatus))" +
      (if .accountPlanExpirationDate then ", ends \(.accountPlanExpirationDate | tostring | .[0:10])" else "" end) +
      (if .accountPlanRemainingCredits.amount then ", \(.accountPlanRemainingCredits.amount) credits left" else "" end)')" || plan=""
  case "$plan" in
    FREE*) echo "The account's plan: ${plan%$'\r'}. A free plan is never charged: it ends instead" ;;
    PAID*) echo "The account's plan: ${plan%$'\r'}. What's found below bills the card on file" ;;
    *) echo "The account's plan: couldn't read it (the console: Billing and Cost Management → Free tier)" ;;
  esac
}

# list: 0 nothing can bill, 1 something can, 2 a check failed
list() {
  local regions r all where what which found unknown
  step "What can bill, in every enabled region"
  account_plan
  regions="$(aws ec2 describe-regions --region "$region" --output json | jq -er '[(.Regions // [])[].RegionName] | join(" ")')" ||
    die "couldn't list the enabled regions"
  regions="${regions%$'\r'}"
  [[ " $regions " == *" $region "* && " $regions " == *" us-east-1 "* ]] || die "couldn't list the enabled regions: got '$regions'"
  work="$(mktemp -d)"
  echo "Checking $(wc -w <<<"$regions") regions at the same time (a minute or two)"
  for r in $regions; do check_region "$r" >"$work/$r.records" 2>"$work/$r.stderr" & done
  check_global >"$work/global.records" 2>"$work/global.stderr" &
  wait
  # A check that ended early said nothing about the rest: that isn't "nothing found".
  for r in $regions global; do
    if [ "$(tail -n 1 "$work/$r.records")" = "done" ]; then sed -i '$d' "$work/$r.records"; else
      record unknown "$r" "every check after the last one shown" "it stopped early" >>"$work/$r.records"
    fi
  done
  all="$(cat "$work"/*.records)"
  rm -rf "$work"
  found="$(grep -c '^found' <<<"$all")" || found=0
  unknown="$(grep -c '^unknown' <<<"$all")" || unknown=0
  while IFS=$'\t' read -r r where what which; do
    case "$r" in
      found) printf '  found: %s: %s: %s\n' "$where" "$what" "$(hide "$which")" ;;
      kept) printf '  kept on purpose: %s: %s: %s\n' "$where" "$what" "$(hide "$which")" ;;
      unknown) printf '  COULD NOT CHECK: %s: %s: %s\n' "$where" "$what" "$(hide "$which")" ;;
    esac
  done <<<"$(sort -s -k1,1 <<<"$all")"
  if [ "$unknown" -gt 0 ]; then
    printf '\nVERDICT: unknown. %d checks failed (above), and %d things can bill. Run it again\n' "$unknown" "$found"
    return 2
  elif [ "$found" -gt 0 ]; then
    printf '\nVERDICT: %d things can bill (above)\n' "$found"
    return 1
  fi
  printf '\nVERDICT: nothing can bill but the state bucket, of all this script knows to look for. The last word is the console: Billing and Cost Management → Bills\n'
}

# ---- empty --------------------------------------------------------------------------------------------

# name_servers <resolver's URL> <name>: whom a public resolver asks for the domain, on one line, lowercase. Fails when
# it doesn't answer, or knows none.
name_servers() {
  local out
  out="$(curl -fsS --max-time 20 -H 'accept: application/dns-json' "$1?name=$2&type=NS")" || return 1
  jq -er 'if .Status == 0 then [(.Answer // [])[] | select(.type == 2) | .data | ascii_downcase]
    | if length == 0 then error("none") else join(" ") end else error("status") end' <<<"$out" 2>/dev/null
}

# left_aws <name>: whether nobody is sent to AWS for the domain any more. The registry (.app is Google's) says whom it
# delegates to now; two public resolvers say whom they still remember, for up to 48 hours. Prints what each says; no
# answer isn't a yes. (Called in a condition, where set -e is off: every failure is handled here.)
left_aws() {
  local name=$1 out where left=0
  if [[ ! $name =~ ^([a-z0-9-]+\.)+[a-z0-9-]+$ ]]; then
    echo "  the zone's name in the state isn't a domain's: '$name'"
    return 1
  fi
  for where in "the registry" https://dns.google/resolve https://cloudflare-dns.com/dns-query; do
    if [ "$where" = "the registry" ]; then
      out="$(curl -fsS --max-time 20 "https://pubapi.registry.google/rdap/domain/$name" |
        jq -er '[.nameservers[].ldhName | ascii_downcase] | if length == 0 then error("none") else join(" ") end' 2>/dev/null)" || out=""
    else
      out="$(name_servers "$where" "$name")" || out=""
    fi
    # Only what a name can hold: it's printed, and it came from the network
    out="${out//[^a-z0-9. -]/}"
    case "$out" in
      "")
        printf '  %s doesn'\''t say who answers for %s\n' "$where" "$name"
        left=1
        ;;
      *awsdns*)
        printf '  %s still sends people to AWS for %s\n' "$where" "$name"
        left=1
        ;;
      *) printf '  %s: %s\n' "$where" "$out" ;;
    esac
  done
  return "$left"
}

# what_goes <unit>: what's lost with it
what_goes() {
  case "$1" in
    _global/standby-page) echo "  - the standby page: the files are in git" ;;
    _global/ecr) echo "  - every image in ECR, main's and pull requests'" ;;
    _global/backups) echo "  - every backup of Postgres, with all the data of the old test sessions: no cluster can be restored from them again" ;;
    _global/audit) echo "  - the audit trail and its year of logs, the record of who changed what in this account" ;;
    _global/dns) echo "  - the domain's hosted zone, with every record in it: a new one has other name servers" ;;
  esac
}

empty() {
  local unit state left zone in_code zone_stays=0 total=0 lost="" units=("${empty_units[@]}")
  step "Prod is down, and no unit is locked"
  state_bucket_exists
  # Prod's Postgres writes to the backups, and its last backup, in env.sh down, needs them
  for unit in prod/gitops prod/eks prod/network; do
    state="$(read_state "$unit")"
    left="$(addresses "$state")"
    [ -z "$left" ] || die "$unit is still up: bash platform/env.sh down first; nothing changed"
  done
  # An up in its first apply has saved no state yet: its lock is what shows it
  for unit in prod/gitops prod/eks prod/network "${empty_units[@]}" "$dns_unit"; do check_lock "$unit"; done

  # The zone in the state is the one that would go. Without one there's nobody to ask: what else is left of the unit
  # can go.
  step "Who answers for the domain"
  state="$(read_state "$dns_unit")"
  zone="$(jq -r '[.resources[] | select(.type == "aws_route53_zone") | (.instances // [])[].attributes.name // "?"] | join(" ")' <<<"$state" | tr -d '\r')"
  if [ -z "$zone" ]; then
    echo "  no hosted zone left"
  elif ! left_aws "${zone%.}"; then
    zone_stays=1
  else
    # Terraform would replace a zone whose name isn't the code's, which fails half way through
    in_code="$(sed -n 's/^  domain *= *"\([^"]*\)".*$/\1/p' "$shared_hcl")"
    [ "$in_code" = "${zone%.}" ] ||
      die "the hosted zone is ${zone%.}'s, but the domain in $shared_hcl is '$in_code': set it to ${zone%.} in your checkout for this run; nothing changed"
  fi
  [ "$zone_stays" = 1 ] || units+=("$dns_unit")

  step "What goes, for good"
  for unit in "${units[@]}"; do
    state="$(read_state "$unit")"
    left="$(addresses "$state")"
    [ -n "$left" ] || { echo "  $unit: nothing left of it" && continue; }
    total=$((total + $(wc -l <<<"$left")))
    lost+="$(what_goes "$unit")"$'\n'
    printf '  %s:\n' "$unit"
    while IFS= read -r left; do printf '    %s\n' "$(hide "$left")"; done <<<"$left"
  done
  if [ "$total" = 0 ] && [ "$zone_stays" = 1 ]; then
    echo "  nothing that can go yet"
  elif [ "$total" = 0 ]; then
    echo "  nothing: an earlier run finished"
  else
    printf "\nThis can't be undone. What goes with these resources:\n%s" "$lost"
    if [ "$zone_stays" = 1 ]; then
      printf '\nNOT the hosted zone: somebody may still be sent to it for %s (above). They get no answer once the standby page is gone\n' "${zone%.}"
    fi
    echo
    confirm "empty rarebit"
    for unit in "${units[@]}"; do
      step "$unit"
      destroy_unit "$unit"
    done
  fi
  # What's left is for the reader: the emptying itself is done, whatever list says or however it ends.
  (list) || true
  if [ "$zone_stays" = 1 ]; then
    cat <<EOF

NOT FINISHED: the hosted zone of ${zone%.} stays, and bills \$0.50 a month. Run this again once nobody is sent to it:
  - the registry still names AWS: switch the name servers at the registrar (docs/runbooks/aws-on-demand.md: Move the domain)
  - only a resolver does: it forgets within 48 hours of the switch, or at once when asked to, for the domain's NS records:
    https://dns.google/cache and https://one.one.one.one/purge-cache/
  - one of them never answers for it, because the domain has lapsed for example: destroy the zone by hand
    (docs/runbooks/aws-on-demand.md: Destroy one unit alone)
EOF
    return 3
  fi
}

cmd="${1:-}"
[ $# -eq 1 ] || usage
case "$cmd" in
  list | empty) ;;
  *) usage ;;
esac
cd "$(dirname "$0")/.."

on_exit() {
  local rc=$?
  # 3: empty has said what's left to do
  [ "$rc" = 0 ] || [ "$rc" = 3 ] || [ "$cmd" = list ] || [ "$current" = start ] || printf '\naws-empty: %s stopped at: %s [%dm%02ds]. Fix the cause, then run the same command again: it goes on from there.\n' \
    "$cmd" "$current" $((SECONDS / 60)) $((SECONDS % 60)) >&2
}
trap on_exit EXIT

preflight
"$cmd"
