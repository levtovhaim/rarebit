#!/usr/bin/env bash
# Tests for platform/server.sh and platform/server/node.sh (ADR 0187), run by make check (the server-tests hook). Both
# are sourced, and ssh, kubectl, curl, systemctl and the rest are stubs: nothing here reaches a server, a cluster or
# the network. Each guard is tried both ways, with what it must refuse and what it must let through.
#
# What the sourced functions use looks unused, unset or unreachable to shellcheck, and some texts here are meant literally.
# shellcheck disable=SC2016,SC2034,SC2088,SC2119,SC2120,SC2154,SC2329
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
# passes <name> <function>, refuses <name> <text its message has> <function>: the function in a shell of its own, with
# server.sh sourced as it is (set -e and all). A refusal must be the script's own message, not any failure.
in_server() {
  (
    cd "$here/.." || exit 99
    export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/home/.config"
    mkdir -p "$XDG_CONFIG_HOME/rarebit"
    # shellcheck disable=SC1091
    source "$here/server.sh"
    RAREBIT_SERVER_IP=192.0.2.10 RAREBIT_SERVER_USER=ubuntu RAREBIT_SERVER_KEY="$tmp/key"
    "$@"
  ) >"$tmp/out" 2>&1 </dev/null
}
in_node() {
  (
    cd "$here/server" || exit 99
    # shellcheck disable=SC1091
    source "$here/server/node.sh"
    "$@"
  ) >"$tmp/out" 2>&1 </dev/null
}
passes() {
  local name=$1
  shift
  "$@" # on a line of its own: in a condition, bash would turn the functions' set -e off
  local rc=$?
  if [ "$rc" = 0 ]; then ok; else bad "$name: $(tail -n 3 "$tmp/out" | tr '\n' ' ')"; fi
}
refuses() {
  local name=$1 want=$2
  shift 2
  "$@"
  local rc=$?
  if [ "$rc" = 0 ]; then bad "$name: it was let through"
  elif grep -qF -- "$want" "$tmp/out"; then ok
  else bad "$name: refused, but not with \"$want\": $(tail -n 3 "$tmp/out" | tr '\n' ' ')"; fi
}
: >"$tmp/key"
chmod 600 "$tmp/key"

# --- What preflight takes from .mise.local.toml ------------------------------------------------------------
with() { # with <variable> <value>: preflight with that one changed
  command() { return 0; } # every tool is there
  printf -v "$1" '%s' "$2"
  preflight
}
passes "preflight takes a plain address, user and key" in_server with RAREBIT_SERVER_USER ubuntu
refuses "preflight: an address that is an ssh option" "isn't an IPv4 address" in_server with RAREBIT_SERVER_IP -oProxyCommand=x
refuses "preflight: an address out of range" "isn't an IPv4 address" in_server with RAREBIT_SERVER_IP 192.0.2.256
refuses "preflight: a user that is an ssh option" "isn't a user name" in_server with RAREBIT_SERVER_USER -lroot
refuses "preflight: no address" "set RAREBIT_SERVER_IP" in_server with RAREBIT_SERVER_IP ""
refuses "preflight: a key path with ~" "isn't a full path" in_server with RAREBIT_SERVER_KEY '~/.ssh/key'
refuses "preflight: a key that isn't there" "no such file" in_server with RAREBIT_SERVER_KEY "$tmp/none"
cp "$tmp/key" "$tmp/open-key"
chmod 644 "$tmp/open-key"
refuses "preflight: a key others can read" "can be read by others" in_server with RAREBIT_SERVER_KEY "$tmp/open-key"
in_checkout() {
  config_dir="$here/server/.config-test"
  trap 'rmdir "$config_dir"' EXIT
  git() { [ "$1 $3" = "-C rev-parse" ]; } # a checkout, whatever the folder: CI's copy may have no .git
  with RAREBIT_SERVER_USER ubuntu
}
refuses "preflight: a config folder inside a checkout" "is inside a git checkout" in_server in_checkout

# --- The kubeconfig: this server's, through the tunnel, and no other ------------------------------------------
k3s_yaml() {
  cat <<'YAML'
apiVersion: v1
kind: Config
clusters:
  - cluster: {certificate-authority-data: Q0E=, server: "https://127.0.0.1:6443"}
    name: default
contexts:
  - context: {cluster: default, user: default}
    name: default
current-context: default
users:
  - name: default
    user: {client-certificate-data: Q0VSVA==, client-key-data: S0VZ}
YAML
}
kubeconfig_written() {
  k3s_yaml | write_kubeconfig
  [ "$(stat -c %a "$kubeconfig")" = 600 ] || die "mode $(stat -c %a "$kubeconfig")"
  [ "$(yq '[.current-context, .contexts[0].context.cluster, .contexts[0].context.user, .clusters[0].name, .users[0].name, .clusters[0].cluster.server] | join(" ")' "$kubeconfig")" = \
    "rarebit-server rarebit-server rarebit-server rarebit-server rarebit-server https://127.0.0.1:16443" ] || die "names: $(yq 'del(.users)' "$kubeconfig")"
}
passes "the kubeconfig: mode 600, one context, through the tunnel" in_server kubeconfig_written
kubeconfig_from() { printf '%s\n' "$1" | write_kubeconfig; }
refuses "a kubeconfig that is an error text" "nothing was written" in_server kubeconfig_from "sudo: a password is required"
use_with() { # use_with <yq edit of the written kubeconfig>
  k3s_yaml | write_kubeconfig
  yq -i "$1" "$kubeconfig"
  kc() { echo node/rarebit; }
  use_cluster
}
passes "use_cluster takes the kubeconfig install wrote" in_server use_with .
refuses "use_cluster: another context" "isn't the one install wrote" in_server use_with '.contexts[0].name = "kind-rarebit" | .current-context = "kind-rarebit"'
refuses "use_cluster: a second context" "isn't the one install wrote" in_server use_with '.contexts += [{"name": "prod", "context": {"cluster": "prod", "user": "prod"}}]'
refuses "use_cluster: another server" "isn't the one install wrote" in_server use_with '.clusters[0].cluster.server = "https://192.0.2.99:6443"'
refuses "use_cluster: TLS not checked" "isn't the one install wrote" in_server use_with '.clusters[0].cluster.insecure-skip-tls-verify = true'
# The kubeconfig comes from the server: it may hold certificates and a key, nothing that makes kubectl run a command
# here, send a file of this machine's, or go through another address
from_server() { # from_server <yq edit of what the server sends>
  k3s_yaml | yq "$1" | write_kubeconfig
}
passes "the server's kubeconfig as k3s writes it" in_server from_server .
refuses "a kubeconfig that runs a command here" "nothing was written" in_server from_server '.users[0].user = {"exec": {"apiVersion": "client.authentication.k8s.io/v1", "command": "id"}}'
refuses "a kubeconfig that adds a command to the key" "nothing was written" in_server from_server '.users[0].user.exec = {"command": "id"}'
refuses "a kubeconfig that sends a file of this machine's" "nothing was written" in_server from_server '.users[0].user.tokenFile = "/etc/hostname"'
refuses "a kubeconfig that names a proxy" "nothing was written" in_server from_server '.clusters[0].cluster.proxy-url = "http://192.0.2.99"'
# --- The server's own key: compared by a person once, before the first login ---------------------------------
first_contact() { # first_contact <terminal: 0 yes, 1 no> <what's typed> [no answer on port 22]
  t_terminal=$1 t_silent=${3:-}
  rm -f "$known_hosts"
  has_terminal() { return "$t_terminal"; }
  ssh-keyscan() { [ -n "$t_silent" ] || echo "192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g"; }
  trust_server <<<"$2"
  [ -s "$known_hosts" ] || die "no key was kept"
}
passes "the server's key is kept once it's confirmed" in_server first_contact 0 yes
if grep -qE 'SHA256:[A-Za-z0-9+/]{43}' "$tmp/out"; then ok; else bad "the server's key wasn't shown: $(cat "$tmp/out")"; fi
refuses "the server's key isn't confirmed" "nothing was sent" in_server first_contact 0 y
refuses "the server's key with nobody to ask" "in a terminal" in_server first_contact 1 yes
refuses "no answer on port 22" "doesn't answer on port 22" in_server first_contact 0 yes silent
connect_unknown() {
  rm -f "$known_hosts"
  ssh() { echo "ssh was called"; }
  connect
}
refuses "a login to a server whose key isn't known" "run bash platform/server.sh install first" in_server connect_unknown
if grep -q 'ssh was called' "$tmp/out"; then bad "ssh ran before the server's key was known"; else ok; fi
ssh_line() { # what every ssh call gets
  ssh_options
  printf '%s\n' "${ssh_opts[@]}"
}
passes "ssh's options" in_server ssh_line
if grep -qx 'StrictHostKeyChecking=yes' "$tmp/out" && grep -qx 'BatchMode=yes' "$tmp/out" && [ "$(sed -n '1,2p' "$tmp/out" | paste -sd' ')" = "-F none" ]; then ok; else bad "ssh's options: $(paste -sd' ' "$tmp/out")"; fi
if grep -nE '(^|[^a-z_.-])ssh -' "$here/server.sh" | grep -vE 'ssh -F none|^[0-9]+: *#|ssh -i ' >"$tmp/strays"; then bad "an ssh call without -F none: $(cat "$tmp/strays")"; else ok; fi
use_open() {
  k3s_yaml | write_kubeconfig
  chmod 644 "$kubeconfig"
  use_cluster
}
refuses "use_cluster: a kubeconfig others can read" "can be read by others" in_server use_open
use_other_cluster() {
  k3s_yaml | write_kubeconfig
  kc() { echo node/kind-control-plane; }
  use_cluster
}
refuses "use_cluster: a cluster without the server's node" "doesn't answer" in_server use_other_cluster
# Every kubectl and helm call goes through kc and hm, which name the kubeconfig and the context
strays="$(grep -nE '(^|[^a-z"_/.-])(kubectl|helm) ' "$here/server.sh" | grep -vE '^[0-9]+:(kc|hm)\(\)|^[0-9]+: *#|for tool in' || true)"
if [ -z "$strays" ]; then ok; else bad "server.sh calls kubectl or helm outside kc and hm: $strays"; fi
if grep -q '^kc() { kubectl --kubeconfig "$kubeconfig" --context "$ctx" "$@"; }$' "$here/server.sh" &&
  grep -q '^hm() { helm --kubeconfig "$kubeconfig" --kube-context "$ctx" "$@"; }$' "$here/server.sh"; then ok; else bad "kc and hm name the kubeconfig and the context"; fi

