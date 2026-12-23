#!/usr/bin/env bash
# Tests for platform/env.sh, run by make check (the env-tests hook). point_domain (ADR 0125): with kubectl and
# aws replaced by stubs, it points the domain only once the web Ingress names the domain Argo CD's cluster
# Secret carries, stops when Argo CD never gets there, and checks every value before AWS sees it; it writes the
# PRIMARY failover record and down's unpoint_domain deletes it, never the standby page's SECONDARY (ADR 0161). With
# no domain for prod, the default, neither reads or writes a record, and with one, another server's record is never
# theirs to change (ADR 0186); an up starts only while AWS is on for CI. down
# deletes the logs' volume and waits for it (ADR 0139), and a down run again after it was cut off goes on from where
# it stopped (postmortem 2026-12-10); before the gitops unit's destroy it takes Argo CD's Helm releases out of the
# unit's state, so no Helm uninstall runs (ADR 0151). Nothing here reaches a cluster or AWS.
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
# SECRET_FAILS=1 and INGRESS_FAILS=1 make that read fail; RECORDS is the zone's records as AWS lists them.
run_case() {
  # Not "want", "zone" or "lb_zone": point_domain's own locals would hide them from the stubs it calls.
  local t_want="$1" t_zone="$2" t_lb_zone="$3"
  shift 3
  printf '%s\n' "$@" >"$tmp/hosts"
  : >"$tmp/log"
  # The stubs and domain_wait are used by env.sh's point_domain, which shellcheck can't follow into lib.sh.
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1090,SC1091
    source "${LIB:-$tmp/lib.sh}"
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
        "route53 list-resource-record-sets") printf '%s' "${RECORDS:-[]}" ;;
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
line_of() { grep -nxF -- "$1" "$here/env.sh" | head -n1 | cut -d: -f1; } # the line number of an exact line of env.sh

zone=/hostedzone/Z0123456789ABCDEFGHIJ
lb_zone=Z215JYRZR1TBD5

# No domain anywhere: plain HTTP on the ALB's address, and nothing asks AWS.
out="$(run_case "" "" "" "")"
if is "host= origin=http://$alb" && lacks '^aws ' && lacks '^sleep'; then ok; else bad "no domain: $out"; fi

# An address that isn't an ALB's (it comes from the Ingress's status) never reaches AWS or the domain's record.
out="$(alb="evil.example.com" run_case example.com "$zone" "$lb_zone" example.com)"
if has "the web Ingress's address isn't an ALB's: evil.example.com" && is "exit=2" && lacks '^aws '; then
  ok
else bad "not an ALB's address: $out"; fi

# A domain the Ingress already names: the PRIMARY failover record to this ALB, with its target health, in the
# domain's zone, then HTTPS (ADR 0161: the standby page's SECONDARY answers while the ALB is unhealthy).
primary_to() { # the PRIMARY record env.sh writes, for an ALB
  jq -nc --arg alb "$1." '{"Name":"example.com.","Type":"A","SetIdentifier":"prod","Failover":"PRIMARY",
    "AliasTarget":{"HostedZoneId":"Z215JYRZR1TBD5","DNSName":$alb,"EvaluateTargetHealth":true}}'
}
change_batch() { grep '^aws route53 change-resource-record-sets' <<<"$out" | sed 's/.*--change-batch //'; }
out="$(run_case example.com "$zone" "$lb_zone" example.com)"
if is "host=example.com origin=https://example.com" && lacks '^sleep'; then ok; else bad "domain: $out"; fi
batch="$(change_batch)"
if jq -e --argjson p "$(primary_to "$alb")" '.Changes == [{"Action":"UPSERT","ResourceRecordSet":$p}]' <<<"$batch" >/dev/null; then
  ok
else bad "domain: the change batch: $batch"; fi
if has "--hosted-zone-id $zone"; then ok; else bad "domain: not in the domain's zone: $out"; fi
if has "HostedZones\[?Name=='example.com.' && Config.PrivateZone==\`false\`\]"; then ok; else bad "domain: a private zone may be picked: $out"; fi
if has '^aws route53 wait resource-record-sets-changed --id /change/C0001'; then ok; else bad "domain: no wait for INSYNC: $out"; fi

