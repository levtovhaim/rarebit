#!/usr/bin/env bash
# Tests for platform/aws-empty.sh, run by make check (the aws-empty-tests hook), ADR 0186. aws, curl and terragrunt are
# stubs: nothing here reaches AWS, a resolver or a real state. The terragrunt stub changes the made-up states the way
# Terraform would, so an interrupted run can be run again.
#
#   - empty destroys its four units, in order, each command naming its unit, after one typed confirmation; it stops
#     before the first of them on a wrong account, a prod that's up, a lock, or a state it couldn't read.
#   - domain destroys the zone only when nobody asks it any more and everybody gets the server's address.
#   - list only reads, and never calls something it couldn't check "nothing".
#
# At the end, controls: the script with one guard taken out, which must then do the harm the guard is there for. The
# four sections run at the same time, each with its own folder of states and answers.
# shellcheck disable=SC2016,SC2089,SC2090 # sed, jq and JSON in single quotes throughout
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
top="$(mktemp -d)"
trap 'rm -rf "$top"' EXIT
# The functions, without the dispatch
sed '/^cmd="\${1:-}"/,$d' "$here/aws-empty.sh" >"$top/lib.sh"
ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

account=000000000000
other_account=111111111111
server=9.9.9.9
domain="$(sed -n 's/^  domain *= *"\([^"]*\)".*$/\1/p' "$root/infra/live/_global/shared.hcl")"
units="_global/standby-page _global/ecr _global/backups _global/audit"

# ---- Made-up states ----------------------------------------------------------------------------------

resource() { # resource <type> <name> [attributes] [index key]
  jq -nc --arg t "$1" --arg n "$2" --argjson a "${3:-{\}}" --argjson k "${4:-null}" \
    '{mode: "managed", type: $t, name: $n, instances: [({attributes: $a} + (if $k == null then {} else {index_key: $k} end))]}'
}
put_state() { # put_state <unit> <resource...>
  mkdir -p "$tmp/state/$1"
  local unit=$1
  shift
  printf '%s\n' "$@" | jq -sc '{version: 4, resources: .}' >"$tmp/state/$unit/terraform.tfstate"
}
fresh() { # the account as it is before empty: prod down, the domain moved, everything else there
  rm -rf "$tmp/state"
  put_state _global/standby-page "$(resource aws_s3_bucket page '{"force_destroy":true}')" "$(resource aws_cloudfront_distribution page)"
  put_state _global/ecr "$(resource aws_ecr_repository this '{"force_delete":false}' '"rarebit/game"')" "$(resource aws_ecr_lifecycle_policy this '{}' '"rarebit/game"')"
  put_state _global/backups "$(resource aws_s3_bucket backups '{"force_destroy":false}')" "$(resource aws_s3_bucket_policy backups)"
  put_state _global/audit "$(resource aws_cloudtrail this)" "$(resource aws_s3_bucket logs '{}')"
  put_state _global/dns "$(resource aws_route53_zone this '{"force_destroy":false}' 0)" "$(resource aws_route53_record server '{}' 0)"
  local unit
  for unit in gitops eks network; do
    mkdir -p "$tmp/state/prod/$unit"
    echo '{"version":4,"resources":[]}' >"$tmp/state/prod/$unit/terraform.tfstate"
  done
  # Never touched: what stays on purpose
  put_state _global/github-oidc "$(resource aws_iam_role this '{}' '"pr"')"
  put_state _global/bootstrap "$(resource aws_s3_bucket state '{"force_destroy":false}')"
}
emptied() { # the account after empty
  fresh
  local unit
  for unit in $units; do echo '{"version":4,"resources":[]}' >"$tmp/state/$unit/terraform.tfstate"; done
}
left_in() { jq '.resources | length' "$tmp/state/$1/terraform.tfstate"; }
untouched() { # every unit's state as fresh made it
  [ "$(cat "$tmp"/state/*/*/terraform.tfstate | sha256sum)" = "$before" ]
}
remember() { before="$(cat "$tmp"/state/*/*/terraform.tfstate | sha256sum)"; }

# ---- The stubs ---------------------------------------------------------------------------------------

# What the registry and the resolvers say, for domain: each case changes what it's about
elsewhere() {
  RDAP="$(jq -nc --arg at "$(date -u -d '-60 hours' +%Y-%m-%dT%H:%M:%S.000Z)" '{nameservers: [{ldhName: "NS1ABC.NAME.COM"}, {ldhName: "ns2abc.name.com"}],
    events: [{eventAction: "registration", eventDate: "2026-12-08T10:00:00Z"}, {eventAction: "last changed", eventDate: $at}]}')"
  NS_GOOGLE='{"Status":0,"Answer":[{"type":2,"data":"ns1abc.name.com."},{"type":2,"data":"ns2abc.name.com."}]}'
  NS_CLOUDFLARE="$NS_GOOGLE"
  A_GOOGLE='{"Status":0,"Answer":[{"type":1,"data":"9.9.9.9"}]}'
  A_CLOUDFLARE="$A_GOOGLE"
  export RDAP NS_GOOGLE NS_CLOUDFLARE A_GOOGLE A_CLOUDFLARE
}
elsewhere

# run <command> <what's typed at the confirmation>: the command with every stub; prints its output, then "status=N",
# then what the stubs were called with. Settings: ACCOUNT (who's logged in), LIB (another copy of the functions),
# TERMINAL=0, HEAD_FAILS=1 (the state bucket), READ_FAILS=<unit> (its state, with AccessDenied), DESTROY_FAILS=<unit>
# (stops after the first resource), DESTROY_NOTHING=<unit> (Terragrunt leaves it out, and says all is well),
# LISTING=<folder of answers for list, one file per call>; without it, list is a stub that finds something.
run() {
  # Not "account", "unit" or "name": the script's own locals would hide them from the stubs it calls.
  local t_cmd=$1 t_typed=${2:-} t_account=$account t_root=$root t_domain=$domain
  : >"$tmp/log"
  printf '%s\n' "$t_typed" >"$tmp/typed"
  # shellcheck disable=SC2030,SC2031,SC2034,SC2329
  (
    unset CI CLAUDECODE
    [ -z "${IN_AGENT:-}" ] || export CLAUDECODE=1
    [ -z "${IN_CI:-}" ] || export CI=true
    export RAREBIT_AWS_ACCOUNT_ID="${CONFIGURED-$t_account}" RAREBIT_SERVER_IP="${SERVER-$server}"
    cd "$t_root" || exit 9
    # shellcheck disable=SC1090,SC1091
    source "${LIB:-$top/lib.sh}"
    set +e
    cmd=$t_cmd
    at_a_terminal() { [ "${TERMINAL:-1}" = 1 ]; }
    if [ -z "${LISTING:-}" ]; then
      list() { echo "VERDICT: 1 things can bill" && return 1; }
    fi
    aws() {
      echo "aws $*" >>"$tmp/log"
      local t_key t_unit t_file
      case "$1 $2" in
        "sts get-caller-identity")
          [ "${ACCOUNT:-$t_account}" != none ] || return 255
          echo "${ACCOUNT:-$t_account}"
          ;;
        "s3api head-bucket") [ "${HEAD_FAILS:-0}" = 0 ] ;;
        "s3 cp")
          t_key="${4#"s3://rarebit-tfstate-$t_account-eu-central-1/"}"
          t_file="$tmp/state/$t_key"
          t_unit="${t_key%/terraform.tfstate*}"
          if [ "${READ_FAILS:-}" = "$t_unit" ] && [[ $t_key != *.tflock ]]; then
            echo "fatal error: An error occurred (403) when calling the HeadObject operation: Forbidden" >&2
            return 1
          fi
          [ -f "$t_file" ] || {
            echo "fatal error: An error occurred (404) when calling the HeadObject operation: Key \"$t_key\" does not exist" >&2
            return 1
          }
          cat "$t_file"
          ;;
        *) answer "$@" ;;
      esac
    }
    # list's calls: the answer is LISTING's file for "<service>-<operation>-<region>", then "<service>-<operation>", else
    # nothing; a file that starts with "error" is a call that fails with the rest of it.
    answer() {
      local service=$1 operation=$2 where="" file
      while [ $# -gt 0 ]; do
        [ "$1" != --region ] || where=$2
        shift
      done
      if [ "$service $operation" = "ec2 describe-regions" ]; then
        echo '{"Regions":[{"RegionName":"eu-central-1"},{"RegionName":"us-east-1"},{"RegionName":"eu-west-1"}]}'
        return 0
      fi
      for file in "$LISTING/$service-$operation-$where" "$LISTING/$service-$operation"; do
        [ -f "$file" ] || continue
        if [ "$(head -c 5 "$file")" = error ]; then
          cat "$file" >&2
          return 254
        fi
        cat "$file"
        return 0
      done
      # As the CLI: nothing at all, and success, when the answer is empty
      return 0
    }
    terragrunt() {
      local unit="${PWD#"$t_root/infra/live/"}" file target
      echo "terragrunt in $unit, naming ${RAREBIT_DESTROY_UNIT:-nothing}: $*" >>"$tmp/log"
      file="$tmp/state/$unit/terraform.tfstate"
      case "$1" in
        apply)
          for target in "$@"; do
            [[ $target == -target=* ]] || continue
            jq -c --arg a "${target#-target=}" '.resources |= map(. as $r | .instances |= map(
              if ($r.type + "." + $r.name + (if .index_key == null then "" else "[" + (.index_key | tojson) + "]" end)) == $a
              then .attributes += (if $r.type == "aws_ecr_repository" then {force_delete: true} else {force_destroy: true} end) else . end))' \
              "$file" >"$file.new" && mv "$file.new" "$file"
          done
          ;;
        destroy)
          [ "${DESTROY_NOTHING:-}" != "$unit" ] || return 0
          if [ "${DESTROY_FAILS:-}" = "$unit" ]; then
            jq -c '.resources |= .[1:]' "$file" >"$file.new" && mv "$file.new" "$file"
            return 1
          fi
          # As AWS: a bucket, zone or repository that wasn't told so doesn't go with what it holds
          if jq -e '.resources[] | select(((.type == "aws_s3_bucket" or .type == "aws_route53_zone") and .instances[0].attributes.force_destroy != true) or
            (.type == "aws_ecr_repository" and .instances[0].attributes.force_delete != true))' "$file" >/dev/null; then
            echo "Error: BucketNotEmpty" >&2
            return 1
          fi
          echo '{"version":4,"resources":[]}' >"$file"
          ;;
      esac
    }
    curl() {
      local url="${*: -1}"
      echo "curl $url" >>"$tmp/log"
      case "$url" in
        "https://pubapi.registry.google/rdap/domain/$t_domain") printf '%s' "$RDAP" ;;
        "https://dns.google/resolve?name=$t_domain&type=NS") printf '%s' "$NS_GOOGLE" ;;
        "https://dns.google/resolve?name=$t_domain&type=A") printf '%s' "$A_GOOGLE" ;;
        "https://cloudflare-dns.com/dns-query?name=$t_domain&type=NS") printf '%s' "$NS_CLOUDFLARE" ;;
        "https://cloudflare-dns.com/dns-query?name=$t_domain&type=A") printf '%s' "$A_CLOUDFLARE" ;;
        *) return 22 ;;
      esac
    }
    (
      set -e
      preflight
      "$t_cmd"
    ) 2>&1 <"$tmp/typed"
    echo "status=$?"
    cat "$tmp/log"
  )
}

