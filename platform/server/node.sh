#!/usr/bin/env bash
# Runs on the server, as root: installs k3s and the fence in front of it, or brings both to what this folder says
# (ADR 0187). platform/server.sh install copies the folder over SSH and runs this; nobody needs to run it by hand.
# Every step can run again, after a cut at any point too: it changes only what differs, and restarts k3s only when
# something of k3s's changed. The pods keep running while k3s restarts.
set -euo pipefail
shopt -s inherit_errexit

# k3s v1.37.3+k3s1, published 2026-12-02: Kubernetes 1.37, prod's minor (infra/live/prod/eks). The checksums are the
# release's own (sha256sum-amd64.txt, equal to the digests GitHub's API gives for the files), read on 2026-12-23.
k3s_version="v1.37.3+k3s1"
k3s_sha256=08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c
# The images k3s itself runs (CoreDNS, the local volumes' provisioner, the metrics server, the pause container), from
# the release instead of Docker Hub: pinned by the archive's checksum, and there after a reboot with no registry.
images_sha256=0dc2fb9892e27f19c72ef640310afa20ee418b653a0049b44dce21bafbd8a308
release="https://github.com/k3s-io/k3s/releases/download/${k3s_version/+/%2B}"

root="" # the tests set a folder of their own
k3s_bin=/usr/local/bin/k3s
k3s_data=/var/lib/rancher/k3s
# There from before the first change to a file of k3s's until k3s runs with it: a run cut in between leaves it, and the
# next one restarts k3s although every file is right by then.
restart_due=/etc/rarebit/k3s-restart-due
marks=0 # 1: put and fetch leave that mark

die() {
  printf 'node: %s\n' "$*" >&2
  exit 2
}
say() { printf '  %s\n' "$*"; }

mark() {
  [ "$marks" = 0 ] || { mkdir -p "$root${restart_due%/*}" && : >"$root$restart_due"; } || die "couldn't write $restart_due"
}

# put <file here> <path there> <mode>: installs the file when it differs
put() {
  if cmp -s "$1" "$root$2"; then
    chmod "$3" "$root$2"
    return 0
  fi
  mark
  install -D -o root -g root -m "$3" "$1" "$root$2"
  say "wrote $2"
}

# has_sum <file> <sha256>: the file is there with that checksum
has_sum() { [ -f "$1" ] && printf '%s  %s\n' "$2" "$1" | sha256sum --check --status; }

# fetch <url> <path> <sha256> <mode>: the file at the path, with that checksum, or a stop. A file already right isn't
# downloaded again; a download that doesn't match never reaches the path.
fetch() {
  local part path="$root$2"
  if has_sum "$path" "$3"; then return 0; fi
  mkdir -p "$(dirname "$path")"
  rm -f "$path".part.* # what a cut run left
  part="$(mktemp "$path.part.XXXXXX")"
  if ! curl --proto '=https' --proto-redir '=https' -fsSL --retry 5 --retry-delay 3 --retry-all-errors --max-time 900 -o "$part" "$1"; then
    rm -f "$part"
    die "couldn't download $1"
  fi
  if ! has_sum "$part" "$3"; then
    rm -f "$part"
    die "the download of $1 doesn't have the pinned checksum: nothing was installed"
  fi
  chmod "$4" "$part"
  mark
  mv -f "$part" "$path"
  say "downloaded $2"
}

# minor <version>: v1.37.3+k3s1 as 1037, for comparing. Nothing for another form.
minor() { [[ $1 =~ ^v([0-9]+)\.([0-9]+)\.[0-9]+(\+k3s[0-9]+)?$ ]] && echo $((BASH_REMATCH[1] * 1000 + BASH_REMATCH[2])); }

# version_step <installed> <wanted>: stops at a step Kubernetes doesn't support. The database only moves forward, one
# minor at a time (docs/runbooks/server.md, upgrade k3s).
version_step() {
  local from to
  [ "$1" != "$2" ] || return 0
  from="$(minor "$1")" || die "the installed k3s has a version this can't read: $1"
  to="$(minor "$2")" || die "k3s_version isn't a version: $2"
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$2" ] ||
    die "the server runs k3s $1, newer than $2: going back isn't supported. Bump k3s_version in platform/server/node.sh, or check out main"
  [ $((to - from)) -le 1 ] || die "from k3s $1 to $2 skips a minor version: install each one in between"
  say "k3s goes from $1 to $2"
}

system() {
  [ "$(id -u)" = 0 ] || die "needs root"
  [ "$(uname -m)" = x86_64 ] || die "the pinned k3s is for x86_64, and this is $(uname -m)"
  local tool
  for tool in curl sha256sum systemctl ip ufw; do
    command -v "$tool" >/dev/null || die "$tool isn't installed"
  done
  if ! command -v nft >/dev/null; then
    say "installing nftables"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q nftables >/dev/null || die "couldn't install nftables (try: sudo apt-get update)"
  fi
}

# The fence first, then ufw's rules, then k3s: no port is open between two steps that shouldn't be.
fence() {
  nft --check --file edge.nft || die "edge.nft doesn't load: nothing was changed"
  put edge.nft /etc/rarebit/edge.nft 0644
  put rarebit-edge.service /etc/systemd/system/rarebit-edge.service 0644
  systemctl daemon-reload
  systemctl enable --quiet rarebit-edge.service
  systemctl start rarebit-edge.service || die "the fence (rarebit-edge.service) didn't start"
  # Each time, not only when the file changed: the unit stays active when something else flushes the table
  systemctl reload rarebit-edge.service || die "the fence (rarebit-edge.service) didn't reload"
  # Not grep -q, here and below: the writer would die of the closed pipe, and pipefail would read that as a no
  nft list chain inet rarebit_edge prerouting | grep 'drop' >/dev/null || die "the fence isn't loaded"
}