# The zone's records as AWS lists them: the simple record an up wrote before ADR 0161, the standby page's
# SECONDARY, a PRIMARY to an older ALB, and records that aren't the domain's A records.
old_alb=k8s-rarebit-0-0.eu-central-1.elb.amazonaws.com
simple="$(jq -nc --arg alb "$old_alb." '{"Name":"example.com.","Type":"A","AliasTarget":{"HostedZoneId":"Z215JYRZR1TBD5","DNSName":$alb,"EvaluateTargetHealth":false}}')"
secondary='{"Name":"example.com.","Type":"A","SetIdentifier":"standby","Failover":"SECONDARY","AliasTarget":{"HostedZoneId":"Z2FDTNDATAQYW2","DNSName":"d0000000000000.cloudfront.net.","EvaluateTargetHealth":false}}'
older_primary="$(primary_to "$old_alb")"
others='{"Name":"example.com.","Type":"CAA","TTL":3600,"ResourceRecords":[{"Value":"0 issue \"amazon.com\""}]},{"Name":"_0.example.com.","Type":"CNAME","TTL":300,"ResourceRecords":[{"Value":"_1.acm-validations.aws."}]},{"Name":"www.example.com.","Type":"A","TTL":300,"ResourceRecords":[{"Value":"192.0.2.1"}]}'

# The first up after the standby page: the simple record is deleted in the same batch that writes the PRIMARY (the
# two can't share a name and type, and a batch is applied whole), and nothing else is touched.
out="$(RECORDS="[$simple,$secondary,$others]" run_case example.com "$zone" "$lb_zone" example.com)"
batch="$(change_batch)"
if is "host=example.com origin=https://example.com" &&
  jq -e --argjson s "$simple" --argjson p "$(primary_to "$alb")" \
    '.Changes == [{"Action":"DELETE","ResourceRecordSet":$s},{"Action":"UPSERT","ResourceRecordSet":$p}]' <<<"$batch" >/dev/null; then
  ok
else bad "domain: the simple record goes in the batch that writes the PRIMARY: $batch"; fi
# A later up: the PRIMARY is replaced in place (UPSERT, same set identifier), the SECONDARY never touched.
out="$(RECORDS="[$older_primary,$secondary,$others]" run_case example.com "$zone" "$lb_zone" example.com)"
batch="$(change_batch)"
if jq -e --argjson p "$(primary_to "$alb")" '.Changes == [{"Action":"UPSERT","ResourceRecordSet":$p}]' <<<"$batch" >/dev/null; then
  ok
else bad "domain: a later up replaces the PRIMARY and leaves the SECONDARY: $batch"; fi
# The records can't be read: it stops before any change.
out="$(RECORDS="not json" run_case example.com "$zone" "$lb_zone" example.com)"
if has "couldn't read the domain's records" && lacks change-resource-record-sets; then ok; else bad "records unreadable: $out"; fi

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

# Another server's record for the domain (ADR 0186), a plain address beside the zone's other records: no up wrote it,
# so an up stops at it, before any change.
server='{"Name":"example.com.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"192.0.2.10"}]}'
out="$(RECORDS="[$server,$others]" run_case example.com "$zone" "$lb_zone" example.com)"
if has 'example.com has an A record that no up wrote' && lacks change-resource-record-sets && lacks '192\.0\.2\.10' && ! is 'exit=0'; then
  ok
else bad "domain: another server's record stops the up: $out"; fi