is() { grep -qxF -- "$1" <<<"$out"; }
has() { grep -qE -- "$1" <<<"$out"; }
lacks() { ! grep -qE -- "$1" <<<"$out"; }
changes() { grep '^terragrunt' <<<"$out"; }

# ---- Who may run it, and empty -------------------------------------------------------------------------

empty_cases() {
  fresh
  remember
  for cmd in list empty domain; do
    out="$(ACCOUNT=$other_account run "$cmd" "empty rarebit")"
    if has 'logged in to another AWS account' && is status=2 && untouched && lacks '^(terragrunt|aws (s3|ec2))'; then ok; else bad "$cmd in another account: $out"; fi
    out="$(ACCOUNT=none run "$cmd" "empty rarebit")"
    if has "AWS doesn't know you" && is status=2 && untouched; then ok; else bad "$cmd, logged out: $out"; fi
    out="$(IN_CI=1 run "$cmd" "empty rarebit")"
    if has 'never CI' && is status=2 && lacks '^(terragrunt|aws) '; then ok; else bad "$cmd in CI: $out"; fi
    # An agent's shell may list, and nothing more
    out="$(IN_AGENT=1 run "$cmd" "empty rarebit")"
    if [ "$cmd" = list ]; then
      if has 'things can bill'; then ok; else bad "list in an agent's shell: $out"; fi
    elif has 'never an agent' && is status=2 && lacks '^(terragrunt|aws) '; then ok; else bad "$cmd in an agent's shell: $out"; fi
    for configured in "" 12345; do
      out="$(CONFIGURED="$configured" run "$cmd" "empty rarebit")"
      if has "RAREBIT_AWS_ACCOUNT_ID isn't set" && is status=2 && lacks '^(terragrunt|aws) '; then ok; else bad "$cmd with the account ID '$configured': $out"; fi
    done
  done

  fresh
  out="$(run empty "empty rarebit")"
  want="terragrunt in _global/standby-page, naming _global/standby-page: destroy -auto-approve
terragrunt in _global/ecr, naming _global/ecr: apply -auto-approve -target=aws_ecr_repository.this[\"rarebit/game\"]
terragrunt in _global/ecr, naming _global/ecr: destroy -auto-approve
terragrunt in _global/backups, naming _global/backups: apply -auto-approve -target=aws_s3_bucket.backups
terragrunt in _global/backups, naming _global/backups: destroy -auto-approve
terragrunt in _global/audit, naming _global/audit: apply -auto-approve -target=aws_s3_bucket.logs
terragrunt in _global/audit, naming _global/audit: destroy -auto-approve"
  if is status=0 && [ "$(changes)" = "$want" ]; then ok; else bad "empty: the four units, in order, each named, and only those: $out"; fi
  if has "can't be undone" && has 'old test sessions' && has 'aws_s3_bucket\.backups' && has '^VERDICT: '; then ok; else bad "empty: it says what goes, then lists what's left: $out"; fi
  if [ "$(left_in _global/dns)" = 2 ] && [ "$(left_in _global/github-oidc)" = 1 ] && [ "$(left_in _global/bootstrap)" = 1 ]; then ok; else bad "empty: another unit was touched"; fi
  if lacks "$account.*(found|kept)" && ! grep -v '^aws ' <<<"$out" | grep -q "$account"; then ok; else bad "empty prints the account's ID: $out"; fi
  # Again, once all is gone: nothing to confirm, nothing to destroy
  out="$(TERMINAL=0 run empty "")"
  if is status=0 && has 'an earlier run finished' && lacks '^terragrunt'; then ok; else bad "empty, a second time: $out"; fi

  # Nothing is destroyed without the typed confirmation, by a person at a terminal
  fresh
  remember
  for typed in "" yes empty "empty rarebit now"; do
    out="$(run empty "$typed")"
    if has 'stopped; nothing changed' && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "empty, '$typed' typed: $out"; fi
  done
  out="$(TERMINAL=0 run empty "empty rarebit")"
  if has 'a person at a terminal' && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "empty, not at a terminal: $out"; fi
  if grep -qxF 'at_a_terminal() { [ -t 0 ] && [ -t 1 ]; }' "$here/aws-empty.sh"; then ok; else bad "at_a_terminal doesn't look at both stdin and stdout"; fi

  # Prod still up: its backups stay
  for unit in prod/gitops prod/eks prod/network; do
    fresh
    put_state "$unit" "$(resource aws_eks_cluster this)"
    remember
    out="$(run empty "empty rarebit")"
    if has "$unit is still up" && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "empty with $unit up: $out"; fi
  done
  # A state that can't be read, or isn't one, isn't "nothing there"; nor is a state bucket that's gone
  fresh
  remember
  for unit in prod/eks $units; do
    out="$(READ_FAILS="$unit" run empty "empty rarebit")"
    if has "couldn't read the state of $unit" && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "empty, $unit's state unreadable: $out"; fi
  done
  out="$(HEAD_FAILS=1 run empty "empty rarebit")"
  if has "couldn't read the state bucket" && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "empty, no state bucket: $out"; fi
  echo '{"version":4}' >"$tmp/state/_global/audit/terraform.tfstate"
  out="$(run empty "empty rarebit")"
  if has "the state of _global/audit isn't a Terraform state" && is status=2 && lacks '^terragrunt'; then ok; else bad "empty, a state that isn't one: $out"; fi

  # A lock on any unit, prod's too (an up that has saved no state yet), stops it before the first destroy, with the
  # command that releases it and not who holds it
  for unit in prod/gitops prod/eks prod/network $units; do
    fresh
    remember
    echo '{"ID":"d0e3bc69-bc98-c61d-0e97-926da89757f3","Who":"someone@somehost"}' >"$tmp/state/$unit/terraform.tfstate.tflock"
    out="$(run empty "empty rarebit")"
    if has "$unit is locked" && is "  cd infra/live/$unit && terragrunt run -- force-unlock -force d0e3bc69-bc98-c61d-0e97-926da89757f3" &&
      is status=2 && lacks somehost && lacks '^terragrunt' && untouched; then ok; else bad "empty, $unit locked: $out"; fi
  done

  # Cut off in each unit's destroy, then run again: it goes on from there, and never makes a resource again.
  for unit in $units; do
    fresh
    out="$(DESTROY_FAILS="$unit" run empty "empty rarebit")"
    if has "$unit: its destroy stopped part way" && is status=2 && [ "$(left_in "$unit")" = 1 ]; then ok; else bad "empty, cut off in $unit: $out"; fi
    out="$(run empty "empty rarebit")"
    still=0
    for u in $units; do still=$((still + $(left_in "$u"))); done
    if is status=0 && [ "$still" = 0 ]; then ok; else bad "empty, run again after $unit stopped: $still left: $out"; fi
    # Whatever was finished before isn't touched again
    done_before="${units%%"$unit"*}"
    for u in $done_before; do
      if grep -qF "terragrunt in $u," <<<"$out"; then bad "empty, run again: $u was already gone"; else ok; fi
    done
  done
  # The bucket went, something else of its unit is left: an apply would make the bucket again
  fresh
  put_state _global/backups "$(resource aws_s3_bucket_policy backups)"
  out="$(run empty "empty rarebit")"
  if is status=0 && has '^terragrunt in _global/backups.*destroy' && lacks '^terragrunt in _global/backups.*apply'; then ok; else bad "empty, a unit whose bucket is gone: $out"; fi
  # Terragrunt leaves a unit out and ends well: that isn't a destroy
  fresh
  out="$(DESTROY_NOTHING=_global/ecr run empty "empty rarebit")"
  if has "_global/ecr: Terragrunt says it's done, but its state still has" && is status=2 && [ "$(left_in _global/backups)" = 2 ]; then ok; else bad "empty, a destroy that did nothing: $out"; fi
  # The domain still falls back to the page: said before the confirmation
  fresh
  put_state _global/standby-page "$(resource aws_route53_record standby)"
  out="$(run empty no)"
  if has 'move the domain first'; then ok; else bad "empty, the page still answers: $out"; fi
  fresh
  out="$(run empty no)"
  if lacks 'move the domain first'; then ok; else bad "empty, the page answers no more: $out"; fi

  # The units it destroys, and the domain's, are the ones root.hcl lets through, and no other
  allowed="$(sed -n 's/^  destroyable *= *\[\(.*\)\]$/\1/p' "$root/infra/live/root.hcl" | tr -d '", ' | sed 's|_global/| _global/|g')"
  if [ "$allowed" = " $units _global/dns" ]; then ok; else bad "root.hcl's destroyable ('$allowed') isn't what aws-empty.sh destroys"; fi
  if grep -qE '^    key += "\$\{path_relative_to_include\(\)\}/terraform\.tfstate"$' "$root/infra/live/root.hcl" &&
    grep -qE '^  state_bucket += "rarebit-tfstate-\$\{local\.account_id\}-\$\{local\.region\}"$' "$root/infra/live/root.hcl"; then ok; else bad "root.hcl keeps the states somewhere else than aws-empty.sh reads"; fi

}

# ---- domain ------------------------------------------------------------------------------------------

domain_cases() {
  emptied
  out="$(run domain "$domain")"
  if is status=0 && [ "$(changes)" = "terragrunt in _global/dns, naming _global/dns: apply -auto-approve -target=aws_route53_zone.this[0]
terragrunt in _global/dns, naming _global/dns: destroy -auto-approve" ] && [ "$(left_in _global/dns)" = 0 ] && has '^VERDICT: '; then
    ok
  else bad "domain: the zone goes once nobody asks it: $out"; fi
  if ! grep -v '^aws ' <<<"$out" | grep -qF "$server"; then ok; else bad "domain prints the server's address: $out"; fi
  out="$(run domain "")"
  if is status=0 && has 'nothing left of it either' && lacks '^terragrunt'; then ok; else bad "domain, a second time: $out"; fi

  # refused <name> <pattern> [VAR=value...]: domain stops with the message, and the zone stays
  refused() {
    local name=$1 pattern=$2
    shift 2
    out="$(
      elsewhere
      for setting in "$@"; do export "${setting?}"; done
      run domain "$domain"
    )"
    if has "$pattern" && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "domain, $name: $out"; fi
  }
  emptied
  remember
  aws_ns='{"Status":0,"Answer":[{"type":2,"data":"NS-576.AWSDNS-08.net."},{"type":2,"data":"ns1abc.name.com."}]}'
  refused "still delegated to AWS" 'still delegated to AWS' RDAP="$(jq -c '.nameservers = [{ldhName: "NS-576.AWSDNS-08.NET"}]' <<<"$RDAP")"
  refused "half of the delegation at AWS" 'still delegated to AWS' RDAP="$(jq -c '.nameservers += [{ldhName: "ns-1413.awsdns-48.org"}]' <<<"$RDAP")"
  refused "no name servers at the registry" 'names no name servers' RDAP="$(jq -c '.nameservers = []' <<<"$RDAP")"
  refused "a registry that doesn't say when" "doesn't say when" RDAP="$(jq -c '.events |= map(select(.eventAction != "last changed"))' <<<"$RDAP")"
  refused "an answer that isn't the registry's" 'names no name servers' RDAP='<html>'
  for hours in 1 47 50; do
    refused "changed $hours hours ago" "changed at the registry $hours hours ago" RDAP="$(jq -c --arg at "$(date -u -d "-$hours hours" +%Y-%m-%dT%H:%M:%SZ)" '.events[1].eventDate = $at' <<<"$RDAP")"
  done
  for resolver in GOOGLE CLOUDFLARE; do
    refused "$resolver still asks AWS" 'still asks AWS' "NS_$resolver=$aws_ns"
    refused "$resolver knows no name servers" 'has no name servers' "NS_$resolver={\"Status\":0}"
    refused "$resolver fails" 'has no name servers' "NS_$resolver={\"Status\":2}"
    refused "$resolver knows no address" 'has no address' "A_$resolver={\"Status\":3}"
    refused "$resolver gives another address" "something else than the server's address" "A_$resolver={\"Status\":0,\"Answer\":[{\"type\":1,\"data\":\"8.8.8.8\"}]}"
    refused "$resolver gives a second address" "something else than the server's address" "A_$resolver={\"Status\":0,\"Answer\":[{\"type\":1,\"data\":\"9.9.9.9\"},{\"type\":1,\"data\":\"8.8.8.8\"}]}"
    refused "$resolver gives an address that starts like it" "something else than the server's address" "A_$resolver={\"Status\":0,\"Answer\":[{\"type\":1,\"data\":\"9.9.9.99\"}]}"
  done
  for address in "" 10.0.0.5 192.0.2.10 9.9.9 "9.9.9.9 " "$domain"; do
    refused "RAREBIT_SERVER_IP '$address'" "isn't a public IPv4 address" "SERVER=$address"
  done
  refused "the zone's state unreadable" "couldn't read the state of _global/dns" READ_FAILS=_global/dns
  refused "no state bucket" "couldn't read the state bucket" HEAD_FAILS=1
  refused "not at a terminal" 'a person at a terminal' TERMINAL=0
  for typed in "" yes "${domain%.*}"; do
    out="$(run domain "$typed")"
    if has 'stopped; nothing changed' && is status=2 && lacks '^terragrunt' && untouched; then ok; else bad "domain, '$typed' typed: $out"; fi
  done
  # The other units first: the zone goes last
  for unit in $units; do
    emptied
    put_state "$unit" "$(resource aws_s3_bucket x)"
    remember
    refused "$unit still there" "$unit is still there"
  done
  # The addresses it takes for public are the ones the Terraform module takes
  tf_patterns="$(sed -n '/^variable "server_ip"/,/^}/s/.*regex("\(.*\)", var.server_ip).*/\1/p' "$root/infra/modules/dns/variables.tf" | sed 's/\\\\/\\/g')"
  sh_patterns="$(sed -n '/^is_public_ipv4() {/,/^}/s/.*=~ \(\^[^ ]*\).*/\1/p' "$here/aws-empty.sh")"
  if [ "$(wc -l <<<"$tf_patterns")" = 2 ] && [ "$tf_patterns" = "$sh_patterns" ]; then ok; else bad "is_public_ipv4 and infra/modules/dns differ:"$'\n'"$tf_patterns"$'\n'"$sh_patterns"; fi

}

# ---- list --------------------------------------------------------------------------------------------

answers() { # answers [<call> <answer>]...: the state bucket alone, then what's given
  export LISTING="$tmp/listing"
  rm -rf "$LISTING"
  mkdir "$LISTING"
  echo "{\"Buckets\":[{\"Name\":\"rarebit-tfstate-$account-eu-central-1\"}]}" >"$LISTING/s3api-list-buckets"
  echo '{"Versions":[{"Size":3000},{"Size":100}]}' >"$LISTING/s3api-list-object-versions"
  echo '{"accountPlanType":"FREE","accountPlanStatus":"ACTIVE","accountPlanExpirationDate":"2027-02-26T00:00:00Z","accountPlanRemainingCredits":{"amount":80.5,"unit":"USD"}}' >"$LISTING/freetier-get-account-plan-state"
  while [ $# -gt 0 ]; do
    printf '%s' "$2" >"$LISTING/$1"
    shift 2
  done
}
list_cases() {
  answers
  out="$(run list)"
  if is status=0 && has '^VERDICT: nothing can bill but the state bucket' && has 'kept on purpose: eu-central-1: the state bucket: 4 KB' &&
    has 'plan: FREE \(ACTIVE\), ends 2027-02-26, 80.5 credits left' && lacks '^  found'; then ok; else bad "list, an empty account: $out"; fi
  # Read-only, in every enabled region
  if grep -q '^aws ' "$tmp/log" && ! grep '^aws ' "$tmp/log" | grep -qvE '^aws ([a-z0-9]+) (describe|list|get)-' && ! grep -q '^terragrunt' "$tmp/log"; then ok; else bad "list calls something that doesn't only read: $(cat "$tmp/log")"; fi
  for r in eu-central-1 us-east-1 eu-west-1; do
    if grep -q "^aws eks list-clusters --region $r " "$tmp/log" && grep -q "^aws resourcegroupstaggingapi .*--region $r " "$tmp/log"; then ok; else bad "list doesn't look in $r"; fi
  done
  # Each thing that can bill is found once, with where it is
  cat >"$tmp/found" <<'FOUND'
eks-list-clusters-eu-west-1|{"clusters":["a"]}|eu-west-1: EKS cluster, by the hour: a
ec2-describe-instances-eu-west-1|{"Reservations":[{"Instances":[{"InstanceId":"i-1","InstanceType":"t4g.micro"}]}]}|EC2 instance.*: i-1 t4g.micro
ec2-describe-volumes-eu-west-1|{"Volumes":[{"VolumeId":"vol-1","Size":2}]}|EBS volume.*: vol-1, 2 GiB
ec2-describe-snapshots-eu-west-1|{"Snapshots":[{"SnapshotId":"snap-1","VolumeSize":2}]}|EBS snapshot.*: snap-1, 2 GiB
ec2-describe-addresses-eu-west-1|{"Addresses":[{"AllocationId":"eipalloc-1","PublicIp":"8.8.8.8"}]}|public IPv4 address.*: eipalloc-1
ec2-describe-nat-gateways-eu-west-1|{"NatGateways":[{"NatGatewayId":"nat-1"}]}|NAT gateway.*: nat-1
ec2-describe-vpc-endpoints-eu-west-1|{"VpcEndpoints":[{"VpcEndpointType":"Gateway","VpcEndpointId":"vpce-0"},{"VpcEndpointType":"Interface","VpcEndpointId":"vpce-1"}]}|VPC endpoint.*: vpce-1
elbv2-describe-load-balancers-eu-west-1|{"LoadBalancers":[{"LoadBalancerName":"k8s-1"}]}|load balancer.*: k8s-1
elb-describe-load-balancers-eu-west-1|{"LoadBalancerDescriptions":[{"LoadBalancerName":"old"}]}|classic load balancer.*: old
rds-describe-db-instances-eu-west-1|{"DBInstances":[{"DBInstanceIdentifier":"db"}]}|RDS database.*: db
rds-describe-db-clusters-eu-west-1|{"DBClusters":[{"DBClusterIdentifier":"aurora"}]}|Aurora cluster.*: aurora
rds-describe-db-snapshots-eu-west-1|{"DBSnapshots":[{"DBSnapshotIdentifier":"s"}]}|RDS snapshot.*: s
rds-describe-db-cluster-snapshots-eu-west-1|{"DBClusterSnapshots":[{"DBClusterSnapshotIdentifier":"s"}]}|Aurora snapshot.*: s
elasticache-describe-cache-clusters-eu-west-1|{"CacheClusters":[{"CacheClusterId":"r"}]}|ElastiCache cluster.*: r
elasticache-describe-serverless-caches-eu-west-1|{"ServerlessCaches":[{"ServerlessCacheName":"r"}]}|serverless cache.*: r
efs-describe-file-systems-eu-west-1|{"FileSystems":[{"FileSystemId":"fs-1"}]}|EFS file system.*: fs-1
dynamodb-list-tables-eu-west-1|{"TableNames":["t"]}|DynamoDB table.*: t
ecr-describe-repositories-eu-west-1|{"repositories":[{"repositoryName":"rarebit/game"}]}|ECR repository.*: rarebit/game
logs-describe-log-groups-eu-west-1|{"logGroups":[{"logGroupName":"empty","storedBytes":0},{"logGroupName":"g","storedBytes":10}]}|CloudWatch logs.*: g, 10 bytes
secretsmanager-list-secrets-eu-west-1|{"SecretList":[{"Name":"s"}]}|Secrets Manager.*: s
ssm-describe-parameters-eu-west-1|{"Parameters":[{"Name":"/p"}]}|advanced SSM parameter.*: /p
cloudtrail-list-event-data-stores-eu-west-1|{"EventDataStores":[{"Name":"lake"}]}|CloudTrail Lake.*: lake
resourcegroupstaggingapi-get-resources-eu-west-1|{"ResourceTagMappingList":[{"ResourceARN":"arn:aws:iam::1:role/x"},{"ResourceARN":"arn:aws:sqs:eu-west-1:1:queue"}]}|something else tagged rarebit: arn:aws:sqs:eu-west-1:1:queue
route53-list-hosted-zones|{"HostedZones":[{"Name":"example.com."}]}|hosted zone.*: example.com.
route53-list-health-checks|{"HealthChecks":[{"Id":"h"}]}|health check.*: h
route53domains-list-domains|{"Domains":[{"DomainName":"example.com"}]}|registered domain.*: example.com
cloudfront-list-distributions|{"DistributionList":{"Items":[{"Id":"E1"}]}}|CloudFront distribution.*: E1
cloudtrail-list-trails|{"Trails":[{"Name":"rarebit-audit","HomeRegion":"eu-central-1"}]}|CloudTrail trail.*: rarebit-audit \(eu-central-1\)
FOUND
  answers
  while IFS='|' read -r call json want; do printf '%s' "$json" >"$LISTING/$call"; done <"$tmp/found"
  out="$(run list)"
  if is status=1 && has "^VERDICT: $(wc -l <"$tmp/found") things can bill"; then ok; else bad "list, one of each: $out"; fi
  while IFS='|' read -r call json want; do
    if [ "$(grep -cE "^  found: .*$want\$" <<<"$out")" = 1 ]; then ok; else bad "list, $call, want '$want': $out"; fi
  done <"$tmp/found"
  # Another bucket beside the state's, without the account's ID; the account's own keys, not AWS's
  answers s3api-list-buckets "{\"Buckets\":[{\"Name\":\"rarebit-tfstate-$account-eu-central-1\"},{\"Name\":\"rarebit-backups-$account-eu-central-1\"}]}"
  out="$(run list)"
  if is status=1 && is '  found: eu-central-1: S3 bucket, by the GB: rarebit-backups-<account>-eu-central-1' && has '^VERDICT: 1 things'; then ok; else bad "list, another bucket: $out"; fi
  answers kms-list-keys-eu-west-1 '{"Keys":[{"KeyId":"k1"}]}' kms-describe-key '{"KeyMetadata":{"KeyId":"k1","KeyManager":"CUSTOMER","KeyState":"Enabled"}}'
  out="$(run list)"
  if is status=1 && has 'found: eu-west-1: KMS key, by the month: k1'; then ok; else bad "list, a customer's key: $out"; fi
  answers kms-list-keys-eu-west-1 '{"Keys":[{"KeyId":"k1"}]}' kms-describe-key '{"KeyMetadata":{"KeyId":"k1","KeyManager":"AWS","KeyState":"Enabled"}}'
  out="$(run list)"
  if is status=0; then ok; else bad "list, AWS's own key: $out"; fi
  # A check that fails is never "nothing": one region, a global service, the keys, the bucket's size
  for call in ec2-describe-volumes-eu-west-1 route53-list-hosted-zones s3api-list-buckets kms-list-keys-us-east-1 s3api-list-object-versions; do
    answers "$call" "error occurred (AccessDenied)"
    out="$(run list)"
    if is status=2 && has '^VERDICT: unknown' && has '^  COULD NOT CHECK: ' && lacks 'nothing can bill'; then ok; else bad "list, $call fails: $out"; fi
  done
  answers ec2-describe-volumes-eu-west-1 'not json'
  out="$(run list)"
  if is status=2 && has "an answer that couldn't be read"; then ok; else bad "list, an answer that isn't JSON: $out"; fi
  # A service the account never turned on has nothing in it
  answers elasticache-describe-cache-clusters-eu-west-1 'error occurred (SubscriptionRequiredException) when calling'
  out="$(run list)"
  if is status=0; then ok; else bad "list, a service that was never on: $out"; fi
  # A paid plan, or one that couldn't be read, is said, and changes no verdict
  answers freetier-get-account-plan-state '{"accountPlanType":"PAID","accountPlanStatus":"ACTIVE"}'
  out="$(run list)"
  if is status=0 && has 'plan: PAID .*bills the card'; then ok; else bad "list, a paid plan: $out"; fi
  answers freetier-get-account-plan-state 'error occurred (AccessDenied)'
  out="$(run list)"
  if is status=0 && has "plan: couldn't read it"; then ok; else bad "list, a plan it can't read: $out"; fi
}

# ---- Controls: without its guard, the script does the harm ----------------------------------------------

# control <name> <sed expression> <harm: a pattern in the output> <command> [VAR=value...]: the expression must change
# the script, and the changed script must do what the guard prevents
control() {
  local name=$1 expression=$2 harm=$3 command=$4 typed="empty rarebit"
  shift 4
  [ "$command" = empty ] || typed="$domain"
  sed -E "$expression" "$top/lib.sh" >"$tmp/broken.sh"
  if cmp -s "$top/lib.sh" "$tmp/broken.sh"; then bad "control '$name': the script is unchanged"; return; fi
  out="$(
    for setting in "$@"; do export "${setting?}"; done
    LIB="$tmp/broken.sh" run "$command" "$typed"
  )"
  if has "$harm"; then ok; else bad "control '$name' does no harm: $out"; fi
}
control_cases() {
  fresh
  control "no account check" '/logged in to another AWS account/d' '^terragrunt in _global/ecr.*destroy' empty ACCOUNT=$other_account
  fresh
  control "no confirmation" 's/^  \[ "\$answer" = "\$1" \] \|\| die .*$//; s/confirm "empty rarebit"/confirm "something else"/' '^terragrunt in _global/ecr.*destroy' empty
  fresh
  put_state prod/eks "$(resource aws_eks_cluster this)"
  control "prod's units not read" 's|for unit in prod/gitops prod/eks prod/network|for unit in prod/gitops|' '^terragrunt in _global/backups.*destroy' empty
  fresh
  control "an unreadable state taken for an empty one" "s/'\\\\\\(404\\\\\\)\\|NoSuchKey'/'40'/" '_global/backups: nothing left of it' empty READ_FAILS=_global/backups
  fresh
  control "the state not read again" '/left="\$\(addresses "\$state"\)"/{n;/Terragrunt says it/d}' '^  _global/ecr: destroyed' empty DESTROY_NOTHING=_global/ecr
  emptied
  control "the registry's delegation not checked" 's/^  \[\[ \$servers != \*awsdns\* \]\] \|\|$/  true ||/' '^terragrunt in _global/dns.*destroy' domain "RDAP=$(jq -c '.nameservers = [{ldhName: "NS-576.AWSDNS-08.NET"}]' <<<"$RDAP")"
  emptied
  control "no wait after the change" 's/^forget_seconds=.*/forget_seconds=0/' '^terragrunt in _global/dns.*destroy' domain "RDAP=$(jq -c --arg at "$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" '.events[1].eventDate = $at' <<<"$RDAP")"
  emptied
  control "the address not compared" 's/^    \[ "\$answer" = "\$RAREBIT_SERVER_IP" \] \|\|$/    true ||/' '^terragrunt in _global/dns.*destroy' domain 'A_GOOGLE={"Status":0,"Answer":[{"type":1,"data":"8.8.8.8"}]}'
  emptied
  answers ec2-describe-volumes-eu-west-1 "error occurred (AccessDenied)"
  control "an empty answer taken for an unreadable one" "/^  \[ -n \"\\\$out\" \] \|\| out='\{\}'\$/d" '^VERDICT: unknown' list
  control "a failed check left out" 's/^      record unknown "\$where" "\$what" "\$\(tail.*$/      true/' '^VERDICT: nothing can bill' list
}

for section in empty_cases domain_cases list_cases control_cases; do
  (
    tmp="$top/$section"
    pass=0
    fail=0
    mkdir "$tmp"
    "$section"
    echo "$pass $fail" >"$top/$section.count"
  ) &
done
wait
pass=0
fail=0
for section in empty_cases domain_cases list_cases control_cases; do
  # A section that ended early counts as a failure, not as nothing to say
  read -r passed failed <"$top/$section.count" 2>/dev/null || { bad "$section didn't finish" && continue; }
  pass=$((pass + passed)) fail=$((fail + failed))
done
echo "platform/aws-empty.sh who may run it, empty, domain, list and what each guard prevents: $pass passed, $fail failed"
[ "$fail" = 0 ]
