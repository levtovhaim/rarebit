#!/usr/bin/env bash
# The game's server: one rented machine that runs k3s, with Argo CD deploying deploy/envs/ovh from git (ADR 0187,
# docs/runbooks/server.md).
#
#   bash platform/server.sh install                 the fence, ufw's rules and k3s, or an upgrade of k3s (about 5 min)
#   bash platform/server.sh secrets                 asks for what only a person has: the alerts' addresses, the backups' key
#   bash platform/server.sh up [--only app,app...]  Argo CD, the cluster's settings and the root; then Argo CD deploys
#                                                   everything from git. --only waits for those applications only
#   bash platform/server.sh backup                  a backup of the database now, besides the one each night
#   bash platform/server.sh restore-test            that backup into a throwaway database, and the rows compared
#   bash platform/server.sh status                  what runs, what doesn't, memory, disk, certificate (read-only)
#
# All but status change the server, so a person runs them or approves them (CLAUDE.md rule 2): in WSL, from
# the repo root. The server's address, user and key are in .mise.local.toml, which git ignores:
#
#   [env]
#   RAREBIT_SERVER_IP = "<its IPv4 address>"
#   RAREBIT_SERVER_USER = "<a user with sudo>"
#   RAREBIT_SERVER_KEY = "<the path of the SSH key, inside WSL>"
#
# The Kubernetes API isn't open to the internet: this script reaches it through SSH, with a kubeconfig file of its own
# outside the repo, and never with the one kubectl uses by default. Every command can run again.
set -euo pipefail
shopt -s inherit_errexit

env_name=ovh
ctx=rarebit-server
domain=tiktakot.app
registry=ghcr.io/levtovhaim
revision="${RAREBIT_SERVER_REVISION:-main}" # the branch this server runs
local_port=16443 # this machine's end of the tunnel to the API server
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/rarebit"
kubeconfig="$config_dir/server.kubeconfig"
argocd_chart=deploy/argocd/chart.yaml
# Ports that must not answer from the internet: the API server, the kubelet, kube-proxy's health, k3s's own API port,
# etcd, Kubernetes' usual NodePorts, some of this server's own NodePort range (80-443), and what the add-ons serve
# inside the cluster
closed_ports=(6443 6444 10250 10256 2379 30080 30443 81 111 442 8080 9090 9100)

die() {
  printf 'server: %s\n' "$*" >&2
  exit 2
}
usage() { die "usage: bash platform/server.sh install | secrets | up [--only app,app...] [--restore pg-<14 digits>|none] | backup | restore-test | status"; }
warn() { printf '  warning: %s\n' "$*" >&2; }
current="start"
step() {
  current="$*"
  printf '\n== %s  [%dm%02ds]\n' "$*" $((SECONDS / 60)) $((SECONDS % 60))
}

kc() { kubectl --kubeconfig "$kubeconfig" --context "$ctx" "$@"; }
hm() { helm --kubeconfig "$kubeconfig" --kube-context "$ctx" "$@"; }