# down's unpoint_domain (ADR 0161): with prod's domain from shared.hcl (down may run without a cluster), it deletes the
# domain's records to prod and never the standby page's SECONDARY; any failure returns 1, which down only reports.
# unpoint_case <shared.hcl's content> <zone>; RECORDS as above; CHANGE_FAILS=1 makes the change fail; SHARED names
# another shared.hcl, and LIB another copy of env.sh's functions. Prints what it printed, its status, the stubs' log.
unpoint_case() {
  local t_zone="$2"
  printf '%s\n' "$1" >"$tmp/shared.hcl"
  : >"$tmp/log"
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1090,SC1091
    source "${LIB:-$tmp/lib.sh}"
    set +e
    shared_hcl="${SHARED:-$tmp/shared.hcl}"
    aws() {
      echo "aws $*" >>"$tmp/log"
      case "$1 $2" in
        "route53 list-hosted-zones-by-name") echo "$t_zone" ;;
        "route53 list-resource-record-sets") printf '%s' "${RECORDS:-[]}" ;;
        "route53 change-resource-record-sets")
          [ "${CHANGE_FAILS:-0}" = 0 ] || return 1
          echo "/change/C0002"
          ;;
        "route53 wait") : ;;
        *) return 1 ;;
      esac
    }
    # As down calls it: on the left of ||, where errexit doesn't reach inside
    (
      set -e
      rc=0
      unpoint_domain || rc=$?
      exit "$rc"
    ) 2>&1
    echo "status=$?"
    cat "$tmp/log"
  )
}
# domain is what _global/dns and the standby page are named after: never prod's to act on
domain_line=$'  domain = "other.example"\n  prod_domain = "example.com"'
out="$(RECORDS="[$simple,$older_primary,$secondary,$others]" unpoint_case "$domain_line" "$zone")"
batch="$(change_batch)"
if is status=0 && has "deleted example.com's record to prod" &&
  jq -e --argjson s "$simple" --argjson p "$older_primary" \
    '.Changes == [{"Action":"DELETE","ResourceRecordSet":$s},{"Action":"DELETE","ResourceRecordSet":$p}]' <<<"$batch" >/dev/null &&
  has "--hosted-zone-id $zone" && has '^aws route53 wait resource-record-sets-changed --id /change/C0002'; then
  ok
else bad "down: the records to prod are deleted, the SECONDARY and the rest stay: $out"; fi
# Only what CI's teardown role may do (infra/modules/github-oidc): deletes of the domain's A records.
if jq -e 'all(.Changes[]; .Action == "DELETE" and .ResourceRecordSet.Type == "A" and .ResourceRecordSet.Name == "example.com.")' \
  <<<"$batch" >/dev/null; then ok; else bad "down: a change the teardown role may not make: $batch"; fi
out="$(RECORDS="[$secondary,$others]" unpoint_case "$domain_line" "$zone")"
if is status=0 && has 'example.com has no record to prod: nothing to delete' && lacks change-resource-record-sets; then
  ok
else bad "down: nothing to delete: $out"; fi
# Another server's record stays, alone or beside prod's.
out="$(RECORDS="[$server,$others]" unpoint_case "$domain_line" "$zone")"
if is status=0 && lacks change-resource-record-sets; then ok; else bad "down: another server's record stays: $out"; fi
out="$(RECORDS="[$server,$older_primary]" unpoint_case "$domain_line" "$zone")"
if jq -e --argjson p "$older_primary" '.Changes == [{"Action":"DELETE","ResourceRecordSet":$p}]' <<<"$(change_batch)" >/dev/null; then
  ok
else bad "down: only the record to prod is deleted beside another server's: $out"; fi
# Nor is an alias to a load balancer that isn't the IngressGroup's (k8s-rarebit-...) prod's.
foreign='{"Name":"example.com.","Type":"A","AliasTarget":{"HostedZoneId":"Z215","DNSName":"other-1.eu-central-1.elb.amazonaws.com.","EvaluateTargetHealth":false}}'
out="$(RECORDS="[$foreign,$others]" unpoint_case "$domain_line" "$zone")"
if is status=0 && lacks change-resource-record-sets; then ok; else bad "down: an alias to another load balancer stays: $out"; fi
out="$(RECORDS="[$foreign,$others]" run_case example.com "$zone" "$lb_zone" example.com)"
if has 'example.com has an A record that no up wrote' && lacks change-resource-record-sets; then ok; else bad "domain: an alias to another load balancer stops the up: $out"; fi
# No domain for prod: no call at all, whatever the other domain is.
out="$(RECORDS="[$simple,$server]" unpoint_case $'  domain = "example.com"\n  prod_domain = ""' "$zone")"
if is status=0 && has 'prod has no domain' && lacks '^aws '; then ok; else bad "down: no domain for prod: $out"; fi
# A shared.hcl without the line is an error, not "no domain".
out="$(unpoint_case '  domain = "example.com"' "$zone")"
if is status=1 && has 'no prod_domain in' && lacks '^aws '; then ok; else bad "down: no prod_domain line: $out"; fi
# Every failure returns 1, before any change where it can.
out="$(RECORDS="[$simple]" CHANGE_FAILS=1 unpoint_case "$domain_line" "$zone")"
if is status=1 && lacks '^aws route53 wait'; then ok; else bad "down: a change that fails: $out"; fi
out="$(RECORDS="[$simple]" unpoint_case "$domain_line" None)"
if is status=1 && has 'no hosted zone for example.com' && lacks change-resource-record-sets; then ok; else bad "down: no zone: $out"; fi
out="$(RECORDS="not json" unpoint_case "$domain_line" "$zone")"
if is status=1 && lacks change-resource-record-sets; then ok; else bad "down: records unreadable: $out"; fi
out="$(unpoint_case '  prod_domain = "Example.com"' "$zone")"
if is status=1 && has "isn't one" && lacks '^aws '; then ok; else bad "down: a domain that isn't one: $out"; fi
# The real shared.hcl (ADR 0186): prod has no domain, so a down reads and changes no record, with the zone, its
# standby page and another server's record all there; and the units that act for prod take the same setting.
real_shared="$here/../infra/live/_global/shared.hcl"
real_domain="$(grep -E '^  domain += +"' "$real_shared" | cut -d'"' -f2)"
real_records="$(jq -nc --arg name "$real_domain." --argjson r "[$server,$secondary]" '[$r[] | .Name = $name]')"
out="$(RECORDS="$real_records" SHARED="$real_shared" unpoint_case "" "$zone")"
if [ -n "$real_domain" ] && is status=0 && has 'prod has no domain' && lacks '^aws '; then
  ok
