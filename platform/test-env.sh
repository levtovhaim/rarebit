#!/usr/bin/env bash
# Tests for platform/env.sh's point_domain (ADR 0125), run by make check (the env-tests hook): with kubectl
# and aws replaced by stubs, it points the domain only once the web Ingress names the domain Argo CD's
# cluster Secret carries, stops when Argo CD never gets there, and checks every value before AWS sees it.
# Nothing here reaches a cluster or AWS.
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

zone=/hostedzone/Z0123456789ABCDEFGHIJ
lb_zone=Z215JYRZR1TBD5

# No domain anywhere: plain HTTP on the ALB's address, and nothing asks AWS.
out="$(run_case "" "" "" "")"
grep -qx "host= origin=http://$alb" <<<"$out" && ! grep -q '^aws ' <<<"$out" && ! grep -q '^sleep' <<<"$out" &&
  ok || bad "no domain: $out"

# A domain the Ingress already names: one alias record to this ALB, in the domain's zone, then HTTPS.
out="$(run_case example.com "$zone" "$lb_zone" example.com)"
grep -qx "host=example.com origin=https://example.com" <<<"$out" && ! grep -q '^sleep' <<<"$out" &&
  ok || bad "domain: $out"
batch="$(grep '^aws route53 change-resource-record-sets' <<<"$out" | sed 's/.*--change-batch //')"
jq -e --arg alb "$alb." '.Changes == [{"Action":"UPSERT","ResourceRecordSet":{"Name":"example.com.","Type":"A",
  "AliasTarget":{"HostedZoneId":"Z215JYRZR1TBD5","DNSName":$alb,"EvaluateTargetHealth":false}}}]' <<<"$batch" >/dev/null &&
  ok || bad "domain: the change batch: $batch"
grep -q -- "--hosted-zone-id $zone" <<<"$out" && ok || bad "domain: not in the domain's zone: $out"
grep -q '^aws route53 wait resource-record-sets-changed --id /change/C0001' <<<"$out" && ok || bad "domain: no wait for INSYNC: $out"

# The race (prod, 2026-12-08): gitops has written the domain, Argo CD hasn't synced the Ingress yet. It waits,
# then points the domain.
out="$(run_case example.com "$zone" "$lb_zone" "" "" example.com)"
grep -qx "host=example.com origin=https://example.com" <<<"$out" && [ "$(grep -c '^sleep' <<<"$out")" = 2 ] &&
  grep -q 'waiting for Argo CD to give the web Ingress its host: example.com (now none)' <<<"$out" &&
  grep -q '^aws route53 change-resource-record-sets' <<<"$out" && ok || bad "Ingress late: $out"

# The domain removed on a running cluster: it waits for the Ingress to drop the host, then points nothing.
out="$(run_case "" "" "" example.com "")"
grep -qx "host= origin=http://$alb" <<<"$out" && [ "$(grep -c '^sleep' <<<"$out")" = 1 ] && ! grep -q '^aws ' <<<"$out" &&
  ok || bad "domain removed: $out"

# Argo CD never gets there: it stops with what it saw, before any AWS call.
out="$(WAIT=0 run_case example.com "$zone" "$lb_zone" "")"
grep -q "the web Ingress names 'no host', not 'example.com'" <<<"$out" && ! grep -q '^aws ' <<<"$out" &&
  ! grep -q '^host=' <<<"$out" && ok || bad "never synced: $out"
out="$(WAIT=0 run_case example.com "$zone" "$lb_zone" other.example.com)"
grep -q "the web Ingress names 'other.example.com', not 'example.com'" <<<"$out" && ! grep -q '^aws ' <<<"$out" &&
  ok || bad "another host: $out"

# A read that fails stops it; it never carries on as if there were no domain.
out="$(SECRET_FAILS=1 run_case example.com "$zone" "$lb_zone" example.com)"
grep -q "can't read Argo CD's cluster Secret" <<<"$out" && ! grep -q '^aws ' <<<"$out" && ! grep -q '^host=' <<<"$out" &&
  ok || bad "Secret unreadable: $out"
out="$(INGRESS_FAILS=1 run_case example.com "$zone" "$lb_zone" example.com)"
! grep -q '^host=' <<<"$out" && ! grep -q '^aws ' <<<"$out" && ! grep -qx 'exit=0' <<<"$out" &&
  ok || bad "Ingress unreadable: $out"

# Every value is checked before AWS sees it.
out="$(run_case example.com None "$lb_zone" example.com)"
grep -q "no hosted zone for example.com" <<<"$out" && ! grep -q change-resource-record-sets <<<"$out" &&
  ok || bad "no zone: $out"
out="$(run_case example.com "$zone" None example.com)"
grep -q "no load balancer named" <<<"$out" && ! grep -q change-resource-record-sets <<<"$out" &&
  ok || bad "no ALB: $out"
quoted='example.com","Type":"TXT'
out="$(run_case "$quoted" "$zone" "$lb_zone" "$quoted")"
grep -q "isn't a domain" <<<"$out" && ! grep -q '^aws ' <<<"$out" && ok || bad "a host with quotes: $out"

echo "platform/env.sh point_domain: $pass passed, $fail failed"
[ "$fail" = 0 ]