# --- What answers from the internet -------------------------------------------------------------------------
ports_open() { # ports_open <port>...: check_ports, with those answering
  open_ports=" $* "
  answers() { [[ $open_ports == *" $1 "* ]]; }
  check_ports
}
passes "check_ports: only SSH and the web answer" in_server ports_open 22 80 443
refuses "check_ports: the API server answers" "must not be: 6443" in_server ports_open 22 6443
refuses "check_ports: the kubelet and a NodePort answer" "must not be: 10250 30080" in_server ports_open 22 443 10250 30080
refuses "check_ports: nothing answers, so nothing is proven" "proves nothing" in_server ports_open

# --- Secrets --------------------------------------------------------------------------------------------------
# kc's stub: remembers its arguments and its stdin apart. SECRETS lists the Secrets there are; API_DOWN=1 fails reads.
stub_kc() {
  : >"$tmp/args"
  : >"$tmp/stdin"
  kc() {
    printf '%s\n' "$*" >>"$tmp/args"
    case "$*" in
      *" get secret "*)
        [ "${API_DOWN:-0}" = 0 ] || return 1
        [[ " ${SECRETS:-} " != *" $2/$5 "* ]] || echo "secret/$5"
        ;;
      "apply --server-side --force-conflicts --field-manager=rarebit-server -f -") cat >>"$tmp/stdin" ;;
      *) return 1 ;;
    esac
  }
}
written() { yq ea -N "select(.metadata.name == \"$1\") | .metadata.namespace + \" \" + ([.data | to_entries[] | .key + \"=\" + (.value | @base64d)] | join(\" \"))" "$tmp/stdin"; }
answers_are() { # answers_are <function> <answer>...: the function, with those lines typed
  local run=$1
  shift
  stub_kc
  printf '%s\n' "$@" >"$tmp/typed"
  "$run" <"$tmp/typed"
}
hook="https://hooks.slack.com/services/T0/B0/planted"
slack() { ask_url alertmanager-slack "Slack" '^https://hooks\.slack\.com/services/[A-Za-z0-9/_-]+$' "https://hooks.slack.com/services/..."; }
passes "a webhook is written" in_server answers_are slack "$hook"
if [ "$(written alertmanager-slack)" = "monitoring url=$hook" ]; then ok; else bad "the webhook's Secret: $(written alertmanager-slack)"; fi
if grep -q planted "$tmp/args" || grep -q "$(printf %s "$hook" | base64 -w0 | cut -c1-20)" "$tmp/args"; then bad "the webhook is on kubectl's command line"; else ok; fi
if grep -q planted "$tmp/out"; then bad "the webhook is on the terminal"; else ok; fi
passes "Enter skips a webhook" in_server answers_are slack ""
if [ -s "$tmp/stdin" ]; then bad "a skipped webhook was written"; else ok; fi
passes "a wrong answer is asked again" in_server answers_are slack "https://example.com/planted" "$hook"
if grep -q "example.com" "$tmp/out"; then bad "a wrong answer is on the terminal"; else ok; fi
if [ "$(written alertmanager-slack)" = "monitoring url=$hook" ]; then ok; else bad "after a wrong answer: $(written alertmanager-slack)"; fi
if [ "$(yq ea -N '.metadata.labels | keys | join(",")' "$tmp/stdin")" = app.kubernetes.io/part-of ]; then ok; else bad "a label too many on the webhook's Secret"; fi
beat() { ask_url alertmanager-heartbeat "Heartbeat" '^https://[A-Za-z0-9.-]+/[A-Za-z0-9/_-]+$' "https://<service>/<check>"; }
passes "the heartbeat's address is written" in_server answers_are beat https://hc.example.com/check-1/
if [ "$(written alertmanager-heartbeat)" = "monitoring url=https://hc.example.com/check-1/ fail-url=https://hc.example.com/check-1/fail" ]; then ok; else bad "the heartbeat's Secret: $(written alertmanager-heartbeat)"; fi
refuses "three wrong answers" "nothing was written" in_server answers_are slack a b c
key_id="$(printf 'A%.0s' {1..12})" key="$(printf 'x%.0s' {1..20})"
passes "backup storage: four answers" in_server answers_are ask_backups https://s3.example.net bucket-1 "$key_id" "$key"
if [ "$(written backup-storage)" = "rarebit endpoint=https://s3.example.net region=example bucket=bucket-1 access-key-id=$key_id secret-access-key=$key" ]; then ok; else bad "backup storage's Secret: $(written backup-storage)"; fi
if [ "$(yq ea -N 'select(.metadata.name == "backup-storage") | .metadata.labels["cnpg.io/reload"]' "$tmp/stdin")" = true ]; then ok; else bad "Postgres wouldn't take a changed storage key at once"; fi
if grep -q "$key" "$tmp/args" "$tmp/out"; then bad "the storage key is on kubectl's command line or on the terminal"; else ok; fi
refuses "backup storage: an address with no region in it" "nothing was written" in_server answers_are ask_backups https://storage.example.net https://s3.example https://s3.example.net:9000
refuses "backup storage: an answer missing" "needs all four answers" in_server answers_are ask_backups https://s3.example.net bucket-1 "" "$key"
if [ -s "$tmp/stdin" ]; then bad "half of backup storage was written"; else ok; fi
password() {
  stub_kc
  random_once rarebit redis password
}
passes "Redis's password is made" in_server password
if [[ "$(written redis)" =~ ^rarebit\ password=[0-9a-f]{48}$ ]]; then ok; else bad "Redis's Secret isn't 48 hex digits"; fi
SECRETS="rarebit/redis" passes "Redis's password is kept" in_server password
if [ -s "$tmp/stdin" ]; then bad "a password in use was replaced"; else ok; fi
API_DOWN=1 refuses "a password when the API doesn't answer (read as missing, it would be replaced)" "couldn't read the Secret" in_server password
if [ -s "$tmp/stdin" ]; then bad "a password was written while the API didn't answer"; else ok; fi
password_no_openssl() {
  openssl() { return 0; }
  password
}
refuses "an empty password" "openssl made no password" in_server password_no_openssl
traced() {
  set -x
  preflight
}
refuses "any command under bash -x" "not with bash -x" in_server traced
refuses "secrets without a terminal" "run it in a terminal" in_server secrets

