#!/usr/bin/env bash
# Tests for platform/env.sh, run by make check (the env-tests hook). point_domain (ADR 0125): with kubectl and
# aws replaced by stubs, it points the domain only once the web Ingress names the domain Argo CD's cluster
# Secret carries, stops when Argo CD never gets there, and checks every value before AWS sees it. down deletes
# the logs' volume and waits for it (ADR 0139). Nothing here reaches a cluster or AWS.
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
line_of() { grep -nxF -- "$1" "$here/env.sh" | head -n1 | cut -d: -f1; }
logs="$(line_of "    delete_logs")"
logs_wait="$(line_of "    wait_gone \"the logs' volume\" 600 logs_volumes")"
postgres="$(line_of "    step \"Postgres and its volume\"")"
every_volume="$(grep -nF "wait_gone \"Postgres's volume\"" "$here/env.sh" | head -n1 | cut -d: -f1)"
if [ -n "$logs" ] && [ -n "$every_volume" ] && [ "$logs" -lt "$logs_wait" ] && [ "$logs_wait" -lt "$postgres" ] &&
  [ "$postgres" -lt "$every_volume" ]; then
  ok
else bad "down: the logs' volume isn't deleted and waited for before Postgres's volume (lines $logs $logs_wait $postgres $every_volume)"; fi

echo "platform/env.sh point_domain and the logs' volume: $pass passed, $fail failed"
[ "$fail" = 0 ]
