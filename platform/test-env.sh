#!/usr/bin/env bash
# Tests for platform/env.sh, run by make check (the env-tests hook). point_domain (ADR 0125): with kubectl and
# aws replaced by stubs, it points the domain only once the web Ingress names the domain Argo CD's cluster
# Secret carries, stops when Argo CD never gets there, and checks every value before AWS sees it. down deletes
# the logs' volume and waits for it (ADR 0139), and a down run again after it was cut off goes on from where it
# stopped (postmortem 2026-12-10). Nothing here reaches a cluster or AWS.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# env.sh's functions, without its dispatch (which would run up or down)
sed '/^cmd="\${1:-}"/,$d' "$here/env.sh" >"$tmp/lib.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

alb="k8s-rarebit-1-2.eu-central-1.elb.amazonaws.com"

# run_case <the Secret's domain> <zone> <the ALB's zone> <the Ingress's hosts, one per read: the last repeats>
# Prints point_domain's output, then "host=… origin=…", then the stubs' log. WAIT overrides domain_wait;
# SECRET_FAILS=1 and INGRESS_FAILS=1 make that read fail.
run_case() {
  # Not "want", "zone" or "lb_zone": point_domain's own locals would hide them from the stubs it calls.
  local t_want="$1" t_zone="$2" t_lb_zone="$3"
  shift 3
  printf '%s\n' "$@" >"$tmp/hosts"
  : >"$tmp/log"
  # The stubs and domain_wait are used by env.sh's point_domain, which shellcheck can't follow into lib.sh.
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1091
    source "$tmp/lib.sh"
    set +e
    domain_wait="${WAIT:-600}"
    kc() {
      echo "kc $*" >>"$tmp/log"
      case "$*" in
        "-n argocd get secret in-cluster "*)
          [ "${SECRET_FAILS:-0}" = 0 ] || return 1
          printf '%s' "$t_want"
          ;;
        "-n rarebit get ingress web "*)
          [ "${INGRESS_FAILS:-0}" = 0 ] || return 1
          # one host per read; the last one stays
          head -n1 "$tmp/hosts" | tr -d '\n'
          [ "$(wc -l <"$tmp/hosts")" -le 1 ] || sed -i 1d "$tmp/hosts"
          ;;
        *) return 1 ;;
      esac
    }
    sleep() { echo "sleep $*" >>"$tmp/log"; }
    step() { echo "step: $*" >>"$tmp/log"; }
    aws() {
      echo "aws $*" >>"$tmp/log"
      case "$1 $2" in
        "route53 list-hosted-zones-by-name") echo "$t_zone" ;;
        "elbv2 describe-load-balancers") echo "$t_lb_zone" ;;
        "route53 change-resource-record-sets") echo "/change/C0001" ;;
        "route53 wait") : ;;
      esac
    }
    (
      set -e
      host="" origin=""
      point_domain "$alb"
      echo "host=$host origin=$origin"
    ) 2>&1
    echo "exit=$?"
    cat "$tmp/log"
  )
}

# Checks on the last case's output
is() { grep -qx -- "$1" <<<"$out"; }    # an exact line
has() { grep -q -- "$1" <<<"$out"; }    # a line that matches
lacks() { ! grep -q -- "$1" <<<"$out"; } # no line that matches
sleeps() { grep -c '^sleep' <<<"$out"; }

zone=/hostedzone/Z0123456789ABCDEFGHIJ
lb_zone=Z215JYRZR1TBD5

# No domain anywhere: plain HTTP on the ALB's address, and nothing asks AWS.
out="$(run_case "" "" "" "")"
if is "host= origin=http://$alb" && lacks '^aws ' && lacks '^sleep'; then ok; else bad "no domain: $out"; fi

# A domain the Ingress already names: one alias record to this ALB, in the domain's zone, then HTTPS.
out="$(run_case example.com "$zone" "$lb_zone" example.com)"
if is "host=example.com origin=https://example.com" && lacks '^sleep'; then ok; else bad "domain: $out"; fi
batch="$(grep '^aws route53 change-resource-record-sets' <<<"$out" | sed 's/.*--change-batch //')"
if jq -e --arg alb "$alb." '.Changes == [{"Action":"UPSERT","ResourceRecordSet":{"Name":"example.com.","Type":"A",
  "AliasTarget":{"HostedZoneId":"Z215JYRZR1TBD5","DNSName":$alb,"EvaluateTargetHealth":false}}}]' <<<"$batch" >/dev/null; then
  ok