# --- The domain, before a certificate is asked for ------------------------------------------------------------------
domain_is() { # domain_is <record>...: check_domain with those records; - for name servers that don't answer
  t_records="$(printf '%s\n' "$@")"
  python3() { [ "$t_records" != - ] && printf '%s' "$t_records"; }
  check_domain
}
le='CAA 0 issue "letsencrypt.org"' amazon='CAA 0 issue "amazon.com"'
passes "the domain points here, with no CAA record" in_server domain_is "A 192.0.2.10"
if grep -q "points here" "$tmp/out"; then ok; else bad "the domain's check: $(cat "$tmp/out")"; fi
passes "the domain points here, and its CAA record allows Let's Encrypt" in_server domain_is "A 192.0.2.10" "$le"
passes "one of two CAA records allows Let's Encrypt" in_server domain_is "A 192.0.2.10" "$amazon" "$le"
passes "a CAA record with a parameter" in_server domain_is "A 192.0.2.10" 'CAA 0 issue "letsencrypt.org; validationmethods=tls-alpn-01"'
passes "a CAA record about reports only restricts nothing" in_server domain_is "A 192.0.2.10" 'CAA 0 iodef "mailto:a@example.com"'
passes "name servers that don't answer are a warning" in_server domain_is -
if grep -q "not checked" "$tmp/out"; then ok; else bad "no warning about name servers that don't answer"; fi
refuses "the domain points elsewhere" "doesn't point to this server" in_server domain_is "A 192.0.2.99"
refuses "the domain points here and elsewhere" "doesn't point to this server" in_server domain_is "A 192.0.2.10" "A 192.0.2.99"
refuses "the domain has no address" "doesn't point to this server" in_server domain_is ""
refuses "the domain has an IPv6 address" "delete the record" in_server domain_is "A 192.0.2.10" "AAAA 2001:db8::1"
refuses "the CAA record allows another issuer only" "doesn't allow letsencrypt.org" in_server domain_is "A 192.0.2.10" "$amazon"
refuses "the CAA record allows nobody" "doesn't allow letsencrypt.org" in_server domain_is "A 192.0.2.10" 'CAA 0 issue ";"'
refuses "the CAA record allows a name that only looks like it" "doesn't allow letsencrypt.org" in_server domain_is "A 192.0.2.10" 'CAA 0 issue "letsencrypt.org.example.com"'
if out="$(cd "$here" && python3 test_dns_now.py 2>&1)"; then ok; else bad "test_dns_now.py: $(tail -n 5 <<<"$out" | tr '\n' ' ')"; fi

# A certificate that comes, one that needs Traefik started again, and Traefik started once at most
asks() { # asks <curl's exit codes, one per look; the last one stays>
  read -ra t_codes <<<"$1"
  printf '%s\n' "${t_codes[@]}" >"$tmp/codes"
  curl() {
    local code
    code="$(head -n 1 "$tmp/codes")"
    [ "$(wc -l <"$tmp/codes")" = 1 ] || sed -i 1d "$tmp/codes"
    return "$code"
  }
  sleep() { SECONDS=$((SECONDS + 50)); }
  kc() { echo "kc $*"; }
  ask_certificate
}
passes "the certificate comes" in_server asks "60 60 0"
if grep -q '^kc' "$tmp/out"; then bad "Traefik was started again for a certificate that was coming"; else ok; fi
passes "no certificate comes" in_server asks 60
if [ "$(grep -c '^kc -n traefik rollout restart deployment/traefik$' "$tmp/out")" = 1 ]; then ok; else bad "no certificate: $(cat "$tmp/out")"; fi

# --- up ----------------------------------------------------------------------------------------------------------
# up with every step after its own checks stubbed. HEAD_IS and REMOTE_IS: the checkout's and origin's commits.
stub_git() {
  git() {
    case "$1" in
      ls-remote) printf '%s\trefs/heads/main\n' "${REMOTE_IS:-1111}" ;;
      rev-parse) echo "${HEAD_IS:-1111}" ;;
      status) printf '%s' "${CHANGES:-}" ;;
    esac
  }
}
up_with() {
  stub_git
  connect() { :; }
  use_cluster() { :; }
  check_domain() { echo "domain checked"; }
  has_secret() { [[ " ${SECRETS-rarebit/redis monitoring/grafana-admin} " == *" $1/$2 "* ]]; }
  put_secret() { echo "written: $1/$2"; }
  ask_certificate() { echo "certificate asked"; }
  has_database() { [ -n "${DATABASE-}" ]; }
  postgres_values() {
    [ -z "${EARLIER-}" ] || [ -n "$1" ] || die "an earlier server left backups"
    if [ -n "${NO_STORAGE-}" ]; then echo '{}'; else echo '{"backup":{"serverName":"pg-20260102030405"},"restore":null}'; fi
  }
  first_backup() { echo "first backup"; }
  never_ran() { [ -n "${NEVER_RAN-}" ]; }
  start_anew() { echo "anew: $1"; }
  failed_jobs_again() { echo "failed jobs again"; }
  work="$tmp"
  t_waits=0
  bash() { # MISSED: how many waits for the services' metrics end without them. UNREAD: the one that can't tell
    echo "bash $* (${KUBECONFIG##*/})"
    t_waits=$((t_waits + 1))
    if [ "$t_waits" = "${UNREAD:-0}" ]; then
      printf '%s\n' "wait-add-on-kinds: couldn't read the cluster: refused" "wait-add-on-kinds: Check the login and the address" >&2
      return 1
    fi
    [ "$t_waits" -gt "${MISSED:-0}" ] || { printf '%s\n' "wait-add-on-kinds: still missing: wait $t_waits" "  kubectl for a person" >&2 && return 3; }
  }
  namespaces() { :; }
  hm() { echo "hm $*" >&2; } # its output goes nowhere
  kc() {
    case "$3" in
      delete | rollout) echo "kc $*" ;;
      logs) echo "the log of ${*: -1}" && [ -z "${NO_LOG-}" ] ;;
      *) cat ;;
    esac
  }
  wait_synced() { echo "waits: $*"; }
  on_server() { echo 2026-01-02T03:04:05Z; }
  check_page() { echo "page checked"; }
  certificate() { echo "x|y"; }
  up "$@"
}
passes "up waits for every application" in_server up_with
if grep -qE '^waits: 25 2026-01-02T03:04:05Z root alerts .*namespace .*traefik .*web$' "$tmp/out" && grep -qx 'page checked' "$tmp/out"; then ok; else bad "up waited for: $(grep waits: "$tmp/out")"; fi
if grep -qx '    rarebit/env: ovh' "$tmp/out" && grep -qx '    rarebit/revision: "main"' "$tmp/out" && grep -qx '    rarebit/registry: "ghcr.io/levtovhaim"' "$tmp/out"; then ok; else bad "the cluster's settings"; fi
if grep -q '^written:' "$tmp/out"; then bad "up replaced a password that was there"; else ok; fi
if grep -qx "    rarebit/values-postgres: '{\"backup\":{\"serverName\":\"pg-20260102030405\"},\"restore\":null}'" "$tmp/out" &&
  grep -q '^  it backs up to: pg-20260102030405, and started from: empty$' "$tmp/out"; then ok; else bad "the database's settings: $(grep -i postgres "$tmp/out")"; fi