else bad "down: with the real shared.hcl, no record is read or changed: $out"; fi
if grep -qE '^  domain = read_terragrunt_config\(find_in_parent_folders\("_global/shared\.hcl"\)\)\.locals\.prod_domain$' "$here/../infra/live/prod/gitops/terragrunt.hcl" &&
  grep -qE '^  teardown_domain += local\.shared\.prod_domain$' "$here/../infra/live/_global/github-oidc/terragrunt.hcl"; then
  ok
else bad "prod/gitops and _global/github-oidc don't take shared.hcl's prod_domain"; fi
# Control: the code before ADR 0186, which read the zone's own domain and took every A record but the SECONDARY for
# prod's, deletes the server's record on the first down.
sed -e "s/prod_domain/domain/g" -e "s/^  jq -ce '\[\.\[\] | select((\.AliasTarget.*$/  cat/" "$tmp/lib.sh" >"$tmp/before-0186.sh"
out="$(LIB="$tmp/before-0186.sh" RECORDS="$real_records" SHARED="$real_shared" unpoint_case "" "$zone")"
if jq -e --arg name "$real_domain." '.Changes == [{"Action":"DELETE","ResourceRecordSet":
    {"Name":$name,"Type":"A","TTL":60,"ResourceRecords":[{"Value":"192.0.2.10"}]}}]' <<<"$(change_batch)" >/dev/null; then
  ok
else bad "control: the code before ADR 0186 should delete the server's record: $out"; fi
# In down: after the check that the ALB is gone, outside the in-cluster part (a rerun without a cluster still runs
# it), before Terraform's destroys, and only reported when it fails.
alb_gone="$(grep -nF "die \"still there: \$left." "$here/env.sh" | head -n1 | cut -d: -f1)"
unpoint="$(line_of '  unpoint_domain || {')"
first_destroy="$(line_of "    destroy_unit gitops")"
if [ -n "$alb_gone" ] && [ -n "$unpoint" ] && [ -n "$first_destroy" ] && [ "$alb_gone" -lt "$unpoint" ] &&
  [ "$unpoint" -lt "$first_destroy" ] && [ "$(grep -cE '^ +unpoint_domain( |$)' "$here/env.sh")" = 1 ]; then
  ok
else bad "down: unpoint_domain isn't called once, after the ALB is gone and before the destroys (lines $alb_gone $unpoint $first_destroy)"; fi