# ufw stays as it is, plus these: 80 and 443, and k3s's documented rules for a firewall that's on: the pods and the
# Services may reach the host (docs.k3s.io, Installation, Requirements). Port 6443 gets no rule: the API server is
# reached through SSH only.
host_firewall() {
  ufw status | grep -x 'Status: active' >/dev/null ||
    die "ufw is off. Turn it on first, with SSH allowed: sudo ufw allow 22/tcp && sudo ufw enable"
  local rule
  for rule in "allow 80/tcp" "allow 443/tcp" "allow from 10.42.0.0/16" "allow from 10.43.0.0/16"; do
    # shellcheck disable=SC2086 # each rule is several words
    ufw $rule >/dev/null || die "ufw refused: ufw $rule"
  done
}

# way_back <version>: before a new version first starts, a copy of what the old one leaves: its database, keys and
# binary. The database only moves forward, so without the copy a failed upgrade would mean a new server
# (docs/runbooks/server.md, upgrade k3s). SQLite is copied with k3s stopped; the pods keep running.
way_back() {
  local dir="$root$k3s_data/before-upgrade"
  mark
  systemctl stop k3s.service || die "k3s didn't stop"
  rm -rf "$dir.part"
  mkdir -p "$dir.part"
  chmod 0700 "$dir.part"
  cp -a "$root$k3s_data/server" "$dir.part/server"
  cp -a "$root$k3s_bin" "$dir.part/k3s"
  echo "$1" >"$dir.part/version"
  rm -rf "$dir"
  mv "$dir.part" "$dir"
  say "kept k3s $1 and its database in $k3s_data/before-upgrade"
}

k3s_files() {
  local installed=""
  marks=1
  [ ! -x "$root$k3s_bin" ] || installed="$("$root$k3s_bin" --version | awk 'NR == 1 {print $3}')"
  [ -z "$installed" ] || version_step "$installed" "$k3s_version"
  put sysctl.conf /etc/sysctl.d/90-rarebit.conf 0644
  sysctl -q --load "$root/etc/sysctl.d/90-rarebit.conf"
  # k3s reads this archive at each start
  fetch "$release/k3s-airgap-images-amd64.tar.zst" "$k3s_data/agent/images/k3s-images.tar.zst" "$images_sha256" 0644
  if ! has_sum "$root$k3s_bin" "$k3s_sha256"; then
    fetch "$release/k3s" "$k3s_bin.new" "$k3s_sha256" 0755
    [ -z "$installed" ] || way_back "$installed"
    mark
    mv -f "$root$k3s_bin.new" "$root$k3s_bin"
  fi
  put k3s-config.yaml /etc/rancher/k3s/config.yaml 0600
  put kubelet.yaml "$k3s_data/agent/etc/kubelet.conf.d/10-rarebit.conf" 0600
  put k3s.service /etc/systemd/system/k3s.service 0644
  systemctl daemon-reload
}

restarts() { systemctl show -p NRestarts --value k3s.service; }

k3s_runs() {
  local before end started=0
  systemctl enable --quiet k3s.service
  if [ -e "$root$restart_due" ]; then
    say "starting k3s (up to 5 min the first time)"
    timeout 600 systemctl restart k3s.service || die "k3s didn't start: sudo journalctl -u k3s -n 50"
    started=1
  elif ! systemctl is-active --quiet k3s.service; then
    timeout 600 systemctl start k3s.service || die "k3s didn't start: sudo journalctl -u k3s -n 50"
    started=1
  fi
  before="$(restarts)"
  # The kubelet itself is asked, through the API server: the node's Ready condition still says yes for most of a
  # minute after a kubelet that no longer starts
  end=$((SECONDS + 300))
  until [ "$("$root$k3s_bin" kubectl get --raw /api/v1/nodes/rarebit/proxy/healthz 2>/dev/null)" = ok ] &&
    "$root$k3s_bin" kubectl wait node/rarebit --for=condition=Ready --timeout=10s >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || die "the node isn't Ready after 5 min: sudo journalctl -u k3s -n 50"
    sleep 3
  done
  if [ "$started" = 1 ]; then
    sleep 15
    [ "$(restarts)" = "$before" ] || die "k3s starts and stops again: sudo journalctl -u k3s -n 50"
  fi
  "$root$k3s_bin" secrets-encrypt status | grep -i '^Encryption Status: Enabled' >/dev/null || die "Secrets aren't encrypted in k3s's database"
  rm -f "$root$restart_due"
  [ "$started" = 1 ] || say "nothing changed for k3s"
  say "node rarebit is Ready, k3s $("$root$k3s_bin" --version | awk 'NR == 1 {print $3}')"
}

# Sourced by the tests (platform/test-server.sh): the functions only
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

cd "$(dirname "$0")"
# A run whose connection was cut goes on here for a while: two at once would write the same files
exec 9>/run/rarebit-install.lock
flock -n 9 || die "an install is still running on the server, maybe one whose connection was cut: wait a few minutes, then run it again"
system
fence
host_firewall
k3s_files
k3s_runs