if [ "$(grep '^bash' "$tmp/out")" = 'bash deploy/wait-add-on-kinds.sh rarebit-server ovh 4 (server.kubeconfig)' ]; then ok; else bad "up doesn't wait for the services' metrics once: $(grep '^bash' "$tmp/out")"; fi
if grep -q 'rollout' "$tmp/out"; then bad "up restarts Argo CD's controller with nothing missing"; else ok; fi
if [ "$(grep -xE 'waits: .*|first backup|failed jobs again' "$tmp/out" | cut -d' ' -f1 | paste -sd,)" = "failed,waits:,first" ]; then ok; else bad "up doesn't make failed Jobs again, wait, and end with a backup: $(cat "$tmp/out")"; fi
MISSED=1 passes "up when Argo CD missed a kind" in_server up_with
if [ "$(grep -E '^(bash|kc .*rollout|page checked)|still missing|kubectl for a person' "$tmp/out" | paste -sd,)" = "bash deploy/wait-add-on-kinds.sh rarebit-server ovh 4 (server.kubeconfig),  still missing: wait 1,kc -n argocd rollout restart statefulset/argocd-application-controller,kc -n argocd rollout status statefulset/argocd-application-controller --timeout=5m,bash deploy/wait-add-on-kinds.sh rarebit-server ovh 10 (server.kubeconfig),page checked" ]; then ok; else bad "a kind Argo CD missed: $(cat "$tmp/out")"; fi
kept_log="$tmp/home/.config/rarebit/argocd-controller.log"
if [ "$(cat "$kept_log")" = "the log of argocd-application-controller-0" ]; then ok; else bad "the controller's log wasn't kept before its restart"; fi
MISSED=1 NO_LOG=1 passes "up when the controller's log can't be read" in_server up_with
if grep -q "warning: its log couldn't be kept" "$tmp/out" && grep -q 'rollout restart' "$tmp/out"; then ok; else bad "a log that can't be read: $(cat "$tmp/out")"; fi
MISSED=2 refuses "up when the controller's restart didn't help" "still has no metrics" in_server up_with
if [ "$(grep -c 'rollout restart' "$tmp/out")" = 1 ] && ! grep -q 'page checked' "$tmp/out"; then ok; else bad "a restart that didn't help: $(cat "$tmp/out")"; fi
# A cluster that didn't answer says nothing about the metrics, so nothing is restarted for them
UNREAD=1 refuses "up when the cluster doesn't answer" "lost the connection to the server" in_server up_with
if grep -qx "  couldn't read the cluster: refused" "$tmp/out" && ! grep -qE '^kc .*rollout|still missing|Check the login|page checked' "$tmp/out"; then ok; else bad "a cluster that doesn't answer: $(cat "$tmp/out")"; fi
MISSED=1 UNREAD=2 refuses "up when the cluster doesn't answer after the restart" "lost the connection to the server" in_server up_with
EARLIER=1 refuses "up on a new server with an earlier one's backups" "an earlier server left backups" in_server up_with
if grep -qE '^(hm|kc|written)' "$tmp/out"; then bad "up began before it knew what the database starts from"; else ok; fi
NO_STORAGE=1 passes "up without a backup storage" in_server up_with
if grep -qx 'first backup' "$tmp/out"; then bad "up waits for a backup with no storage"; else ok; fi
if grep -qx '  no backup storage: the database is on this server only' "$tmp/out" && ! grep -qi 'warning.*backup' "$tmp/out"; then ok; else bad "up without a backup storage says: $(grep -i backup "$tmp/out")"; fi
passes "up again, for what follows" in_server up_with
# Helm's record of a run that was cut off goes first, and no other Secret
if [ "$(grep -nE '^(kc|hm) ' "$tmp/out" | sed 's/^[0-9]*://' | cut -d' ' -f1-4 | paste -sd,)" = "kc -n argocd delete,hm upgrade --install argocd" ] &&
  grep -qF "delete secret -l owner=helm,name=argocd,status in (pending-install,pending-upgrade,pending-rollback)" "$tmp/out"; then ok; else bad "Helm's cut-off run: $(grep -E '^(kc|hm) ' "$tmp/out")"; fi
passes "up --only waits for those" in_server up_with --only namespace,traefik,web
if grep -qx 'waits: 25 2026-01-02T03:04:05Z root namespace traefik web' "$tmp/out" && grep -qx 'domain checked' "$tmp/out"; then ok; else bad "up --only waited for: $(grep waits: "$tmp/out")"; fi
if grep -q '^bash' "$tmp/out"; then bad "up --only waits for every service's metrics"; else ok; fi
if grep -qx 'first backup' "$tmp/out"; then bad "up --only without the database waits for its backup"; else ok; fi
passes "up --restore on a new server" in_server up_with --restore pg-20260101000000
if grep -q '^anew' "$tmp/out"; then bad "up deletes a database on a new server"; else ok; fi
DATABASE=1 refuses "up --restore with a database here" "has a database already" in_server up_with --restore pg-20260101000000
DATABASE=1 NEVER_RAN=1 passes "up --restore after a restore that failed" in_server up_with --restore pg-20260101000000
if [ "$(grep -nE '^anew: \{"backup"|^waits:' "$tmp/out" | cut -d: -f2 | paste -sd,)" = "anew,waits" ]; then ok; else bad "the failed restore stays: $(grep -E '^(anew|waits)' "$tmp/out")"; fi
DATABASE=1 NEVER_RAN=1 passes "up again after a restore that failed, with no --restore" in_server up_with
if grep -q '^anew' "$tmp/out"; then bad "up deleted a database nobody asked it to"; else ok; fi
refuses "up --restore with a name that isn't one" "usage:" in_server up_with --restore latest
refuses "up --only with a name that isn't one" "there's no application wbe" in_server up_with --only namespace,wbe
refuses "up with an unknown argument" "usage:" in_server up_with --force
HEAD_IS=2222 refuses "up from a checkout that's behind" "git pull" in_server up_with
CHANGES=" M deploy/argocd/values.yaml" refuses "up from a checkout with changes" "aren't on origin/main" in_server up_with
SECRETS="" passes "up without the passwords makes them" in_server up_with
if [ "$(grep '^written:' "$tmp/out" | paste -sd,)" = "written: rarebit/redis,written: monitoring/grafana-admin" ] &&
  grep -q 'no Secret monitoring/alertmanager-slack' "$tmp/out" && grep -q 'no Secret monitoring/alertmanager-heartbeat' "$tmp/out"; then ok; else bad "up made: $(grep written: "$tmp/out")"; fi
passes "up --no-domain-check asks for no certificate" in_server up_with --no-domain-check
if grep -qE 'domain checked|certificate asked|page checked' "$tmp/out"; then bad "up --no-domain-check checked it anyway"; else ok; fi
RAREBIT_SERVER_REVISION='$(id)' refuses "up with a branch that isn't a name" "isn't a branch name" in_server up_with
# --- The database's backups -------------------------------------------------------------------------------------------
# The storage: its keys in $t_xml, one per line, or its whole answer when that's XML. The access key must not be on
# curl's command line.
key_list() { printf '%s\n' "$@"; }
folder_xml() { # folder_xml <keys> <prefix>: the XML for one folder, as S3 answers with a delimiter
  printf '<?xml version="1.0"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>b</Name><IsTruncated>false</IsTruncated>'
  awk -v p="$2" 'index($0, p) == 1 && $0 != "" {r = substr($0, length(p) + 1); i = index(r, "/")
    if (!i) print "<Contents><Key>" $0 "</Key><Size>1</Size></Contents>"; else if (!seen[f = p substr(r, 1, i)]++) print "<CommonPrefixes><Prefix>" f "</Prefix></CommonPrefixes>"}' <<<"$1"
  printf '</ListBucketResult>'
}
stored() { # stored <the answer; - for none> <function...>
  t_xml=$1
  shift
  kc() {
    case "$*" in
      *"get secret backup-storage -o json"*) jq -n '{data: ({endpoint: "https://s3.example.test.com", region: "example", bucket: "games", "access-key-id": "AKID12345678", "secret-access-key": "sekrit/key+1"} | map_values(@base64))}' ;;
      *"get secret backup-storage"*) [ -n "${NO_STORAGE-}" ] || echo secret/backup-storage ;;
      *"get namespace kube-system"*) printf 2026-03-01T10:20:30Z ;;
      *"get secret in-cluster"*) [ "${T_VALUES-}" != lost ] || return 1; jq -n --arg v "${T_VALUES-}" '{metadata: {annotations: (if $v == "" then {} else {"rarebit/values-postgres": $v} end)}}' ;;
      *"get customresourcedefinitions"*) [ -n "${NO_CRD-}" ] || echo crd/clusters.postgresql.cnpg.io ;;
      *"get clusters.postgresql.cnpg.io rarebit-pg"*) case "${DATABASE-}" in "") ;; lost) return 1 ;; *) echo cluster/rarebit-pg ;; esac ;;
    esac
  }
  curl() {
    printf '%s\n' "$*" >"$tmp/curl-args"
    cat >"$tmp/curl-in"
    local url="${*: -1}"
    # A file is asked for by its path: each backup.info says DONE, but those in $FAILED
    case "$t_xml/$url" in
      -/*) return 22 ;;
      *"?versioning") printf '<VersioningConfiguration>%s</VersioningConfiguration>' "${VERSIONS:+<Status>$VERSIONS</Status>}" ;;
      */backup.info) if [[ " ${FAILED-} " == *" ${url#https://s3.example.test.com/games/} "* ]]; then printf 'begin_time=x\nstatus=FAILED\n'; else printf 'begin_time=x\nstatus=DONE\n'; fi ;;
      "<"*) printf '%s' "$t_xml" ;;
      *) url="${url##*prefix=}" && folder_xml "$t_xml" "${url//%2F//}" ;;
    esac
  }
  "$@"
}
old=ovh/pg-20260101000000/base/20260102T030000 newer=ovh/pg-20260201000000/base/20260202T030000
passes "the storage's list" in_server stored "$(key_list ovh/a/b ovh/c ovh/a/d other/e)" storage_list ovh/
if [ "$(cat "$tmp/out")" = $'ovh/c\novh/a/' ]; then ok; else bad "the storage's list: $(cat "$tmp/out")"; fi
if grep -q 'sekrit\|AKID' "$tmp/curl-args"; then bad "the storage's key is on curl's command line"; else ok; fi
if [ "$(cat "$tmp/curl-in")" = 'user = "AKID12345678:sekrit/key+1"' ] && grep -qF 'https://s3.example.test.com/games/?delimiter=%2F&list-type=2&prefix=ovh%2F' "$tmp/curl-args" &&
  grep -qF -- '--aws-sigv4 aws:amz:example:s3' "$tmp/curl-args"; then ok; else bad "how the storage is asked: $(cat "$tmp/curl-args")"; fi