# --- This machine ---------------------------------------------------------------------------------------
preflight() {
  local tool mode
  # bash -x would print every password and key on the terminal, and into any log of it
  [[ $- != *x* ]] || die "not with bash -x: it would print the secrets"
  for tool in ssh tar kubectl helm yq jq git curl openssl base64 python3; do
    command -v "$tool" >/dev/null || die "$tool isn't on PATH: run this in WSL from the repo root, after mise install"
  done
  [ -f deploy/argocd/root.yaml ] || die "run this from the repo root"
  : "${RAREBIT_SERVER_IP:?server: set RAREBIT_SERVER_IP in .mise.local.toml (docs/runbooks/server.md)}"
  : "${RAREBIT_SERVER_USER:?server: set RAREBIT_SERVER_USER in .mise.local.toml (docs/runbooks/server.md)}"
  : "${RAREBIT_SERVER_KEY:?server: set RAREBIT_SERVER_KEY in .mise.local.toml (docs/runbooks/server.md)}"
  # They end up on ssh's command line: nothing that could read as an option or a second word
  is_ipv4 "$RAREBIT_SERVER_IP" || die "RAREBIT_SERVER_IP isn't an IPv4 address"
  [[ $RAREBIT_SERVER_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "RAREBIT_SERVER_USER isn't a user name"
  [[ $RAREBIT_SERVER_KEY == /* ]] || die "RAREBIT_SERVER_KEY isn't a full path (~ isn't expanded there)"
  [ -f "$RAREBIT_SERVER_KEY" ] || die "RAREBIT_SERVER_KEY: there's no such file"
  mode="$(stat -Lc %a "$RAREBIT_SERVER_KEY")"
  [[ $mode =~ ^[4-7]00$ ]] || die "the SSH key can be read by others (mode $mode), so ssh refuses it. A key on a Windows drive (/mnt/c) always looks like that: copy it into WSL with
  install -D -m 600 <the key> ~/.ssh/<its name>
and point RAREBIT_SERVER_KEY there"
  # Its kubeconfig is an administrator's credential: never inside a git checkout
  mkdir -p "$config_dir"
  chmod 700 "$config_dir"
  ! git -C "$config_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$config_dir is inside a git checkout: unset XDG_CONFIG_HOME"
}

is_ipv4() {
  local part parts
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -ra parts <<<"$1"
  for part in "${parts[@]}"; do [ "$((10#$part))" -le 255 ] || return 1; done
}

# --- The connection -------------------------------------------------------------------------------------
# One SSH connection for the whole run, closed at its end. Only a server whose own key is in this script's file gets
# one: install asks a person to compare the key once, before the first login, and ssh refuses any other after that.
known_hosts="$config_dir/server.known_hosts"
has_terminal() { [ -t 0 ]; }
trust_server() {
  local new="$known_hosts.new" reply=""
  [ ! -s "$known_hosts" ] || return 0
  has_terminal || die "this machine doesn't know the server's own key yet: run install in a terminal, which asks about it"
  if ! ssh-keyscan -T 15 -t ed25519 "$RAREBIT_SERVER_IP" >"$new" 2>/dev/null || [ ! -s "$new" ]; then
    rm -f "$new"
    die "the server doesn't answer on port 22 (docs/runbooks/server.md, lost access)"
  fi
  printf '  The server shows this key:\n    %s\n  On its console, sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub must print the same one.\n  The same? Type yes: ' \
    "$(ssh-keygen -lf "$new" | awk '{print $2}')" >&2
  read -r reply || true
  if [ "$reply" != yes ]; then
    rm -f "$new"
    die "not confirmed: nothing was sent to the server"
  fi
  mv -f "$new" "$known_hosts"
}
work=""
connect() {
  [ -s "$known_hosts" ] || die "this machine doesn't know the server's own key yet: run bash platform/server.sh install first"
  work="$(mktemp -d)"
  ssh_options -o ControlMaster=yes -o ControlPersist=no -o ExitOnForwardFailure=yes
  ssh "${ssh_opts[@]}" -f -N -L "127.0.0.1:$local_port:127.0.0.1:6443" "$RAREBIT_SERVER_USER@$RAREBIT_SERVER_IP" ||
    die "couldn't log in to the server, or port $local_port is taken here (docs/runbooks/server.md, lost access)"
  ssh_options
}
ssh_opts=()
ssh_options() {
  # -F none: nothing from ~/.ssh/config, such as a forwarded agent
  ssh_opts=(-F none -i "$RAREBIT_SERVER_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15
    -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile="$known_hosts" -o GlobalKnownHostsFile=/dev/null -o ControlPath="$work/ssh" "$@")
}
# on_server <command line>: runs it there, over the open connection. Its input is this command's.
# shellcheck disable=SC2029 # the line is the caller's, written for the server
on_server() { ssh "${ssh_opts[@]}" "$RAREBIT_SERVER_USER@$RAREBIT_SERVER_IP" "$@"; }

disconnect() {
  [ -n "$work" ] || return 0
  [ ! -S "$work/ssh" ] || ssh -F none -o ControlPath="$work/ssh" -O exit "$RAREBIT_SERVER_USER@$RAREBIT_SERVER_IP" 2>/dev/null || true
  rm -rf "$work"
}
dropping=0 # 1 while restore-test's namespace is there
on_exit() {
  local rc=$?
  trap '' INT TERM # a second Ctrl-C would leave the tunnel and the throwaway database behind
  [ "$dropping" = 0 ] || drop_restore_test || warn "the namespace restore-test is still there: run restore-test again, which deletes it first"
  disconnect
  [ "$rc" = 0 ] || [ "$current" = start ] || printf '\nserver: %s stopped at: %s [%dm%02ds]. Fix the cause, then run the same command again.\n' \
    "${cmd:-}" "$current" $((SECONDS / 60)) $((SECONDS % 60)) >&2
}

# write_kubeconfig: reads k3s's own kubeconfig on stdin and writes this script's, which names the tunnel's end and
# one context. Its credential goes from the server to the file and nowhere else.
write_kubeconfig() {
  local new="$kubeconfig.new"
  (
    umask 077
    CTX="$ctx" SERVER="https://127.0.0.1:$local_port" yq '.clusters[0].cluster.server = strenv(SERVER) |
      .clusters[0].name = strenv(CTX) | .users[0].name = strenv(CTX) | .contexts[0].name = strenv(CTX) |
      .contexts[0].context.cluster = strenv(CTX) | .contexts[0].context.user = strenv(CTX) | .current-context = strenv(CTX)' >"$new"
  )
  is_ours "$new" || { rm -f "$new"; die "the server's kubeconfig doesn't look like k3s's: nothing was written"; }
  mv -f "$new" "$kubeconfig"
}
# is_ours <kubeconfig>: one cluster, one user and one context, this script's, through this script's tunnel, and nothing
# in them but certificates and keys: a kubeconfig can also name a command to run or a file of this machine's to send
# (exec, tokenFile, proxy-url), and this one comes from the server.
is_ours() {
  CTX="$ctx" SERVER="https://127.0.0.1:$local_port" yq -e '(.clusters | length) == 1 and (.contexts | length) == 1 and (.users | length) == 1 and
    .contexts[0].name == strenv(CTX) and .current-context == strenv(CTX) and .clusters[0].cluster.server == strenv(SERVER) and
    (.clusters[0].cluster | keys | sort | join(",")) == "certificate-authority-data,server" and
    (.users[0].user | keys | sort | join(",")) == "client-certificate-data,client-key-data"' "$1" >/dev/null 2>&1
}

# use_cluster: from here on kc and hm work, and only on the server's cluster. The kubeconfig pins the cluster's own CA,
# so another API server on that port (kind's, another machine's) fails the TLS check instead of taking a change.
use_cluster() {
  [ -f "$kubeconfig" ] || die "no kubeconfig yet: run bash platform/server.sh install first"
  [ "$(stat -c %a "$kubeconfig")" = 600 ] || die "$kubeconfig can be read by others: chmod 600 it"
  is_ours "$kubeconfig" || die "$kubeconfig isn't the one install wrote: run bash platform/server.sh install again"
  [ "$(kc get node rarebit -o name 2>/dev/null)" = node/rarebit ] ||
    die "the server's Kubernetes API doesn't answer (docs/runbooks/server.md). If the server was reinstalled, run install first"
}

# --- install --------------------------------------------------------------------------------------------
# answers <port>: something accepts a TCP connection there, from here
# shellcheck disable=SC2016 # the inner bash's own $1 and $2
answers() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$RAREBIT_SERVER_IP" "$1" 2>/dev/null; }

check_ports() {
  local port open="" pids=() i
  answers 22 || die "port 22 doesn't answer from here, so this check proves nothing about the others"
  for port in "${closed_ports[@]}"; do
    answers "$port" &
    pids+=("$!")
  done
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then open+=" ${closed_ports[$i]}"; fi
  done
  [ -z "$open" ] || die "open to the internet, and must not be:$open (docs/runbooks/server.md, the fence)"
  echo "  closed from here, over IPv4: ${closed_ports[*]}"
}

# at_origin <branch>: this checkout is that branch as GitHub has it. install runs platform/server/ as root on the server,
# and up installs Argo CD from here and everything else from GitHub: neither may be an old, changed or unpushed copy.
at_origin() {
  local head
  [[ $1 =~ ^[A-Za-z0-9._/-]+$ ]] || die "RAREBIT_SERVER_REVISION isn't a branch name"
  head="$(git ls-remote origin "refs/heads/$1" | cut -f1)" || die "couldn't read origin"
  [ -n "$head" ] || die "origin has no branch $1: push it first, since Argo CD reads git from GitHub"
  [ "$(git rev-parse HEAD)" = "$head" ] || die "this checkout isn't at origin/$1's latest commit: git pull (or check it out) first"
  [ -z "$(git status --porcelain -- deploy platform)" ] || die "deploy/ or platform/ has changes that aren't on origin/$1: commit and push them, or drop them"
}

install() {
  at_origin "$revision"
  step "Connect"
  trust_server
  connect
  step "The fence, ufw and k3s, on the server"
  # The folder goes over as one archive, into a folder only root can write, and is gone after the run
  # shellcheck disable=SC2016 # expanded on the server
  tar -C platform/server --owner=0 --group=0 -cf - . | on_server 'sudo -n bash -c '\''
    set -e
    d=$(mktemp -d /root/rarebit-install.XXXXXX)
    trap "rm -rf \"$d\"" EXIT
    tar -xf - -C "$d"
    bash "$d/node.sh" </dev/null'\' || die "the install stopped on the server (its message is above)"
  step "This machine's access"
  on_server 'sudo -n cat /etc/rancher/k3s/k3s.yaml' | write_kubeconfig
  use_cluster
  echo "  $kubeconfig (an administrator's key: never copy it into the repo)"
  step "What answers from the internet"
  check_ports
  printf '\nk3s runs. Next: bash platform/server.sh secrets (now or later), then bash platform/server.sh up\n'
}

# --- secrets -------------------------------------------------------------------------------------------
# The two namespaces that hold secrets git can't hold, before the first sync, as kind's bootstrap does. Argo CD owns
# the app namespace after; monitoring gets the labels Argo CD gives the namespaces it creates.
namespaces() {
  kc get namespace rarebit >/dev/null 2>&1 || kc apply -f deploy/platform/namespace/namespace.yaml
  kc get namespace monitoring >/dev/null 2>&1 || kc apply -f - <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: monitoring
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
}

# has_secret <namespace> <name>. An API that doesn't answer stops the run: read as "no such Secret", it would have a
# password in use replaced by a new one.
has_secret() {
  local found
  found="$(kc -n "$1" get secret "$2" --ignore-not-found -o name)" || die "couldn't read the Secret $1/$2"
  [ -n "$found" ]
}

# put_secret <namespace> <name> [<key> <value>]...: writes the Secret. The values reach kubectl through its stdin
# only: printf is bash's own, so they're on no command line, and a server-side apply keeps no copy of them in an
# annotation (kubectl.kubernetes.io/last-applied-configuration), as a plain apply would.
put_secret() {
  local ns=$1 name=$2 data="" more=""
  # CloudNativePG takes a changed key at once from a Secret with this label, and otherwise at some later time
  [ "$name" != backup-storage ] || more='\n    cnpg.io/reload: "true"'
  shift 2
  while [ $# -gt 0 ]; do
    data+="  $1: $(printf '%s' "$2" | base64 -w0)"$'\n'
    shift 2
  done
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\n  labels:\n    app.kubernetes.io/part-of: rarebit'"$more"'\ntype: Opaque\ndata:\n%s' \
    "$name" "$ns" "$data" | kc apply --server-side --force-conflicts --field-manager=rarebit-server -f - >/dev/null ||
    die "couldn't write the Secret $ns/$name"
  echo "  written: $ns/$name"
}

# ask <question> <regex the answer must match> <what it looks like>: the answer in $answer, typed without an echo;
# empty when it's skipped with Enter. A wrong one is asked again, and never printed.
answer=""
ask() {
  local tries=0
  while [ "$tries" -lt 3 ]; do
    tries=$((tries + 1))
    printf '  %s: ' "$1" >&2
    answer=""
    IFS= read -rs answer || die "no answer (this needs a terminal)"
    printf '\n' >&2
    answer="${answer//[$'\r\t ']/}"
    [ -n "$answer" ] || return 0
    [[ $answer =~ $2 ]] && return 0
    printf '  not that: it looks like %s\n' "$3" >&2
  done
  answer=""
  die "three wrong answers: nothing was written for this one"
}

# ask_url <Secret> <question> <regex> <what it looks like>: one address, in the key url of a Secret in monitoring
ask_url() {
  local note="Enter skips it"
  ! has_secret monitoring "$1" || note="set already; Enter keeps it"
  ask "$2 ($note)" "$3" "$4"
  # Alertmanager tells the heartbeat's service that Slack fails at a second address of the same check (docs/runbooks/alerts.md)
  local more=()
  [ "$1" != alertmanager-heartbeat ] || more=(fail-url "${answer%/}/fail")
  if [ -n "$answer" ]; then put_secret monitoring "$1" url "$answer" "${more[@]}"; else echo "  $1: $note"; fi
  answer=""
}

# random_once <namespace> <Secret> <key> [<key> <value>]...: a random password, made once and kept: the pods that use
# it read it at start, so a new one would lock them out until they restart.
random_once() {
  local ns=$1 name=$2 key=$3 made
  shift 3
  if has_secret "$ns" "$name"; then
    echo "  kept: $ns/$name"
    return 0
  fi
  made="$(openssl rand -hex 24)" || die "openssl made no password"
  [[ $made =~ ^[0-9a-f]{48}$ ]] || die "openssl made no password"
  put_secret "$ns" "$name" "$key" "$made" "$@"
}

passwords() {
  random_once rarebit redis password
  random_once monitoring grafana-admin admin-password admin-user admin
}

# check_storage: whether the storage takes the key that's set, and keeps what an overwrite would destroy
check_storage() {
  if ! storage_list "$env_name/" >/dev/null; then
    warn "the storage refused that, or didn't answer: check the four answers and run secrets again"
  elif [ "$(storage "?versioning" 2>/dev/null | yq -p xml '.VersioningConfiguration.Status // "off"')" = Enabled ]; then
    echo "  the storage answers this key, and keeps old versions"
  else
    warn "the storage answers this key, but doesn't say it keeps old versions: without versioning, whoever has the key can overwrite every backup (docs/runbooks/server.md, the backup storage)"
  fi
}
ask_backups() {
  local note="Enter skips it" endpoint bucket id region
  ! has_secret rarebit backup-storage || note="set already; Enter keeps it"
  ask "Backup storage, the endpoint ($note)" '^https://s3\.[a-z0-9-]+\.[a-z0-9.-]*[a-z0-9]$' "https://s3.<region>.<provider>, with no port or path"
  if [ -z "$answer" ]; then
    echo "  backup-storage: $note"
    ! has_secret rarebit backup-storage || check_storage
    return 0
  fi
  endpoint="$answer"
  region="${endpoint#https://s3.}"
  region="${region%%.*}"
  ask "Backup storage, the bucket's name" '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$' "a bucket name: 3 to 63 lower-case letters, digits, dots and dashes"
  bucket="$answer"
  ask "Backup storage, the access key's ID" '^[A-Za-z0-9]{8,128}$' "letters and digits"
  id="$answer"
  ask "Backup storage, the access key's secret" '^[A-Za-z0-9/+=_-]{16,256}$' "16 characters or more"
  { [ -n "$bucket" ] && [ -n "$id" ] && [ -n "$answer" ]; } || die "backup storage needs all four answers: nothing was written for it"
  put_secret rarebit backup-storage endpoint "$endpoint" region "$region" bucket "$bucket" access-key-id "$id" secret-access-key "$answer"
  answer=""
  check_storage
}

# --- The database's backups (ADR 0188) ---------------------------------------------------------------
# storage <path and query>: one read of the backup bucket. The access key reaches curl on its stdin, so it's on no command
# line. Fails when the storage refuses or doesn't answer.
storage() {
  local secret
  secret="$(kc -n rarebit get secret backup-storage -o json)" || return 1
  field() { jq -r --arg k "$1" '.data[$k] // "" | @base64d' <<<"$secret"; }
  printf 'user = "%s:%s"\n' "$(field access-key-id)" "$(field secret-access-key)" |
    curl -fsS --globoff --max-time 30 --retry 2 --config - --aws-sigv4 "aws:amz:$(field region):s3" "$(field endpoint)/$(field bucket)/$1"
}
# storage_list <prefix>: what's in that folder of the bucket, files and folders, not what's in the folders. Fails too
# when the list is cut off (at 1000 names).
storage_list() {
  local xml
  # The query in the order and the encoding its signature needs
  xml="$(storage "?delimiter=%2F&list-type=2&prefix=${1//\//%2F}")" || return 1
  yq -p xml -o json <<<"$xml" | jq -re '.ListBucketResult // error("no list") | if (.IsTruncated | tostring) == "true" then error("cut off") else . end |
    [(.Contents // empty | if type == "array" then .[] else . end | .Key), (.CommonPrefixes // empty | if type == "array" then .[] else . end | .Prefix)] | join("\n")' 2>/dev/null
}

# finished <generation>: whether that folder holds a base backup that was finished (its backup.info says DONE; a failed
# one has that file too): 0 yes, 1 no, 2 the storage didn't say
finished() {
  local backups b files info
  backups="$(storage_list "$env_name/$1/base/")" || return 2
  while IFS= read -r b; do
    [[ $b =~ ^[A-Za-z0-9/_-]+/$ ]] || continue # names Barman gives: the date and time
    files="$(storage_list "$b")" || return 2
    grep -qxF "${b}backup.info" <<<"$files" || continue
    info="$(storage "${b}backup.info")" || return 2
    ! grep -qx 'status=DONE' <<<"$info" || return 0
  done <<<"$backups"
  return 1
}

# postgres_values <what --restore asks for, or nothing>: the database add-on's values (deploy/platform/postgres/
# values.yaml), as JSON. Each server is a generation, named after its cluster's creation time, and writes to a folder
# of its own. A database that exists keeps what it started from. For a new one with earlier generations in the storage,
# a person says which (ADR 0188): after a break-in the newest isn't to be trusted, and starting empty by mistake would
# look like success.
postgres_values() {
  local ask=$1 made generation folders g older="" newest="" from="" before old rc=0
  # As the last up left them; empty on a new server
  before="$(kc -n argocd get secret in-cluster --ignore-not-found -o json | jq -r '.metadata.annotations["rarebit/values-postgres"] // "{}"')" ||
    die "couldn't read the database's settings from the last up: run up again"
  if ! has_secret rarebit backup-storage; then
    [ -z "$ask" ] || [ "$ask" = none ] || die "--restore needs the backup storage: run secrets first"
    # Without its Secret the backups would end here, and both of their alerts would fall silent with them
    [ "$(jq 'has("backup")' <<<"$before")" != true ] || die "this server backed its database up, and the Secret for that storage is gone: run secrets with its four answers, then up. To go on without backups: docs/runbooks/server.md, the backup storage"
    echo '{}'
    return 0
  fi
  made="$(kc get namespace kube-system -o jsonpath='{.metadata.creationTimestamp}')"
  generation="pg-${made//[^0-9]/}"
  [[ $generation =~ ^pg-[0-9]{14}$ ]] || die "couldn't tell when this cluster was made"
  old="$(jq -r '.restore.serverName // empty' <<<"$before")"
  if [ -z "$ask" ] && has_database; then
    from="$old"
  elif [ "$ask" = none ]; then
    from=""
  elif [ -n "$ask" ]; then
    finished "$ask" || rc=$?
    [ "$rc" != 1 ] || die "the storage holds no finished backup in $env_name/$ask"
    [ "$rc" = 0 ] || die "couldn't read the backup storage. Fix it (secrets asks again), then run up again"
    from="$ask"
  else
    folders="$(storage_list "$env_name/")" || die "couldn't read the backup storage, so there's no telling whether an earlier server left a backup. Fix it (secrets asks again), or start with an empty database on purpose: up --restore none"
    while IFS= read -r g; do
      [[ -n $g && $g < $generation ]] || continue
      older+=" $g"
      rc=0
      finished "$g" || rc=$?
      [ "$rc" != 2 ] || die "couldn't read the backup storage. Fix it (secrets asks again), then run up again"
      [ "$rc" = 1 ] || newest="$g"
      [ "$rc" = 1 ] || break
    done < <(sed -nE "s#^$env_name/(pg-[0-9]{14})/\$#\1#p" <<<"$folders" | sort -r)
    [ -z "$newest" ] || die "an earlier server left backups, the newest in $newest. Say what this one starts from: up --restore $newest, or up --restore none for an empty database. If someone broke into that server or had its storage key, read docs/runbooks/server.md, restore, first"
    [ -z "$older" ] || die "earlier servers wrote to the storage (${older# }) but left no finished backup. To start with an empty database: up --restore none"
  fi
  kc -n rarebit get secret backup-storage -o json | jq -c --arg env "$env_name" --arg to "$generation" --arg from "$from" '
    (.data | map_values(@base64d)) as $s |
    def folder($name): {destinationPath: "s3://\($s.bucket)/\($env)", serverName: $name, endpointURL: $s.endpoint, secretName: "backup-storage"};
    {backup: folder($to), restore: (if $from == "" then null else folder($from) end)}'
}
# A read that fails isn't "no database": what a new one starts from hangs on the answer
has_database() {
  local found
  found="$(kc get customresourcedefinitions.apiextensions.k8s.io clusters.postgresql.cnpg.io --ignore-not-found -o name)" || die "couldn't ask the cluster whether there's a database"
  [ -n "$found" ] || return 1
  found="$(kc -n rarebit get clusters.postgresql.cnpg.io rarebit-pg --ignore-not-found -o name)" || die "couldn't ask the cluster whether there's a database"
  [ -n "$found" ]
}

# never_ran: the database here never started, because its restore failed: it holds nothing, and another may take its place
never_ran() {
  local primary
  primary="$(kc -n rarebit get clusters.postgresql.cnpg.io rarebit-pg -o json | jq -r '.status.currentPrimary // ""')" || die "couldn't ask whether the database ever ran"
  [ -z "$primary" ]
}
# start_anew <the add-on's values>: that database goes, once Argo CD has the values the next one starts with
start_anew() {
  local end=$((SECONDS + 180)) has=""
  until [ "$has" = "$1" ]; do
    has="$(kc -n argocd get application postgres -o json 2>/dev/null | jq -r '(.spec.sources // [.spec.source])[0].helm.values // ""' || true)"
    [ "$SECONDS" -lt "$end" ] || die "Argo CD didn't take the database's new settings in 3 min: run the same command again"
    [ "$has" = "$1" ] || sleep 3
  done
  never_ran || die "the database has started meanwhile, and stays: status shows it"
  kc -n rarebit delete clusters.postgresql.cnpg.io rarebit-pg --timeout=3m
}

# failed_jobs_again: a Job that ran out of tries stays failed, and Argo CD leaves it so: its name changes only with its
# settings. Without the migration no validator gets ready, and what the Job waited for, the database, may come only now.
# Argo CD makes it again.
failed_jobs_again() {
  local failed job
  failed="$(kc -n rarebit get jobs.batch -o json | jq -r '.items[] | select(any(.status.conditions[]?; .type == "Failed" and .status == "True")) | .metadata.name')" ||
    die "couldn't ask whether a Job had failed"
  while IFS= read -r job; do
    [ -z "$job" ] || kc -n rarebit delete jobs.batch "$job"
  done <<<"$failed"
}

# backup_now: one base backup, waited for. It ends with a WAL switch, so a restore of it holds everything up to now.
backup_now() {
  local name phase="" end stuck lost=0
  has_database || die "there's no database here yet: run up first"
  [ -n "$(kc -n rarebit get clusters.postgresql.cnpg.io rarebit-pg -o jsonpath='{.spec.backup.barmanObjectStore.destinationPath}')" ] ||
    die "the database has no backup storage: run secrets, then up"
  # A backup that found the archive failing never started, holds nothing, and blocks every later one (ADR 0073)
  stuck="$(kc -n rarebit get backups.postgresql.cnpg.io -o json | jq -r '.items[] | select(.status.phase == "walArchivingFailing") | .metadata.name')"
  while IFS= read -r name; do
    [ -z "$name" ] || kc -n rarebit delete backups.postgresql.cnpg.io "$name"
  done <<<"$stuck"
  name="by-hand-$(date -u +%Y%m%d%H%M%S)"
  printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata:\n  name: %s\n  namespace: rarebit\nspec:\n  method: barmanObjectStore\n  cluster:\n    name: rarebit-pg\n' "$name" | kc apply -f -
  end=$((SECONDS + 900))
  until [ "$phase" = completed ]; do
    if phase="$(kc -n rarebit get backups.postgresql.cnpg.io "$name" -o jsonpath='{.status.phase}' 2>/dev/null)"; then lost=0; else lost=$((lost + 1)); fi
    [ "$lost" -lt 4 ] || die "lost the connection to the server. The backup goes on there: status shows it"
    [ "$phase" != failed ] || die "the backup failed: $(kc -n rarebit get backups.postgresql.cnpg.io "$name" -o jsonpath='{.status.error}')"
    [ "$SECONDS" -lt "$end" ] || die "the backup isn't done after 15 min (phase: ${phase:-none}; docs/runbooks/server.md, restore)"
    [ "$phase" = completed ] || sleep 5
  done
  echo "  $name: completed"
}
# backed_up: whether this generation has a finished base backup in the storage it writes to now
backed_up() {
  local spec
  spec="$(kc -n rarebit get clusters.postgresql.cnpg.io rarebit-pg -o json)" || die "couldn't read the database's settings"
  kc -n rarebit get backups.postgresql.cnpg.io -o json | jq -e --argjson c "$spec" '$c.spec.backup.barmanObjectStore as $s |
    any(.items[]; .status.phase == "completed" and .status.serverName == $s.serverName and .status.destinationPath == $s.destinationPath and .status.endpointURL == $s.endpointURL)' >/dev/null
}
# first_backup: up isn't done before the database's changes reach the storage and a restore has something to start from
first_backup() {
  local end=$((SECONDS + 420)) now=""
  until [ "$now" = "changes: archived all the time" ]; do
    now="$(archiving 2>/dev/null || true)"
    [ "$SECONDS" -lt "$end" ] || die "the database's changes don't reach the backup storage: ${now:-no answer} (docs/runbooks/server.md, restore)"
    [ "$now" = "changes: archived all the time" ] || sleep 5
  done
  if backed_up; then echo "  there is one"; else backup_now; fi
}
backup() {
  step "Connect"
  connect
  use_cluster
  step "A backup of the database"
  backup_now
}

# rows <namespace> <cluster>: each table and how many rows it has, counted
rows() {
  local pod
  pod="$(kc -n "$1" get pods -l "cnpg.io/cluster=$2,cnpg.io/instanceRole=primary" -o name)"
  [ -n "$pod" ] || die "the database $1/$2 has no pod"
  kc -n "$1" exec "$pod" -c postgres -- psql -d app -AtX -F ' ' -c "select format('%I.%I', schemaname, relname),
    (xpath('/row/n/text()', query_to_xml(format('select count(*) as n from %I.%I', schemaname, relname), false, true, '')))[1]
    from pg_stat_user_tables order by 1"
}
# same_rows <before> <restored> <after>: every table is there, with a count between the database's before the backup and
# after the restore (players add rows meanwhile). Prints the tables that aren't so, or that there was nothing to compare.
same_rows() {
  awk -v b="$1" -v r="$2" -v a="$3" 'BEGIN {
    split(b, x, "\n"); for (i in x) {split(x[i], f, " "); if (f[1] != "") before[f[1]] = f[2]}
    split(r, x, "\n"); for (i in x) {split(x[i], f, " "); if (f[1] != "") got[f[1]] = f[2]}
    split(a, x, "\n"); for (i in x) {split(x[i], f, " "); if (f[1] != "") after[f[1]] = f[2]}
    for (t in before) {
      n++
      if (t in got) total += got[t]
      if (!(t in after)) continue
      lo = before[t] < after[t] ? before[t] : after[t]; hi = before[t] < after[t] ? after[t] : before[t]
      if (!(t in got)) print t ": missing"; else if (got[t] + 0 < lo + 0 || got[t] + 0 > hi + 0) print t ": " got[t] " rows, not " before[t]
    }
    if (!n || !total) print "no rows at all: nothing was compared"
  }'
}
drop_restore_test() { kc delete namespace restore-test --ignore-not-found --wait=true --timeout=3m; }
restore_test() {
  local before restored after wrong
  step "Connect"
  connect
  use_cluster
  step "A backup of the database"
  has_database || die "there's no database here yet: run up first"
  before="$(rows rarebit rarebit-pg)"
  backup_now
  step "Its restore, into a throwaway database (2 to 5 min)"
  drop_restore_test
  dropping=1 # on_exit deletes it, whatever happens
  kc create -f - <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: restore-test
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
YAML
  # The same paths the database has in its own namespace, for every pod here: a backup is a copy of someone's database,
  # and can run code of theirs
  yq ea 'select(.metadata.name == "dns" or .metadata.name == "postgres" or .metadata.name == "postgres-out") |
    .metadata.namespace = "restore-test" | .spec.podSelector = {} | with(select(.metadata.name == "postgres"); .spec.policyTypes = ["Ingress", "Egress"] |
      .spec.ingress |= map(select(.from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "cnpg-system")))' \
    deploy/platform/network-policies/network-policies.yaml | kc create -f -
  kc -n rarebit get secret backup-storage -o json |
    jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name, namespace: "restore-test"}}' | kc create -f - >/dev/null
  # The database itself, with the same image, volume and storage; it only reads the backups, and makes none
  kc -n rarebit get clusters.postgresql.cnpg.io rarebit-pg -o json | jq '{apiVersion, kind,
    metadata: {name: "restored", namespace: "restore-test"},
    spec: {instances: 1, enablePDB: false, imageName: .spec.imageName, env: .spec.env, storage: .spec.storage, resources: .spec.resources,
      bootstrap: {recovery: {source: "backup"}},
      externalClusters: [{name: "backup", barmanObjectStore: (.spec.backup.barmanObjectStore | del(.data) | .wal = {maxParallel: 4})}]}}' | kc create -f -
  kc -n restore-test wait clusters.postgresql.cnpg.io/restored --for=condition=Ready --timeout=15m ||
    die "the backup didn't restore: bash platform/server.sh status, and docs/runbooks/server.md, restore"
  step "The rows, compared"
  restored="$(rows restore-test restored)"
  after="$(rows rarebit rarebit-pg)"
  wrong="$(same_rows "$before" "$restored" "$after")"
  [ -z "$wrong" ] || die "the restored database isn't the same: $wrong"
  awk '{n++; r += $2} END {printf "  the same: %d tables, %d rows\n", n, r}' <<<"$restored"
  step "Clean up"
  drop_restore_test
  dropping=0
}

secrets() {
  has_terminal || die "secrets asks questions: run it in a terminal"
  step "Connect"
  connect
  use_cluster
  step "Namespaces"
  namespaces
  step "Passwords made here, once"
  passwords
  step "What only you have (typed without showing, sent to the server's cluster only)"
  ask_url alertmanager-slack "Slack's incoming webhook, for the alerts" '^https://hooks\.slack\.com/services/[A-Za-z0-9/_-]+$' "https://hooks.slack.com/services/..."
  ask_url alertmanager-heartbeat "The heartbeat's address, which notices when the alerts stop" '^https://[A-Za-z0-9.-]+/[A-Za-z0-9/_-]+$' "https://<service>/<check>"
  ask_backups
  printf '\nSecrets are in. Next: bash platform/server.sh up\n'
}

# --- up ------------------------------------------------------------------------------------------------
# What Argo CD deploys here, by name: this environment's add-ons, and every service
applications() {
  local f
  for f in deploy/envs/"$env_name"/platform/*.yaml; do yq '.addon' "$f"; done
  for f in deploy/apps/*/; do basename "$f"; done
}

# caa_allows <the CAA records>: Let's Encrypt may issue. A name without CAA records allows everyone.
caa_allows() {
  local line any=0
  while IFS= read -r line; do
    [[ $line =~ ^[0-9]+\ issue\ \"([^\";]*) ]] || continue
    any=1
    [ "${BASH_REMATCH[1]// /}" != letsencrypt.org ] || return 0
  done <<<"$1"
  [ "$any" = 0 ]
}

# check_domain: the domain names this server and lets Let's Encrypt issue, before Traefik asks for a certificate: a
# refusal counts against a limit (5 an hour). The domain's own name servers are asked, as Let's Encrypt does: a public
# resolver may repeat what the previous ones said for two days after a move.
check_domain() {
  local records a
  records="$(python3 platform/dns_now.py "$domain" A AAAA CAA)" || { warn "couldn't ask $domain's name servers: not checked"; return 0; }
  a="$(sed -n 's/^A //p' <<<"$records")"
  [ "$a" = "$RAREBIT_SERVER_IP" ] || die "$domain doesn't point to this server alone yet (A records at its name servers: $(wc -w <<<"$a")). Let's Encrypt would refuse the certificate. Fix the record and run up again; or up --no-domain-check to go on without a certificate"
  ! grep '^AAAA ' <<<"$records" >/dev/null || die "$domain has an IPv6 address (an AAAA record), and the server serves IPv4 only: delete the record"
  caa_allows "$(sed -n 's/^CAA //p' <<<"$records")" || die "$domain's CAA record doesn't allow letsencrypt.org, so no certificate would be issued: fix the record first"
  echo "  $domain points here, and Let's Encrypt may issue its certificate"
}

# not_done <since> <application...>: reads Argo CD's applications (JSON) and prints "name=why" for each that isn't done:
# Synced and Healthy, on this run's branch, compared with git after <since>. Without the last two, a run right after a
# merge, or after a change of branch, would take the state from before it for its own.
not_done() {
  local since=$1
  shift
  jq -r --arg since "$since" --arg branch "$revision" --arg repo "$(yq 'select(.kind == "Application") | .spec.source.repoURL' deploy/argocd/root.yaml)" '
    (.items | INDEX(.metadata.name)) as $apps | $ARGS.positional[] | . as $name | $apps[$name] |
    if . == null then "not created yet"
    elif [.spec.source // empty, (.spec.sources // [])[]] | any(.repoURL == $repo and .targetRevision != $branch) then "still on another branch"
    elif (.status.reconciledAt // "") < $since then "not compared with git yet"
    else "\(.status.sync.status // "Unknown")/\(.status.health.status // "Unknown")" end |
    select(. != "Synced/Healthy") | "\($name)=\(.)"' --args "$@"
}

# wait_synced <minutes> <since> <application...>: until each is done, as not_done says
wait_synced() {
  local end=$((SECONDS + $1 * 60)) minutes=$1 since=$2 list waiting last="" lost=0
  shift 2
  while :; do
    if list="$(kc -n argocd get applications --request-timeout=20s -o json 2>/dev/null)"; then
      lost=0
      waiting="$(not_done "$since" "$@" <<<"$list" | paste -sd' ' -)"
      [ -n "$waiting" ] || return 0
      [ "$waiting" = "$last" ] || printf '  waiting: %s\n' "$waiting"
      last="$waiting"
    else
      lost=$((lost + 1))
      [ "$lost" -lt 4 ] || die "lost the connection to the server. Argo CD goes on by itself: run the same command again to see how it ends"
    fi
    [ "$SECONDS" -lt "$end" ] || die "not Synced and Healthy after $minutes min: $last (docs/runbooks/server.md)"
    sleep 15
  done
}

# certificate: who issued the one the server sends for the domain, and its last day, as "<issuer>|<end date>"
certificate() {
  local pem
  pem="$(timeout 10 openssl s_client -connect "$RAREBIT_SERVER_IP:443" -servername "$domain" </dev/null 2>/dev/null | openssl x509 2>/dev/null)" || return 1
  printf '%s|%s' "$(openssl x509 -noout -issuer -nameopt multiline <<<"$pem" | sed -n 's/^ *\(organizationName\|commonName\) *= *//p' | paste -sd' ' -)" \
    "$(openssl x509 -noout -enddate <<<"$pem" | cut -d= -f2)"
}

# ask_certificate: Traefik asks for the certificate when it starts, and after a refusal not again until it starts anew. A
# start from before the domain pointed here leaves it without one: then it's started again, once.
ask_certificate() {
  local end=$((SECONDS + 120))
  until curl -sS -o /dev/null --max-time 10 --resolve "$domain:443:$RAREBIT_SERVER_IP" "https://$domain/" 2>/dev/null; do
    if [ "$SECONDS" -ge "$end" ]; then
      echo "  no certificate after 2 min: Traefik starts again, which asks once more"
      kc -n traefik rollout restart deployment/traefik
      kc -n traefik rollout status deployment/traefik --timeout=5m
      return 0
    fi
    sleep 10
  done
}

# check_page: the page over HTTPS, with a certificate this machine trusts, HSTS, and HTTP that only redirects
check_page() {
  local headers
  headers="$(curl -fsS -D - -o "$work/page" --resolve "$domain:443:$RAREBIT_SERVER_IP" --retry 18 --retry-delay 10 --retry-all-errors \
    --max-time 10 "https://$domain/")" || die "https://$domain doesn't answer with a valid certificate (docs/runbooks/server.md, certificate not issued)"
  grep -q 'id="root"' "$work/page" || die "https://$domain answers, but not with the game's page"
  grep -qi '^strict-transport-security: max-age=' <<<"$headers" || die "https://$domain sends no Strict-Transport-Security header"
  [[ "$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 --resolve "$domain:80:$RAREBIT_SERVER_IP" "http://$domain/")" =~ ^30[18]\ https://$domain/$ ]] ||
    die "http://$domain doesn't redirect to HTTPS"
}

# add_on_objects: a service Argo CD rendered before it knew Prometheus's kinds has no metrics, and is still Synced
# (ADR 0183). A restart of k3s while the kinds arrive (`install` just after a merge) makes it miss some. It reads them
# all again each hour and when it starts, so it's started again, once, and only when something is known to be missing.
# Its log goes with the pod, and it's the only thing that says why: it's kept first.
add_on_objects() {
  local log="$config_dir/argocd-controller.log"
  if metrics_there 4; then return 0; fi
  echo "  Argo CD's controller starts again, which reads every kind once more. Its log until now: $log"
  kc -n argocd logs argocd-application-controller-0 >"$log" || warn "its log couldn't be kept"
  kc -n argocd rollout restart statefulset/argocd-application-controller
  kc -n argocd rollout status statefulset/argocd-application-controller --timeout=5m
  metrics_there 10 || die "a service still has no metrics after Argo CD's controller started again (docs/runbooks/server.md, Argo CD gave up)"
}
# metrics_there <minutes>: waits for them. Fails when one is missing at the end, and ends the script when the cluster
# didn't say. What the wait prints then is for a person at a cluster with a login of its own, so only its result is shown.
metrics_there() {
  local rc=0
  KUBECONFIG="$kubeconfig" bash deploy/wait-add-on-kinds.sh "$ctx" "$env_name" "$1" 2>"$work/kinds" || rc=$?
  [ "$rc" != 0 ] || return 0
  sed -n '/^wait-add-on-kinds: Check the login/d; s/^wait-add-on-kinds: /  /p' "$work/kinds" >&2
  [ "$rc" = 3 ] || die "lost the connection to the server, or it didn't answer, while looking for the services' metrics. Argo CD goes on by itself: run the same command again"
  return 1
}

up() {
  local only="" check=1 apps=() app known since restore="" values anew=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --only)
        [ $# -ge 2 ] || usage
        only="$2"
        shift 2
        ;;
      --restore)
        [ $# -ge 2 ] && [[ $2 =~ ^(none|pg-[0-9]{14})$ ]] || usage
        restore="$2"
        shift 2
        ;;
      --no-domain-check)
        check=0
        shift
        ;;
      *) usage ;;
    esac
  done
  at_origin "$revision"
  known="$(applications)"
  if [ -n "$only" ]; then
    IFS=, read -ra apps <<<"$only"
    for app in "${apps[@]}"; do grep -qxF -- "$app" <<<"$known" || die "--only: there's no application $app here (they are: $(paste -sd' ' - <<<"$known"))"; done
  else
    mapfile -t apps <<<"$known"
  fi

  step "Connect"
  connect
  use_cluster
  step "The domain"
  if [ "$check" = 1 ]; then check_domain; else warn "not checked: until $domain points here there's no certificate"; fi
  step "Secrets"
  namespaces
  passwords
  for app in monitoring/alertmanager-slack monitoring/alertmanager-heartbeat; do
    has_secret "${app%/*}" "${app#*/}" || warn "no Secret $app: run secrets when you have it"
  done
  # Backup storage is optional (ADR 0189)
  has_secret rarebit backup-storage || echo "  no backup storage: the database is on this server only"

  step "The database"
  if [ -n "$restore" ] && has_database; then
    never_ran || die "--restore is for a new server: this one has a database already (docs/runbooks/server.md, restore)"
    anew=1
  fi
  values="$(postgres_values "$restore")"
  jq -r '"  it backs up to: \(.backup.serverName // "nowhere"), and started from: \(.restore.serverName // "empty")"' <<<"$values"

  step "Argo CD (about 2 min)"
  # A Helm run that lost the server couldn't write how it ended, and Helm refuses every later one ("another operation is
  # in progress"). Only that record goes: what it installed stays, and this run takes it over.
  kc -n argocd delete secret -l 'owner=helm,name=argocd,status in (pending-install,pending-upgrade,pending-rollback)' 2>/dev/null ||
    die "couldn't look for a Helm run that was cut off"
  hm upgrade --install argocd "$(yq '.name' "$argocd_chart")" --repo "$(yq '.repository' "$argocd_chart")" \
    --version "$(yq '.version' "$argocd_chart")" -n argocd --create-namespace -f deploy/argocd/values.yaml --wait --timeout 10m >/dev/null ||
    die "Argo CD's chart didn't install"

  # This cluster as Argo CD sees it. The ApplicationSets read these (deploy/argocd/apps).
  step "This cluster's settings for Argo CD"
  kc apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    rarebit/env: $env_name
  annotations:
    rarebit/revision: "$revision"
    rarebit/registry: "$registry"
    rarebit/domain: "$domain"
    rarebit/values-postgres: '$values'
type: Opaque
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
YAML

  step "The root application ($revision)"
  since="$(on_server 'date -u +%FT%TZ')" # the server's clock: this machine's may be off
  REVISION="$revision" yq '(select(.kind == "Application") | .spec.source.targetRevision) = strenv(REVISION)' \
    deploy/argocd/root.yaml | kc apply -f -
  if [ "$anew" = 1 ]; then
    step "The database that never started goes, for the one you asked for"
    start_anew "$values"
  fi
  failed_jobs_again

  step "Argo CD deploys from git: ${apps[*]} (10 to 20 min the first time)"
  wait_synced 25 "$since" root "${apps[@]}"
  [ -n "$only" ] || add_on_objects
  if [ "$(jq 'has("backup")' <<<"$values")" = true ] && printf '%s\n' "${apps[@]}" | grep -x postgres >/dev/null; then
    step "The database's first backup"
    first_backup
  fi

  if [ "$check" = 1 ] && printf '%s\n' "${apps[@]}" | grep -x web >/dev/null; then
    step "The certificate and the page"
    ask_certificate
    check_page
    printf '\nThe game is on https://%s (certificate: %s)\n' "$domain" "$(certificate | tr '|' ' ')"
  else
    printf '\nUp. The page wasn'\''t checked.\n'
  fi
}

# --- status --------------------------------------------------------------------------------------------
# archiving: whether the database's changes reach its backup storage. If not, they pile up on the disk. With no storage
# set nothing piles up, and nothing is backed up (ADR 0189).
archiving() {
  kc -n rarebit get clusters.postgresql.cnpg.io rarebit-pg -o json | jq -r '
    if .spec.backup.barmanObjectStore == null then "no backup storage is set: the database is on this server only"
    else [.status.conditions[]? | select(.type == "ContinuousArchiving")][0] |
      if . == null then "changes: none archived yet" elif .status == "True" then "changes: archived all the time" else "changes: NOT ARCHIVED: \(.message)" end end'
}

# last_backup: the newest finished backup and its age, and any that never started: CloudNativePG gives up on a backup when
# the storage didn't answer for 10 minutes, and makes no other until that one is gone (ADR 0073)
last_backup() {
  kc -n rarebit get backups.postgresql.cnpg.io -o json | jq -r '
    ([.items[] | select(.status.phase == "completed") | {name: .metadata.name, at: (.status.stoppedAt | fromdateiso8601), folder: .status.serverName}] | sort_by(.at) | last) as $b |
    (if $b == null then "none finished" else "\($b.name), in \($b.folder), \((now - $b.at) / 3600 | floor) h ago" + (if now - $b.at > 26 * 3600 then ": TOO OLD, there is one each night" else "" end) end),
    (.items[] | select(.status.phase == "walArchivingFailing") | "STUCK: \(.metadata.name) never started and holds up every later one: run backup")'
}

status() {
  local cert
  step "Connect"
  connect
  step "The machine"
  # shellcheck disable=SC2016 # expanded on the server
  on_server 'uptime -p; echo "load: $(cut -d" " -f1-3 /proc/loadavg), on $(nproc) CPUs"; free -m | awk '\''NR == 2 {printf "memory: %d of %d MB used, %d MB available\n", $3, $2, $7}'\''; df -h / | awk '\''NR == 2 {print "disk: " $3 " of " $2 " used (" $5 ")"}'\''; for u in ufw k3s; do echo "$u: $(systemctl is-active $u)"; done; echo "fence: $(sudo -n nft list table inet rarebit_edge 2>/dev/null | grep -c "counter.*drop" | sed "s/^1$/loaded/; s/^0$/NOT LOADED: run install/")"; [ ! -e /var/run/reboot-required ] || echo "a reboot is pending (docs/runbooks/server.md, reboot)"' |
    sed 's/^/  /' || warn "the server didn't answer"
  use_cluster
  step "Node"
  kc get nodes -o wide | awk '{print "  " $1, $2, $5}' # not its addresses
  step "Applications"
  kc -n argocd get applications -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status' 2>&1 |
    sed 's/^/  /' || true # before up, it says there's no such resource type
  step "Pods that aren't ready"
  kc get pods -A -o json | jq -r '[.items[] | select(.status.phase != "Succeeded") |
      select((.status.phase == "Failed" and any(.metadata.ownerReferences[]?; .kind == "Job")) | not) | # a try: its Job says how it ended
      select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0) |
      "  \(.metadata.namespace)/\(.metadata.name): \(.status.phase) \([.status.containerStatuses[]?.state.waiting.reason // empty] | join(" "))"] |
      if length == 0 then "  none" else .[] end'
  step "Memory, the 10 pods that use most"
  kc top pods -A --sort-by=memory 2>/dev/null | awk 'NR <= 11' | sed 's/^/  /' || echo "  no usage yet"
  step "Certificate for $domain"
  if cert="$(certificate)"; then echo "  issued by ${cert%%|*}, valid until ${cert#*|}"; else echo "  none: nothing answers on 443"; fi
  step "Last database backup"
  last_backup 2>/dev/null | sed 's/^/  /' || echo "  there's no database here yet"
  archiving 2>/dev/null | sed 's/^/  /' || true
  [ -z "$(kc get namespace restore-test --ignore-not-found -o name 2>/dev/null)" ] || warn "a restore-test was cut off and left a copy of the database: run restore-test again, which deletes it"
}

# Sourced by the tests (platform/test-server.sh): the functions only
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
  install | secrets | backup | restore-test | status) [ $# -eq 0 ] || usage ;;
  up) ;;
  *) usage ;;
esac
trap on_exit EXIT
trap 'exit 130' INT TERM
preflight
"${cmd//-/_}" "$@"