# down deletes the logs' volume (ADR 0139): Loki's StatefulSet, then every claim in its namespace, each waited
# for, and a failure stops it. KC_FAILS names the kubectl call that fails. With no logging namespace there's
# nothing to delete, and the teardown's role may not ask (ADR 0151): NS_ERROR is what reading it prints.
logs_case() {
  : >"$tmp/log"
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1091
    source "$tmp/lib.sh"
    kc() {
      echo "kc $*" >>"$tmp/log"
      if [[ "$*" == "get namespace logging"* && -n "${NS_ERROR:-}" ]]; then
        echo "$NS_ERROR" >&2
        return 1
      fi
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
if [ "$(grep '^kc ' <<<"$out" | paste -sd'|' -)" = "kc get namespace logging -o name|kc -n logging delete statefulset loki --ignore-not-found --wait --timeout=5m|kc -n logging delete pvc --all --ignore-not-found --wait --timeout=5m" ] &&
  is finished; then ok; else bad "the logs: $out"; fi
out="$(KC_FAILS="statefulset" logs_case)"
if lacks '^finished' && lacks 'delete pvc'; then ok; else bad "the logs, the StatefulSet's delete fails: $out"; fi
out="$(NS_ERROR='Error from server (NotFound): namespaces "logging" not found' logs_case)"
if has "no logging namespace" && lacks 'delete ' && is finished; then ok; else bad "the logs, no logging namespace: $out"; fi
out="$(NS_ERROR='Unable to connect to the server: dial tcp: i/o timeout' logs_case)"
if has "couldn't read the logging namespace" && lacks 'delete ' && lacks '^finished'; then ok; else bad "the logs, the namespace can't be read: $out"; fi
# In down, after the services and before the wait for every volume, which a kept Postgres volume skips: the logs'
# volume has its own wait, so it never outlives the cluster.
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

# down's forget_releases (ADR 0151): the gitops unit's Helm releases leave its state before its destroy, so no Helm
# uninstall runs, which would need Argo CD's Secrets. Only the releases its state lists, by their addresses; nothing
# when it lists none (a run cut off after this step) or the state can't be read; in CI, Terraform's output goes to a
# file only, and a failure stops the down. Run with units_case's stubs, from a copy of the unit's folder. Each case
# sets CI itself, empty or true: GitHub's runners set CI=true for every step, make check's included.
forget_in_repo() {
  mkdir -p "$tmp/repo/infra/live/prod/gitops"
  cd "$tmp/repo" || return 1
  # RUNNER_TEMP and the stub are used by env.sh's forget_releases, which shellcheck can't follow into lib.sh.
  # shellcheck disable=SC2034
  RUNNER_TEMP="$tmp"
  # shellcheck disable=SC2329
  terragrunt() {
    echo "terragrunt in ${PWD#"$tmp/repo/"}: $*" >>"$tmp/log"
    echo "Removed helm_release.argocd"
    [ -z "${RM_FAILS:-}" ] || {
      echo "18:20:10.211 STDERR terraform: Error: Error acquiring the state lock" >&2
      return 1
    }
  }
  forget_releases
}
releases='{"version":4,"resources":[{"mode":"data","type":"aws_eks_cluster","name":"this","instances":[]},{"mode":"managed","type":"aws_ssm_parameter","name":"this","instances":[]},{"mode":"managed","type":"helm_release","name":"argocd","instances":[]},{"mode":"managed","type":"helm_release","name":"bootstrap","instances":[]}]}'
ssm_only='{"version":4,"resources":[{"mode":"managed","type":"aws_ssm_parameter","name":"this","instances":[]}]}'
no_objects
put state-gitops "$releases"
out="$(CI='' units_case forget_in_repo)"
if is status=0 && is "terragrunt in infra/live/prod/gitops: run -- state rm helm_release.argocd helm_release.bootstrap" &&
  has 'the gitops unit forgets helm_release.argocd helm_release.bootstrap' && lacks '^tg '; then
  ok
else bad "the gitops unit's releases leave its state: $out"; fi
no_objects
put state-gitops '{"version":4,"resources":[{"mode":"managed","module":"module.argo","type":"helm_release","name":"this","instances":[]}]}'
out="$(CI='' units_case forget_in_repo)"
if is status=0 && is "terragrunt in infra/live/prod/gitops: run -- state rm module.argo.helm_release.this"; then
  ok
else bad "a release in a module leaves the state by its full address: $out"; fi
for state in "$ssm_only" "$empty" "$data_only" 'not a state'; do
  no_objects
  put state-gitops "$state"
  out="$(CI='' units_case forget_in_repo)"
  if is status=0 && lacks '^terragrunt' && lacks forgets; then ok; else bad "no release, nothing to forget (state '$state'): $out"; fi
done
no_objects
out="$(CI='' units_case forget_in_repo)"
if is status=0 && lacks '^terragrunt'; then ok; else bad "a state it can't read is left to the destroy: $out"; fi
no_objects
put state-gitops "$releases"
out="$(CI=true units_case forget_in_repo)"
if is status=0 && is "terragrunt in infra/live/prod/gitops: run -- state rm -no-color helm_release.argocd helm_release.bootstrap" &&
  lacks '^Removed' && grep -qx 'Removed helm_release.argocd' "$tmp/terragrunt-gitops-state-rm.log"; then
  ok
else bad "in CI, Terraform's output goes to a file only: $out"; fi
out="$(CI=true RM_FAILS=1 units_case forget_in_repo)"
if is status=2 && has 'terragrunt state rm failed in gitops' && has 'Error: Error acquiring the state lock' && lacks '^Removed'; then
  ok
else bad "in CI, a failed state rm stops the down, with Terraform's error: $out"; fi
out="$(CI='' RM_FAILS=1 units_case forget_in_repo)"
if is status=2 && has 'terragrunt state rm failed in gitops'; then ok; else bad "a failed state rm stops the down: $out"; fi
# In down: directly before the gitops unit's destroy, which runs only in the in-cluster part.
forget="$(line_of "    forget_releases")"
if [ -n "$forget" ] && [ -n "$gitops_d" ] && [ "$((forget + 1))" = "$gitops_d" ] &&
  [ "$(grep -cE '^ *forget_releases$' "$here/env.sh")" = 1 ]; then
  ok
else bad "down: forget_releases isn't the line before the gitops unit's destroy (lines $forget $gitops_d)"; fi
# In up: AWS must be on for CI (ADR 0186), or nothing would take a forgotten prod down at night. Only a variable that
# reads exactly true lets it start; one that's missing or can't be read doesn't.
# enabled_case <what gh prints> [its exit status]
enabled_case() {
  local t_out="$1" t_rc="${2:-0}"
  : >"$tmp/log"
  # shellcheck disable=SC2034,SC2329
  (
    # shellcheck disable=SC1091
    source "$tmp/lib.sh"
    set +e
    gh() {
      echo "gh $*" >>"$tmp/log"
      printf '%s\n' "$t_out"
      return "$t_rc"
    }
    (
      set -e
      aws_enabled
      echo starts
    ) 2>&1
    echo "status=$?"
    cat "$tmp/log"
  )
}
out="$(enabled_case true)"
if is starts && is 'gh variable get AWS_ENABLED'; then ok; else bad "an up with AWS on: $out"; fi
for value in false TRUE "" "true false"; do
  out="$(enabled_case "$value")"
  if lacks '^starts' && is status=2 && is '  gh variable set AWS_ENABLED --body true'; then ok; else bad "an up with AWS_ENABLED '$value': $out"; fi
done
out="$(enabled_case 'variable AWS_ENABLED was not found' 1)"
if lacks '^starts' && is status=2 && has 'was not found'; then ok; else bad "an up with no AWS_ENABLED: $out"; fi
out="$(enabled_case true 1)"
if lacks '^starts' && is status=2; then ok; else bad "an up when gh fails: $out"; fi
# In up, right after AWS_ENABLED: every unit's lock is checked, before the images and before the first apply. Terraform would wait
# up to 10 minutes for a lock (-lock-timeout in infra/live/root.hcl) and then stop without the command that
# releases it.
up_fn="$(line_of 'up() {')"
up_enabled="$(line_of '  aws_enabled')"
# shellcheck disable=SC2016 # the line as it reads in env.sh, not expanded
up_locks="$(line_of '  for unit in network eks gitops; do check_lock "$unit"; done')"
up_images="$(line_of '  step "Images"')"
up_network="$(line_of '  tg network apply')"
if [ -n "$up_fn" ] && [ -n "$up_enabled" ] && [ -n "$up_locks" ] && [ -n "$up_images" ] && [ -n "$up_network" ] &&
  [ "$up_fn" -lt "$up_enabled" ] && [ "$up_enabled" -lt "$up_locks" ] && [ "$up_locks" -lt "$up_images" ] && [ "$up_images" -lt "$up_network" ] &&
  [ "$(grep -cE '^ *tg [a-z]+ apply' "$here/env.sh")" = 3 ]; then
  ok
else bad "up: AWS_ENABLED and every unit's lock aren't checked before its images and its applies (lines $up_fn $up_enabled $up_locks $up_images $up_network)"; fi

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

echo "platform/env.sh point_domain and unpoint_domain, the logs' volume, a down run again, the releases it forgets and the locks up checks: $pass passed, $fail failed"
[ "$fail" = 0 ]