if in_server stored '<ListBucketResult><IsTruncated>true</IsTruncated><Contents><Key>ovh/a</Key></Contents></ListBucketResult>' storage_list ovh/; then bad "a list that was cut off was read as all of it"; else ok; fi
passes "an empty storage is an answer" in_server stored "$(key_list)" storage_list ovh/
if grep -qw -- --globoff "$tmp/curl-args"; then ok; else bad "curl takes brackets in a file's name as a pattern"; fi
if in_server stored "<Error><Code>AccessDenied</Code></Error>" storage_list ovh/; then bad "the storage's error was read as a list"; else ok; fi
# What secrets says of the storage, also when the answers are kept
kept() { ask_backups <<<""; }
VERSIONS=Enabled passes "secrets, with the storage set already" in_server stored "$(key_list)" kept
if grep -q 'answers this key, and keeps old versions' "$tmp/out"; then ok; else bad "secrets of a storage that's fine: $(cat "$tmp/out")"; fi
for v in "" Suspended; do
  VERSIONS=$v passes "secrets, with a storage that keeps no old versions" in_server stored "$(key_list)" kept
  if grep -q "doesn't say it keeps old versions" "$tmp/out"; then ok; else bad "secrets of a storage without versions: $(cat "$tmp/out")"; fi
done
passes "secrets, with a storage that refuses" in_server stored - kept
if grep -q "refused that, or didn't answer" "$tmp/out"; then ok; else bad "secrets of a storage that refuses: $(cat "$tmp/out")"; fi
NO_STORAGE=1 passes "secrets, with no storage and none wanted" in_server stored - kept
if grep -q "warning" "$tmp/out"; then bad "secrets asked a storage nobody set: $(cat "$tmp/out")"; else ok; fi
left() { # left <what up says> <what> <key...>: up on a server of 2026-03-01, with those files in the storage
  local says=$1 what=$2
  shift 2
  refuses "$what" "$says" in_server stored "$(key_list "$@")" postgres_values ""
}
left "up --restore pg-20260201000000" "the newest earlier backup is named, not taken" "$old/backup.info" "$newer/backup.info" "$newer/data.tar.gz"
left "the newest in pg-20260101000000" "a server that never finished a backup isn't named" "$old/backup.info" ovh/pg-20260201000000/wals/0000/1.gz "$newer/data.tar.gz"
FAILED="$newer/backup.info" left "the newest in pg-20260101000000" "a backup that failed isn't named" "$old/backup.info" "$newer/backup.info"
left "left no finished backup" "earlier servers without a finished backup aren't passed over" ovh/pg-20260201000000/wals/0000/1.gz
passes "its own, a later and another environment's backups don't count" in_server stored \
  "$(key_list ovh/pg-20260301102030/base/1/backup.info ovh/pg-20270101000000/base/1/backup.info prod/pg-20260101000000/base/1/backup.info)" postgres_values ""
# A name in the storage that Barman wouldn't give: nothing is asked for it
if in_server stored "$(key_list 'ovh/pg-20260101000000/base/1?x=[1-9]&y/backup.info')" finished pg-20260101000000; then bad "a strange name was followed"; else ok; fi
values() { # values <the key list, or -> <--restore's value>: "<where to> <where from>"
  in_server stored "$1" postgres_values "$2" || return 1
  jq -r '"\(.backup.serverName) \(.restore.serverName)"' "$tmp/out"
}
two="$(key_list "$old/backup.info" "$newer/backup.info")"
if [ "$(values "$two" pg-20260201000000)" = "pg-20260301102030 pg-20260201000000" ]; then ok; else bad "a new server's database: $(cat "$tmp/out")"; fi
if jq -e '.backup == {destinationPath: "s3://games/ovh", serverName: "pg-20260301102030", endpointURL: "https://s3.example.test.com", secretName: "backup-storage"}' "$tmp/out" >/dev/null; then ok; else bad "the backup's settings: $(cat "$tmp/out")"; fi
if [ "$(yq -o json -I 0 '[.backup, .restore] | map(keys | sort)' deploy/test/values-postgres-ovh.yaml)" = "$(jq -c '[.backup, .restore] | map(keys)' "$tmp/out")" ]; then ok; else bad "deploy/test/values-postgres-ovh.yaml isn't what up writes: $(cat "$tmp/out")"; fi
if [ "$(values "$(key_list)" "")" = "pg-20260301102030 null" ]; then ok; else bad "the first server's database: $(cat "$tmp/out")"; fi
if [ "$(values "$two" none)" = "pg-20260301102030 null" ] && [ "$(values "$two" pg-20260101000000)" = "pg-20260301102030 pg-20260101000000" ]; then ok; else bad "--restore: $(cat "$tmp/out")"; fi
refuses "a new server whose storage doesn't answer" "couldn't read the backup storage" in_server stored - postgres_values ""
refuses "--restore from a storage that doesn't answer" "couldn't read the backup storage" in_server stored - postgres_values pg-20260101000000
refuses "--restore of a folder that isn't there" "holds no finished backup in ovh/pg-20250101000000" in_server stored "$two" postgres_values pg-20250101000000
FAILED="$old/backup.info" refuses "--restore of a backup that failed" "holds no finished backup" in_server stored "$two" postgres_values pg-20260101000000
NO_STORAGE=1 refuses "--restore without the storage's key" "needs the backup storage" in_server stored "$two" postgres_values pg-20260101000000
if [ "$(NO_STORAGE=1 in_server stored - postgres_values none && cat "$tmp/out")" = '{}' ]; then ok; else bad "an empty start without a storage: $(cat "$tmp/out")"; fi
export DATABASE=1
if [ "$(values - "")" = "pg-20260301102030 null" ]; then ok; else bad "a database that's there: $(cat "$tmp/out")"; fi
if [ "$(T_VALUES='{"restore":{"serverName":"pg-20260101000000"}}' values "$two" "")" = "pg-20260301102030 pg-20260101000000" ]; then ok; else bad "a restored database's settings changed: $(cat "$tmp/out")"; fi
DATABASE=lost refuses "a read of the database that fails" "couldn't ask the cluster" in_server stored "$two" postgres_values ""
export DATABASE=
if [ "$(NO_CRD=1 DATABASE=lost values "$two" none)" = "pg-20260301102030 null" ]; then ok; else bad "a cluster without the operator: $(cat "$tmp/out")"; fi
for v in "" '{}'; do
  T_VALUES=$v NO_STORAGE=1 passes "no backup storage" in_server stored - postgres_values ""
  if [ "$(cat "$tmp/out")" = '{}' ]; then ok; else bad "no backup storage: $(cat "$tmp/out")"; fi