else bad "domain: the change batch: $batch"; fi
if has "--hosted-zone-id $zone"; then ok; else bad "domain: not in the domain's zone: $out"; fi
if has '^aws route53 wait resource-record-sets-changed --id /change/C0001'; then ok; else bad "domain: no wait for INSYNC: $out"; fi

# The race (prod, 2026-12-08): gitops has written the domain, Argo CD hasn't synced the Ingress yet. It waits,
# then points the domain.
out="$(run_case example.com "$zone" "$lb_zone" "" "" example.com)"
if is "host=example.com origin=https://example.com" && [ "$(sleeps)" = 2 ] &&
  has 'waiting for Argo CD to give the web Ingress its host: example.com (now none)' &&
  has '^aws route53 change-resource-record-sets'; then ok; else bad "Ingress late: $out"; fi

# The domain removed on a running cluster: it waits for the Ingress to drop the host, then points nothing.
out="$(run_case "" "" "" example.com "")"
if is "host= origin=http://$alb" && [ "$(sleeps)" = 1 ] && lacks '^aws '; then ok; else bad "domain removed: $out"; fi

# Argo CD never gets there: it stops with what it saw, before any AWS call.
out="$(WAIT=0 run_case example.com "$zone" "$lb_zone" "")"
if has "the web Ingress names 'no host', not 'example.com'" && lacks '^aws ' && lacks '^host='; then
  ok
else bad "never synced: $out"; fi
out="$(WAIT=0 run_case example.com "$zone" "$lb_zone" other.example.com)"
if has "the web Ingress names 'other.example.com', not 'example.com'" && lacks '^aws '; then
  ok
else bad "another host: $out"; fi

# A read that fails stops it; it never carries on as if there were no domain.
out="$(SECRET_FAILS=1 run_case example.com "$zone" "$lb_zone" example.com)"
if has "can't read Argo CD's cluster Secret" && lacks '^aws ' && lacks '^host='; then ok; else bad "Secret unreadable: $out"; fi
out="$(INGRESS_FAILS=1 run_case example.com "$zone" "$lb_zone" example.com)"
if lacks '^host=' && lacks '^aws ' && ! is 'exit=0'; then ok; else bad "Ingress unreadable: $out"; fi

# Every value is checked before AWS sees it.
out="$(run_case example.com None "$lb_zone" example.com)"
if has "no hosted zone for example.com" && lacks change-resource-record-sets; then ok; else bad "no zone: $out"; fi
out="$(run_case example.com "$zone" None example.com)"
if has "no load balancer named" && lacks change-resource-record-sets; then ok; else bad "no ALB: $out"; fi
quoted='example.com","Type":"TXT'
out="$(run_case "$quoted" "$zone" "$lb_zone" "$quoted")"
if has "isn't a domain" && lacks '^aws '; then ok; else bad "a host with quotes: $out"; fi

# down deletes the logs' volume (ADR 0139): Loki's StatefulSet, then every claim in its namespace, each waited
# for, and a failure stops it. KC_FAILS names the kubectl call that fails.
logs_case() {
  : >"$tmp/log"
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1091
    source "$tmp/lib.sh"
    kc() {
      echo "kc $*" >>"$tmp/log"
      [[ "$*" != *"${KC_FAILS:-no such call}"* ]]
    }
    (
      set -e
      delete_logs
      echo finished
    ) 2>&1
    cat "$tmp/log"
  )
}
out="$(logs_case)"
if [ "$(grep '^kc ' <<<"$out" | paste -sd'|' -)" = "kc -n logging delete statefulset loki --ignore-not-found --wait --timeout=5m|kc -n logging delete pvc --all --ignore-not-found --wait --timeout=5m" ] &&
  is finished; then ok; else bad "the logs: $out"; fi
out="$(KC_FAILS="statefulset" logs_case)"
if lacks '^finished' && lacks 'delete pvc'; then ok; else bad "the logs, the StatefulSet's delete fails: $out"; fi
# In down, after the services and before the wait for every volume, which a kept Postgres volume skips: the logs'
# volume has its own wait, so it never outlives the cluster.
line_of() { grep -nxF -- "$1" "$here/env.sh" | head -n1 | cut -d: -f1; }
logs="$(line_of "    delete_logs")"
logs_wait="$(line_of "    wait_gone \"the logs' volume\" 600 logs_volumes")"
postgres="$(line_of "    step \"Postgres and its volume\"")"
every_volume="$(grep -nF "wait_gone \"Postgres's volume\"" "$here/env.sh" | head -n1 | cut -d: -f1)"
if [ -n "$logs" ] && [ -n "$every_volume" ] && [ "$logs" -lt "$logs_wait" ] && [ "$logs_wait" -lt "$postgres" ] &&
  [ "$postgres" -lt "$every_volume" ]; then
  ok