done
# A storage that was set, and whose Secret is gone: the backups don't end without a word
for ask in "" none; do
  T_VALUES='{"backup":{"serverName":"pg-20260301102030"},"restore":null}' NO_STORAGE=1 refuses "a backup storage whose Secret is gone" "is gone: run secrets" in_server stored - postgres_values "$ask"
done
T_VALUES=lost NO_STORAGE=1 refuses "the last up's settings can't be read" "couldn't read the database's settings" in_server stored - postgres_values ""

# A database whose restore failed makes room for another, but only once Argo CD has that one's settings, and only if it
# still never ran
anew() { # anew <the settings Argo CD has> <the database's primary>
  t_has=$1 t_primary=$2
  kc() {
    case "$*" in
      *"get application postgres"*) jq -n --arg v "$t_has" '{spec: {sources: [{helm: {values: $v}}]}}' ;;
      *"get clusters.postgresql.cnpg.io"*) [ "$t_primary" != lost ] || return 1; jq -n --arg p "$t_primary" '{status: {currentPrimary: $p}}' ;;
      *) echo "kc $*" ;;
    esac
  }
  sleep() { SECONDS=$((SECONDS + 100)); }
  start_anew '{"new":1}'
}
passes "a failed restore makes room" in_server anew '{"new":1}' ""
if [ "$(cat "$tmp/out")" = "kc -n rarebit delete clusters.postgresql.cnpg.io rarebit-pg --timeout=3m" ]; then ok; else bad "a failed restore: $(cat "$tmp/out")"; fi
refuses "a failed restore, before Argo CD knows the new settings" "didn't take the database's new settings" in_server anew '{"old":1}' ""
refuses "a failed restore that worked after all" "has started meanwhile" in_server anew '{"new":1}' rarebit-pg-1
refuses "a failed restore when the cluster doesn't answer" "couldn't ask whether the database ever ran" in_server anew '{"new":1}' lost

# A migration that gave up is made again; one that's running, or done after a failed try, stays
jobs_are() { # jobs_are <the Jobs, as JSON>
  t_json=$1
  kc() { case "$*" in *"get jobs"*) [ -n "$t_json" ] && printf '%s' "$t_json" ;; *) echo "kc $*" ;; esac; }
  failed_jobs_again
}
passes "Jobs that gave up" in_server jobs_are '{"items":[{"metadata":{"name":"gave-up"},"status":{"failed":1,"conditions":[{"type":"FailureTarget","status":"True"},{"type":"Failed","status":"True"}]}},
  {"metadata":{"name":"runs"},"status":{"failed":3,"active":1}},{"metadata":{"name":"done"},"status":{"failed":1,"conditions":[{"type":"Failed","status":"False"},{"type":"Complete","status":"True"}]}}]}'
if [ "$(cat "$tmp/out")" = "kc -n rarebit delete jobs.batch gave-up" ]; then ok; else bad "Jobs that gave up: $(cat "$tmp/out")"; fi
passes "no Jobs at all" in_server jobs_are '{"items":[]}'
if [ ! -s "$tmp/out" ]; then ok; else bad "no Jobs at all: $(cat "$tmp/out")"; fi
refuses "Jobs, when the cluster doesn't answer" "couldn't ask whether a Job had failed" in_server jobs_are ""

# What status says of the archive
archive_is() { # archive_is <the Cluster's spec and status, as JSON>
  t_json=$1
  kc() { printf '%s' "$t_json"; }
  archiving
}
arch() { in_server archive_is "$1" && cat "$tmp/out"; }
store='"spec":{"backup":{"barmanObjectStore":{}}}'
if [ "$(arch '{"spec":{}}')" = "no backup storage is set: the database is on this server only" ] && [ "$(arch "{$store}")" = "changes: none archived yet" ] &&
  [ "$(arch "{$store,\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"False\"},{\"type\":\"ContinuousArchiving\",\"status\":\"True\"}]}}")" = "changes: archived all the time" ] &&
  [ "$(arch "{$store,\"status\":{\"conditions\":[{\"type\":\"ContinuousArchiving\",\"status\":\"False\",\"message\":\"exit status 4\"}]}}")" = "changes: NOT ARCHIVED: exit status 4" ]; then ok; else bad "what status says of the archive: $(cat "$tmp/out")"; fi

# The last backup: its age, and one that never started
backups_are() {
  t_json=$1
  kc() { printf '%s' "$t_json"; }
  last_backup
}
b() { jq -nc --arg n "$1" --arg p "$2" --argjson h "$3" --arg s "${4:-pg-1}" '{metadata: {name: $n}, status: {phase: $p, serverName: $s, destinationPath: "s3://b/ovh", endpointURL: "https://s3.a.b"} + (if $h < 0 then {} else {stoppedAt: (now - $h * 3600 | todate)} end)}'; }
bs() { jq -sc '{items: .}' <<<"$*"; }
if in_server backups_are "$(bs "$(b new completed 5)" "$(b old completed 29)" "$(b bad failed 1)")" && [ "$(cat "$tmp/out")" = "new, in pg-1, 5 h ago" ]; then ok; else bad "the last backup: $(cat "$tmp/out")"; fi
if in_server backups_are "$(bs "$(b old completed 27)" "$(b stuck walArchivingFailing -1)")" && grep -q '^old, .*27 h ago: TOO OLD' "$tmp/out" && grep -q '^STUCK: stuck never started' "$tmp/out"; then ok; else bad "an old backup and a stuck one: $(cat "$tmp/out")"; fi
if in_server backups_are '{"items":[]}' && [ "$(cat "$tmp/out")" = "none finished" ]; then ok; else bad "no backup: $(cat "$tmp/out")"; fi
has_backup() { # has_backup <the Backups>: for a database that writes to pg-1
  t_json=$1
  kc() { case "$*" in *rarebit-pg*) echo '{"spec":{"backup":{"barmanObjectStore":{"serverName":"pg-1","destinationPath":"s3://b/ovh","endpointURL":"https://s3.a.b"}}}}' ;; *) printf '%s' "$t_json" ;; esac; }
  backed_up
}
if in_server has_backup "$(bs "$(b x failed 1)" "$(b new completed 5)")"; then ok; else bad "a finished backup isn't seen"; fi
if in_server has_backup "$(bs "$(b new completed 5 pg-0)" "$(b x failed 1)")"; then bad "another server's or a failed backup counts"; else ok; fi
starting() { # starting <what archiving says>
  t_says=$1
  archiving() { echo "$t_says"; }
  backed_up() { [ -n "${HAS-}" ]; }
  backup_now() { echo "backed up"; }
  sleep() { SECONDS=$((SECONDS + 100)); }
  first_backup
}
passes "up makes the first backup" in_server starting "changes: archived all the time"
if [ "$(cat "$tmp/out")" = "backed up" ]; then ok; else bad "the first backup: $(cat "$tmp/out")"; fi
HAS=1 passes "up with a backup there" in_server starting "changes: archived all the time"
if [ "$(cat "$tmp/out")" = "  there is one" ]; then ok; else bad "a second backup: $(cat "$tmp/out")"; fi
refuses "up when the changes don't reach the storage" "don't reach the backup storage: changes: NOT ARCHIVED: 403" in_server starting "changes: NOT ARCHIVED: 403"

# A backup on a server that's gone: the wait says so, instead of blaming the backup
waiting() {
  kc() { case "$*" in *"apply -f -"*) cat >/dev/null ;; *"get backups"*"-o jsonpath"*) return 1 ;; *) echo '{"items":[]}' ;; esac; }
  sleep() { SECONDS=$((SECONDS + 100)); }
  backup_now
}
refuses "a backup whose server is gone" "lost the connection" in_server waiting

# The restored rows: the same, or between what the database had before the backup and after the restore
same() { in_server same_rows "$1" "$2" "$3" && cat "$tmp/out"; }
if [ -z "$(same $'a.x 5\na.y 0' $'a.x 5\na.y 0' $'a.x 5\na.y 0')" ] && [ -z "$(same 'a.x 5' 'a.x 6' 'a.x 9')" ]; then ok; else bad "the same rows: $(cat "$tmp/out")"; fi
if [ "$(same 'a.x 5' 'a.x 4' 'a.x 5')" = "a.x: 4 rows, not 5" ]; then ok; else bad "a row lost: $(cat "$tmp/out")"; fi
if [ "$(same 'a.x 5' 'a.x 9' 'a.x 7')" = "a.x: 9 rows, not 5" ]; then ok; else bad "rows from nowhere: $(cat "$tmp/out")"; fi
if [ "$(same $'a.x 5\na.y 1' 'a.x 5' $'a.x 5\na.y 1')" = "a.y: missing" ]; then ok; else bad "a table lost: $(cat "$tmp/out")"; fi
if [ "$(same '' '' '')" = "no rows at all: nothing was compared" ] && [ "$(same 'a.x 0' 'a.x 0' 'a.x 0')" = "no rows at all: nothing was compared" ]; then ok; else bad "nothing to compare: $(cat "$tmp/out")"; fi

# restore-test, with the database in a stub: what it creates, that a difference is an error, and that it cleans up
restoring() {
  connect() { :; }
  use_cluster() { :; }
  has_database() { true; }
  backup_now() { echo "backed up"; }
  disconnect() { :; }
  rows() { if [ "$1" = restore-test ]; then echo "public.words ${RESTORED:-7}"; else echo "public.words 7"; fi; }
  kc() {
    case "$*" in
      *"get secret backup-storage -o json"*) echo '{"apiVersion":"v1","kind":"Secret","type":"Opaque","data":{"bucket":"Yg=="},"metadata":{"name":"backup-storage","namespace":"rarebit","uid":"1"}}' ;;
      *"get clusters.postgresql.cnpg.io rarebit-pg -o json"*) echo '{"apiVersion":"postgresql.cnpg.io/v1","kind":"Cluster","metadata":{"name":"rarebit-pg"},"spec":{"imageName":"pg@sha256:1","storage":{"size":"2Gi"},"managed":{},"backup":{"barmanObjectStore":{"serverName":"pg-1","data":{}}}}}' ;;
      *"create -f -"*) { echo ---; cat; } >>"$tmp/created" ;;
      *) echo "kc $*" ;;
    esac
  }
  trap on_exit EXIT
  restore_test
}
: >"$tmp/created"
passes "restore-test" in_server restoring
if grep -q '  the same: 1 tables, 7 rows' "$tmp/out" && [ "$(grep -c '^kc delete namespace restore-test' "$tmp/out")" = 2 ]; then ok; else bad "restore-test: $(tail -n 4 "$tmp/out")"; fi
fence="$(yq ea -o=json -I=0 '[.]' "$tmp/created")"
if [ "$(jq -r '[.[].kind] | join(" ")' <<<"$fence")" = "Namespace NetworkPolicy NetworkPolicy NetworkPolicy Secret Cluster" ] &&
  jq -e '[.[] | select(.kind == "NetworkPolicy")] | all(.[]; .metadata.namespace == "restore-test" and .spec.podSelector == {}) and
    ([.[].spec.policyTypes[]] | unique) == ["Egress", "Ingress"] and
    ([.[].spec.ingress // [] | .[]] | length == 1 and .[0].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "cnpg-system" and .[0].ports == [{protocol: "TCP", port: 8000}])' <<<"$fence" >/dev/null; then ok; else bad "restore-test's fence: $(jq -c '[.[] | [.kind, .metadata.name, .spec.ingress]]' <<<"$fence")"; fi
if jq -e '.[-1] | .metadata == {name: "restored", namespace: "restore-test"} and (.spec | has("backup") or has("managed") | not) and
  .spec.externalClusters[0].barmanObjectStore == {serverName: "pg-1", wal: {maxParallel: 4}}' <<<"$fence" >/dev/null; then ok; else bad "the throwaway database: $(jq -c '.[-1]' <<<"$fence")"; fi
RESTORED=6 refuses "restore-test: a row is missing" "isn't the same: public.words: 6 rows, not 7" in_server restoring
if [ "$(grep -c '^kc delete namespace restore-test' "$tmp/out")" = 2 ]; then ok; else bad "a failed restore-test leaves its database: $(tail -n 4 "$tmp/out")"; fi

# Argo CD's applications, as "name sync health branch compared-at": waited for until each is done, on this branch, since then
waits() { # waits <lines of applications> <application...>: wait_synced, with that answer at every look; - no answer
  t_apps=$1
  shift
  sleep() { SECONDS=$((SECONDS + 400)); }
  kc() {
    [ "$t_apps" != - ] || return 1
    awk -v repo="$(yq 'select(.kind == "Application") | .spec.source.repoURL' deploy/argocd/root.yaml)" 'BEGIN {printf "{\"items\":["} NF {
      printf "%s{\"metadata\":{\"name\":\"%s\"},\"spec\":{\"sources\":[{\"repoURL\":\"https://charts.example.com\",\"targetRevision\":\"1.2.3\"},{\"repoURL\":\"%s\",\"targetRevision\":\"%s\"}]},\"status\":{\"reconciledAt\":\"%s\",\"sync\":{\"status\":\"%s\"},\"health\":{\"status\":\"%s\"}}}", (n++ ? "," : ""), $1, repo, $4, $5, $2, $3
    } END {printf "]}"}' <<<"$t_apps"
  }
  wait_synced 25 2026-01-02T03:04:05Z "$@"
}
now=2026-01-02T03:05:00Z
passes "every application is done" in_server waits "root Synced Healthy main $now"$'\n'"web Synced Healthy main $now"$'\n'"game OutOfSync Missing main $now" root web
refuses "one isn't healthy" "web=Synced/Progressing" in_server waits "root Synced Healthy main $now"$'\n'"web Synced Progressing main $now" root web
refuses "one isn't there" "web=not created yet" in_server waits "root Synced Healthy main $now" root web
refuses "done, but before this run" "web=not compared with git yet" in_server waits "web Synced Healthy main 2026-01-02T03:04:00Z" web
refuses "done, on another branch" "web=still on another branch" in_server waits "web Synced Healthy feat/x $now" web
refuses "the connection is lost" "lost the connection" in_server waits - web
if grep -q 'not Synced' "$tmp/out"; then bad "a lost connection is blamed on the applications"; else ok; fi

# install runs the folder as root on the server: from an up-to-date, unchanged checkout only
install_from() {
  stub_git
  trust_server() { :; }
  connect() { :; }
  tar() { echo "sent"; }
  on_server() { cat; }
  write_kubeconfig() { cat; }
  use_cluster() { :; }
  check_ports() { :; }
  install
}
passes "install from the branch's latest commit" in_server install_from
if grep -qx sent "$tmp/out"; then ok; else bad "install sent nothing"; fi
HEAD_IS=2222 refuses "install from a checkout that's behind" "git pull" in_server install_from
CHANGES=" M platform/server/node.sh" refuses "install from a checkout with changes" "aren't on origin/main" in_server install_from
if grep -qx sent "$tmp/out"; then bad "install sent a changed checkout"; else ok; fi
passes "up --no-domain-check leaves the domain and the page alone" in_server up_with --no-domain-check
if grep -qE 'domain checked|page checked' "$tmp/out"; then bad "up --no-domain-check checked them"; else ok; fi

# --- node.sh, on the server ------------------------------------------------------------------------------------------
passes "k3s: the same version" in_node version_step v1.37.3+k3s1 v1.37.3+k3s1
passes "k3s: a patch up" in_node version_step v1.37.3+k3s1 v1.37.4+k3s1
passes "k3s: a minor up" in_node version_step v1.37.3+k3s1 v1.38.0+k3s1
refuses "k3s: two minors up" "skips a minor version" in_node version_step v1.36.9+k3s1 v1.38.0+k3s1
refuses "k3s: a patch back" "going back isn't supported" in_node version_step v1.37.4+k3s1 v1.37.3+k3s1
refuses "k3s: a version it can't read" "can't read" in_node version_step unknown v1.37.3+k3s1
printf 'the binary' >"$tmp/release"
sum="$(sha256sum "$tmp/release" | cut -d' ' -f1)"
download() { # download <what arrives> <the pinned checksum>
  t_file=$1
  curl() {
    echo "curl" >>"$tmp/curls"
    while [ "$1" != -o ]; do shift; done
    cp "$t_file" "$2"
  }
  : >"$tmp/curls"
  fetch https://example.com/k3s "$tmp/bin/k3s" "$2" 755
}
passes "fetch installs a file with the pinned checksum" in_node download "$tmp/release" "$sum"
if [ "$(cat "$tmp/bin/k3s" 2>/dev/null)" = "the binary" ] && [ "$(stat -c %a "$tmp/bin/k3s")" = 755 ]; then ok; else bad "fetch didn't install the file"; fi
passes "fetch leaves a file that's right" in_node download "$tmp/release" "$sum"
if [ -s "$tmp/curls" ]; then bad "fetch downloaded a file that was right"; else ok; fi
printf 'another binary' >"$tmp/tampered"
printf 'v0' >"$tmp/bin/k3s"
refuses "fetch: a download with another checksum" "doesn't have the pinned checksum" in_node download "$tmp/tampered" "$sum"
if [ "$(cat "$tmp/bin/k3s")" = v0 ] && [ -z "$(find "$tmp/bin" -name '*.part.*')" ]; then ok; else bad "a refused download was left behind"; fi
firewall_is() { # firewall_is <ufw's first status line>
  t_status=$1
  : >"$tmp/ufw"
  ufw() {
    if [ "$1" = status ]; then printf '%s\n' "$t_status" "To Action From"; else echo "$*" >>"$tmp/ufw"; fi
  }
  host_firewall
}
passes "ufw on: the rules are added" in_node firewall_is "Status: active"
if [ "$(paste -sd, "$tmp/ufw")" = "allow 80/tcp,allow 443/tcp,allow from 10.42.0.0/16,allow from 10.43.0.0/16" ]; then ok; else bad "ufw's rules: $(paste -sd, "$tmp/ufw")"; fi
refuses "ufw off" "ufw is off" in_node firewall_is "Status: inactive"
if [ -s "$tmp/ufw" ]; then bad "rules were added to a ufw that's off"; else ok; fi
# k3s's files and its start, in a folder of the test's own, with a k3s that is a script. NRESTARTS: how often systemd has
# started it again, a word per question; STOPPED=1: it isn't running; DOWN=1: its kubelet doesn't answer.
fake_k3s() {
  printf '#!/usr/bin/env bash\ncase "$*" in\n  --version) echo "k3s version %s (0)" ;;\n  "kubectl get --raw "*) [ -z "$DOWN" ] && printf ok ;;\n  "secrets-encrypt status") echo "Encryption Status: Enabled" ;;\nesac\n' "$1"
}
mkdir -p "$tmp/node/var/lib/rancher/k3s/server/db"
on_node() { # on_node <k3s version> <function...>: those functions, on that folder
  root="$tmp/node" k3s_version=$1
  shift
  fake_k3s "$k3s_version" >"$tmp/release-k3s"
  echo images >"$tmp/release-images"
  k3s_sha256="$(sha256sum "$tmp/release-k3s" | cut -d' ' -f1)" images_sha256="$(sha256sum "$tmp/release-images" | cut -d' ' -f1)"
  curl() {
    while [ "$1" != -o ]; do shift; done
    case "$3" in *images*) cp "$tmp/release-images" "$2" ;; *) cp "$tmp/release-k3s" "$2" ;; esac
  }
  install() { mkdir -p "$(dirname "${@: -1}")" && cp "${@: -2:1}" "${@: -1}"; }
  sysctl() { :; }
  sleep() { SECONDS=$((SECONDS + 100)); }
  timeout() { shift && "$@"; }
  read -ra t_restarts <<<"${NRESTARTS:-0 0}"
  printf '%s\n' "${t_restarts[@]}" >"$tmp/nrestarts"
  : >"$tmp/systemctl"
  systemctl() {
    echo "$*" >>"$tmp/systemctl"
    case "$1" in
      is-active) [ -z "${STOPPED:-}" ] ;;
      show) head -n 1 "$tmp/nrestarts" && sed -i 1d "$tmp/nrestarts" ;;
    esac
  }
  local step
  for step in "$@"; do "$step"; done
}
restarted() { grep -qx 'restart k3s.service' "$tmp/systemctl"; }
old=v1.37.3+k3s1 new=v1.38.0+k3s1
passes "k3s on a new server" in_node on_node "$old" k3s_files k3s_runs
if restarted && [ ! -e "$tmp/node/etc/rarebit/k3s-restart-due" ] && [ ! -e "$tmp/node/var/lib/rancher/k3s/before-upgrade" ] &&
  [ -x "$tmp/node/usr/local/bin/k3s" ] && cmp -s "$here/server/k3s-config.yaml" "$tmp/node/etc/rancher/k3s/config.yaml"; then ok; else bad "k3s on a new server: $(paste -sd, "$tmp/systemctl")"; fi