else bad "down: the logs' volume isn't deleted and waited for before Postgres's volume (lines $logs $logs_wait $postgres $every_volume)"; fi

# A down cut off part way (postmortem 2026-12-10): each unit's state and lock are read from S3, without Terragrunt,
# which refuses a unit whose dependency has no outputs any more. The aws stub serves $tmp/state-<unit> and
# $tmp/lock-<unit>, and a missing file is a missing object. Prints what the call printed, its status, the stubs' log.
units_case() {
  : >"$tmp/log"
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1091
    source "$tmp/lib.sh"
    set +e
    RAREBIT_AWS_ACCOUNT_ID=000000000000
    aws() {
      echo "aws $*" >>"$tmp/log"
      local file
      [ "$1 $2 $3 ${5:-}" = "s3 cp --only-show-errors -" ] || return 1
      case "$4" in
        */terraform.tfstate.tflock) file="$tmp/lock-$(basename "$(dirname "$4")")" ;;
        */terraform.tfstate) file="$tmp/state-$(basename "$(dirname "$4")")" ;;
        *) return 1 ;;
      esac
      [ -f "$file" ] || {
        echo "fatal error: An error occurred (404) when calling the HeadObject operation" >&2
        return 1
      }
      cat "$file"
    }
    tg() { echo "tg $*" >>"$tmp/log"; }
    (
      set -e
      "$@"
    ) 2>&1
    echo "status=$?"
    cat "$tmp/log"
  )
}
no_objects() { rm -f "$tmp"/state-* "$tmp"/lock-*; }
put() { printf '%s' "$2" >"$tmp/$1"; }
empty='{"version":4,"serial":33,"resources":[],"outputs":{}}'
managed='{"version":4,"resources":[{"mode":"managed","type":"aws_eks_cluster","name":"this","instances":[]}]}'
half='{"version":4,"resources":[{"mode":"data","type":"aws_iam_policy_document","name":"node","instances":[]},{"mode":"managed","type":"aws_eks_cluster","name":"this","instances":[]}]}'
data_only='{"version":4,"resources":[{"mode":"data","type":"aws_caller_identity","name":"current","instances":[]}]}'
id=d0e3bc69-bc98-c61d-0e97-926da89757f3

# What counts as destroyed (0): a state that lists no managed resource, read from the unit's own key.
no_objects
put state-gitops "$empty"
out="$(units_case unit_destroyed gitops)"
if is status=0 && is "aws s3 cp --only-show-errors s3://rarebit-tfstate-000000000000-eu-central-1/prod/gitops/terraform.tfstate -"; then
  ok
else bad "an empty state is destroyed: $out"; fi
no_objects
put state-gitops "$data_only"
out="$(units_case unit_destroyed gitops)"
if is status=0; then ok; else bad "a state with data sources only is destroyed: $out"; fi
# Not proof (1): a resource still listed, alone or beside data sources (a unit whose destroy was cut off), no
# resource list, a state that isn't JSON, an empty object.
for state in "$managed" "$half" '{"version":4}' 'not a state' ''; do
  no_objects
  put state-gitops "$state"
  out="$(units_case unit_destroyed gitops)"
  if is status=1; then ok; else bad "not proof of a destroy (state '$state'): $out"; fi
done
# Couldn't be read (2): no state.
no_objects
out="$(units_case unit_destroyed gitops)"
if is status=2; then ok; else bad "no state couldn't be read: $out"; fi

# destroy_unit skips a destroyed unit without Terragrunt, and leaves the rest to it, a unit with no state included.
no_objects
put state-eks "$empty"
out="$(units_case destroy_unit eks)"
if is status=0 && has 'prod/eks is already destroyed: skipped' && lacks '^tg '; then ok; else bad "a destroyed unit is skipped: $out"; fi
for state in "$managed" "$half"; do
  no_objects
  put state-eks "$state"
  out="$(units_case destroy_unit eks)"
  if is status=0 && is "tg eks destroy"; then ok; else bad "a unit with resources is destroyed (state '$state'): $out"; fi
done
no_objects
out="$(units_case destroy_unit eks)"
if is status=0 && is "tg eks destroy"; then ok; else bad "a unit with no state is left to Terraform: $out"; fi

# A lock stops it before Terraform, a destroyed unit's too (the next up would stop on it), with the command that
# releases it, a word on runs that may still hold it, and without who holds it.
no_objects
put state-eks "$managed"
put lock-eks "{\"ID\":\"$id\",\"Operation\":\"OperationTypeApply\",\"Who\":\"someone@somehost\",\"Created\":\"2026-12-10T10:00:08.529505286Z\"}"
out="$(units_case destroy_unit eks)"
if is status=2 && has '^env: prod/eks is locked since 2026-12-10T10:00:08.529505286Z (it.s [0-9-]*T[0-9:]*Z now)\.' &&
  has 'the teardown in CI (gh run list --workflow teardown.yml)' &&
  is "  cd infra/live/prod/eks && terragrunt run -- force-unlock -force $id" && lacks somehost && lacks '^tg '; then
  ok
else bad "a lock stops it, with the command that releases it: $out"; fi
no_objects
put state-eks "$empty"
put lock-eks "{\"ID\":\"$id\",\"Created\":\"2026-12-10T10:00:08Z\"}"
out="$(units_case destroy_unit eks)"
if is status=2 && lacks 'already destroyed'; then ok; else bad "a destroyed unit's lock stops it too: $out"; fi
# Only an ID and a time that look like Terraform's own reach the printed command.
no_objects
put state-eks "$managed"
put lock-eks '{"ID":"not-an-id; echo hi","Created":"later; reboot"}'
out="$(units_case destroy_unit eks)"
if is status=2 && has "force-unlock -force <the lock's ID>\$" && has 'locked since an unknown time' && lacks 'echo hi' &&
  lacks reboot; then
  ok
else bad "a lock's odd ID or time isn't printed: $out"; fi

# In down: every unit's lock is checked before anything is deleted, every unit's destroy goes through destroy_unit,
# in reverse order of the up, and kubectl's fallback reads gitops's state the same way, telling "couldn't be read"
# apart from "not destroyed".
# shellcheck disable=SC2016 # the lines as they read in env.sh, not expanded
locks="$(line_of '  for unit in gitops eks network; do check_lock "$unit"; done')"
# shellcheck disable=SC2016 # the line as it reads in env.sh
cluster="$(line_of '  state="$(cluster_status)"')"
gitops_d="$(line_of "    destroy_unit gitops")"
eks_d="$(line_of "  destroy_unit eks")"
network_d="$(line_of "  destroy_unit network")"
if [ -n "$locks" ] && [ -n "$cluster" ] && [ -n "$gitops_d" ] && [ -n "$eks_d" ] && [ -n "$network_d" ] &&
  [ "$locks" -lt "$cluster" ] && [ "$cluster" -lt "$gitops_d" ] && [ "$gitops_d" -lt "$eks_d" ] &&
  [ "$eks_d" -lt "$network_d" ] && ! grep -qE '^ *tg [a-z]+ destroy' "$here/env.sh" &&
  grep -qxF '      unit_destroyed gitops || gitops_destroyed=$?' "$here/env.sh" &&
  grep -qF "2) die \"the cluster doesn't answer, and the gitops unit's state couldn't be read" "$here/env.sh"; then
  ok
else bad "down: a lock checked late, a destroy that skips destroy_unit, or out of order (lines $locks $cluster $gitops_d $eks_d $network_d)"; fi

# state_url reads where Terragrunt writes: infra/live/root.hcl's bucket and key, for the units under infra/live/prod.
root="$here/../infra/live/root.hcl"
if grep -qE '^  region += "eu-central-1"$' "$root" && grep -qxF 'region=eu-central-1' "$here/env.sh" &&
  grep -qE '^  state_bucket += "rarebit-tfstate-\$\{local\.account_id\}-\$\{local\.region\}"$' "$root" &&
  grep -qE '^    key += "\$\{path_relative_to_include\(\)\}/terraform\.tfstate"$' "$root" &&
  grep -qF "printf 's3://rarebit-tfstate-%s-%s/prod/%s/terraform.tfstate%s' \"\$RAREBIT_AWS_ACCOUNT_ID\" \"\$region\"" "$here/env.sh" &&
  [ -f "$here/../infra/live/prod/gitops/terragrunt.hcl" ] && [ -f "$here/../infra/live/prod/eks/terragrunt.hcl" ] &&
  [ -f "$here/../infra/live/prod/network/terragrunt.hcl" ]; then
  ok
else bad "state_url and infra/live/root.hcl disagree on where a prod unit's state is"; fi

echo "platform/env.sh point_domain, the logs' volume and a down run again: $pass passed, $fail failed"
[ "$fail" = 0 ]