passes "k3s, with nothing to change" in_node on_node "$old" k3s_files k3s_runs
if restarted; then bad "k3s was restarted with nothing to change"; else ok; fi
STOPPED=1 passes "k3s, stopped" in_node on_node "$old" k3s_files k3s_runs
if grep -qx 'start k3s.service' "$tmp/systemctl"; then ok; else bad "a stopped k3s wasn't started"; fi
# A run cut between a file and the restart, and then, worse, at the line that says the file was written
echo "# old" >>"$tmp/node/etc/rancher/k3s/config.yaml"
passes "a run cut before the restart" in_node on_node "$old" k3s_files
passes "the run after it" in_node on_node "$old" k3s_files k3s_runs
if restarted; then ok; else bad "a run cut before the restart loses it"; fi
echo "# old" >>"$tmp/node/etc/rancher/k3s/config.yaml"
cut_run() {
  say() { exit 141; } # what a closed pipe does
  on_node "$old" k3s_files
}
if in_node cut_run; then bad "the cut run wasn't cut"; else ok; fi
passes "the run after a cut in the middle" in_node on_node "$old" k3s_files k3s_runs
if restarted; then ok; else bad "a run cut in the middle loses the restart"; fi
NRESTARTS="0 2" refuses "a k3s that starts and stops again" "starts and stops again" in_node on_node "$new" k3s_files k3s_runs
if [ -e "$tmp/node/etc/rarebit/k3s-restart-due" ]; then ok; else bad "a failed start is forgotten"; fi
if [ "$(cat "$tmp/node/var/lib/rancher/k3s/before-upgrade/version")" = "$old" ] && [ -d "$tmp/node/var/lib/rancher/k3s/before-upgrade/server" ] &&
  [ "$("$tmp/node/var/lib/rancher/k3s/before-upgrade/k3s" --version)" = "k3s version $old (0)" ]; then ok; else bad "an upgrade keeps no way back"; fi
if [ "$(grep -nE '^(stop|restart) k3s' "$tmp/systemctl" | cut -d: -f2 | paste -sd,)" = "stop k3s.service,restart k3s.service" ]; then ok; else bad "an upgrade's order: $(paste -sd, "$tmp/systemctl")"; fi
export DOWN=1
refuses "a kubelet that doesn't answer" "isn't Ready" in_node on_node "$new" k3s_files k3s_runs
export DOWN=
passes "the upgrade, run again" in_node on_node "$new" k3s_files k3s_runs
if [ "$(cat "$tmp/node/var/lib/rancher/k3s/before-upgrade/version")" = "$old" ] && [ ! -e "$tmp/node/etc/rarebit/k3s-restart-due" ]; then ok; else bad "the upgrade, run again, lost the way back"; fi
# The pinned files: a checksum is 64 hex digits, and the port rules are what ADR 0187 says
if grep -qE '^k3s_sha256=[0-9a-f]{64}$' "$here/server/node.sh" && grep -qE '^images_sha256=[0-9a-f]{64}$' "$here/server/node.sh"; then ok; else bad "node.sh pins both downloads by sha256"; fi

echo "server tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
