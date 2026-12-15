#!/usr/bin/env bash
# The local Kubernetes environment: a kind cluster in which Argo CD deploys everything from git (ADRs 0051,
# 0052, docs/runbooks/kind.md).
#
#   bash deploy/kind/kind.sh up     (make kind-up)    the cluster, a local registry with images built from
#                                                     your checkout, Argo CD, then everything else from git
#   bash deploy/kind/kind.sh down   (make kind-down)  deletes the cluster and the registry
#
# Run it in WSL from the repo root (mise's tools). It changes only Docker on this machine, never AWS. Argo CD
# reads git from GitHub, so it deploys the branch as pushed: push before up (KIND_REVISION picks another).
# up can run again: it rebuilds the images, and Argo CD rolls out the ones that changed.
#
# Previews (ADRs 0080, 0081, 0085): the cluster takes them when the previews GitHub App's settings are set
# (RAREBIT_PREVIEWS_APP_ID, RAREBIT_PREVIEWS_APP_INSTALLATION_ID, RAREBIT_PREVIEWS_APP_KEY_FILE, in .mise.local.toml)
# and AWS answers: their images are CI's, in ECR, which the nodes pull through a local mirror holding a 12-hour
# ECR token (read-only use of AWS: no change there). up again renews the token. KIND_PREVIEWS=off skips them.
set -euo pipefail
shopt -s inherit_errexit

cluster=rarebit
ctx=kind-rarebit
port=8090 # deploy/kind/cluster.yaml publishes Traefik there
registry=kind-registry
registry_port=5001
# registry 3.1.2, uploaded 2026-11-11, by digest
registry_image=docker.io/library/registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
# The Argo CD chart, the one every environment installs (deploy/argocd/chart.yaml)
argocd_chart=deploy/argocd/chart.yaml
# Previews: the ECR mirror (the same registry image, in proxy mode), and where players reach a preview: any name
# under .localhost is this machine (RFC 6761), so pr-<n>.preview.localhost needs no DNS (ADR 0080).
ecr_mirror=kind-ecr-mirror
aws_region=eu-central-1
preview_origin="http://*.preview.localhost:$port"

die() {
  printf 'kind: %s\n' "$*" >&2
  exit 2
}
usage() { die "usage: bash deploy/kind/kind.sh up|down"; }
step() { printf '\n== %s  [%dm%02ds]\n' "$*" $((SECONDS / 60)) $((SECONDS % 60)); }
kc() { kubectl --context "$ctx" "$@"; }
hm() { helm --kube-context "$ctx" "$@"; }

preflight() {
  local tool
  for tool in docker kind kubectl helm git yq curl openssl make; do
    command -v "$tool" >/dev/null || die "$tool isn't on PATH: run this in WSL from the repo root, after mise install"
  done
  docker info >/dev/null 2>&1 || die "Docker doesn't answer: start Docker Desktop"
}

# What Argo CD deploys: the branch on GitHub, by name, so a push is the next deploy.
revision_to_deploy() {
  local revision="${KIND_REVISION:-$(git branch --show-current)}" remote
  [ -n "$revision" ] || die "no branch checked out: set KIND_REVISION to the branch Argo CD should deploy"
  [[ $revision =~ ^[A-Za-z0-9._/-]+$ ]] || die "KIND_REVISION isn't a branch name: $revision"
  remote="$(git ls-remote origin "refs/heads/$revision" | cut -f1)" || die "couldn't read origin"
  [ -n "$remote" ] || die "origin has no branch $revision: push it first, since Argo CD reads git from GitHub"
  if [ -z "${KIND_REVISION:-}" ] && [ "$remote" != "$(git rev-parse HEAD)" ]; then
    printf 'kind: note: origin/%s is at %s and your checkout at %s. Argo CD deploys what origin has, with images built from your checkout.\n' \
      "$revision" "${remote:0:7}" "$(git rev-parse --short=7 HEAD)" >&2
  fi
  echo "$revision"
}

# The registry the nodes pull from: localhost:5001 on this machine, and the same name inside each node,
# where containerd sends it to the registry container on kind's network (kind's documented setup).
start_registry() {
  if [ "$(docker inspect -f '{{.State.Running}}' "$registry" 2>/dev/null || true)" != true ]; then
    docker rm -fv "$registry" >/dev/null 2>&1 || true
    docker run -d --restart=unless-stopped -p "127.0.0.1:$registry_port:5000" --network bridge \
      --name "$registry" "$registry_image" >/dev/null
  fi
}

connect_registry() {
  local node dir="/etc/containerd/certs.d/localhost:$registry_port"
  for node in $(kind get nodes --name "$cluster"); do
    docker exec "$node" mkdir -p "$dir"
    printf '[host."http://%s:5000"]\n' "$registry" | docker exec -i "$node" cp /dev/stdin "$dir/hosts.toml"
  done
  if [ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$registry")" = null ]; then
    docker network connect kind "$registry"
  fi
}

# previews_wanted: true when the cluster should take previews; fails on half the settings, which would otherwise
# leave previews off without a word
previews_wanted() {
  local v set=0
  [ "${KIND_PREVIEWS:-on}" = off ] && return 1
  for v in RAREBIT_PREVIEWS_APP_ID RAREBIT_PREVIEWS_APP_INSTALLATION_ID RAREBIT_PREVIEWS_APP_KEY_FILE; do
    [ -n "${!v:-}" ] && set=$((set + 1))
  done
  if [ "$set" = 0 ]; then
    printf 'kind: note: no previews (the previews GitHub App settings are not set: docs/runbooks/previews.md)\n' >&2
    return 1
  fi
  [ "$set" = 3 ] || die "previews need RAREBIT_PREVIEWS_APP_ID, RAREBIT_PREVIEWS_APP_INSTALLATION_ID and RAREBIT_PREVIEWS_APP_KEY_FILE together (or KIND_PREVIEWS=off)"
  [[ $RAREBIT_PREVIEWS_APP_ID =~ ^[0-9]+$ && $RAREBIT_PREVIEWS_APP_INSTALLATION_ID =~ ^[0-9]+$ ]] ||
    die "RAREBIT_PREVIEWS_APP_ID and RAREBIT_PREVIEWS_APP_INSTALLATION_ID are numbers"
  [ -r "$RAREBIT_PREVIEWS_APP_KEY_FILE" ] || die "can't read the previews App's key: $RAREBIT_PREVIEWS_APP_KEY_FILE"
  command -v aws >/dev/null || die "previews pull CI's images from ECR: aws isn't on PATH"
}

# The ECR registry's host: it holds the account ID, so it comes from AWS, never from git (ADR 0035).
ecr_host() {
  local account
  account="$(aws sts get-caller-identity --query Account --output text)" ||
    die "AWS doesn't answer (aws login?): previews pull CI's images from ECR (or KIND_PREVIEWS=off)"
  [[ $account =~ ^[0-9]{12}$ ]] || die "unexpected account ID from AWS"
  echo "$account.dkr.ecr.$aws_region.amazonaws.com"
}

# start_ecr_mirror <ECR host>: a registry in proxy mode on kind's network, logged in to ECR with a token that
# lasts 12 hours, and each node's containerd sends pulls from that host to it. The token reaches the container
# through a file only this user can read, deleted at once, never the command line. Read-only use of AWS.
start_ecr_mirror() {
  local host=$1 token node dir
  token="$(aws ecr get-login-password --region "$aws_region")"
  envfile="$(mktemp)"
  # Gone however up ends, an interrupt included (a global, so the trap still sees it after this returns)
  trap 'rm -f "${envfile:-}"' EXIT
  chmod 600 "$envfile"
  printf 'REGISTRY_PROXY_REMOTEURL=https://%s\nREGISTRY_PROXY_USERNAME=AWS\nREGISTRY_PROXY_PASSWORD=%s\n' "$host" "$token" >"$envfile"
  docker rm -fv "$ecr_mirror" >/dev/null 2>&1 || true
  docker run -d --restart=unless-stopped --network kind --name "$ecr_mirror" --env-file "$envfile" "$registry_image" >/dev/null ||
    { rm -f "$envfile"; die "the ECR mirror didn't start"; }
  rm -f "$envfile"
  dir="/etc/containerd/certs.d/$host"
  for node in $(kind get nodes --name "$cluster"); do
    docker exec "$node" mkdir -p "$dir"
    printf 'server = "https://%s"\n\n[host."http://%s:5000"]\n  capabilities = ["pull", "resolve"]\n' "$host" "$ecr_mirror" |
      docker exec -i "$node" cp /dev/stdin "$dir/hosts.toml"
  done
}

# previews_secrets: the previews GitHub App's key, twice in argocd: for the pull request generator (its repo-creds
# fields) and for notifications. Server-side apply, so no copy of the key lands in a last-applied annotation.
previews_secrets() {
  kc -n argocd create secret generic previews-github-app \
    --from-literal=githubAppID="$RAREBIT_PREVIEWS_APP_ID" \
    --from-literal=githubAppInstallationID="$RAREBIT_PREVIEWS_APP_INSTALLATION_ID" \
    --from-file=githubAppPrivateKey="$RAREBIT_PREVIEWS_APP_KEY_FILE" \
    --dry-run=client -o yaml | kc apply --server-side --force-conflicts -f - >/dev/null
  kc -n argocd create secret generic argocd-notifications-secret \
    --from-literal=previews-app-id="$RAREBIT_PREVIEWS_APP_ID" \
    --from-literal=previews-app-installation-id="$RAREBIT_PREVIEWS_APP_INSTALLATION_ID" \
    --from-file=previews-app-private-key="$RAREBIT_PREVIEWS_APP_KEY_FILE" \
    --dry-run=client -o yaml | kc apply --server-side --force-conflicts -f - >/dev/null
}

# The checkout's short commit, with -dirty when the working tree has changes
source_tag() {
  local sha status
  sha="$(git rev-parse --short=7 HEAD)"
  status="$(git status --porcelain)"
  echo "$sha${status:+-dirty}"
}

# build_and_push <service> <tag>: the image from this checkout, pushed; prints <tag>@<digest>
build_and_push() {
  local svc=$1 tag=$2 ref digest var
  ref="localhost:$registry_port/rarebit/$svc:$tag"
  var="$(tr '[:lower:]' '[:upper:]' <<<"$svc")_IMAGE"
  make --no-print-directory "$svc-image" "$var=$ref" >&2
  docker push -q "$ref" >/dev/null
  digest="$(docker image inspect "$ref" --format '{{range .RepoDigests}}{{println .}}{{end}}' |
    grep -m1 "^localhost:$registry_port/rarebit/$svc@" | cut -d@ -f2)"
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "no digest for $ref after the push"
  echo "$tag@$digest"
}

# wait_synced <application...>: until each is Synced and Healthy, for up to 20 minutes: a cold start pulls every add-on's images, and some syncs wait on a CRD
wait_synced() {
  local end=$((SECONDS + 1200)) app state waiting
  while :; do
    waiting=()
    for app in "$@"; do
      state="$(kc -n argocd get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
      [ "$state" = Synced/Healthy ] || waiting+=("$app=${state:-not created yet}")
    done
    [ "${#waiting[@]}" -eq 0 ] && return 0
    [ "$SECONDS" -lt "$end" ] || die "not Synced and Healthy after 20 min: ${waiting[*]} (docs/runbooks/kind.md)"
    printf '  waiting: %s\n' "${waiting[*]}"
    sleep 15
  done
}

up() {
  local revision svc img apps=() f previews=false ecr=""
  local -A built=()
  revision="$(revision_to_deploy)"

  step "Registry"
  start_registry
  step "Cluster"
  # grep without -q reads all of kind's output, so pipefail never sees kind cut off by an early exit
  kind get clusters 2>/dev/null | grep -x "$cluster" >/dev/null ||
    kind create cluster --config deploy/kind/cluster.yaml --wait 3m
  connect_registry
  if previews_wanted; then
    previews=true
    step "Previews: the ECR mirror, with a new 12-hour token"
    ecr="$(ecr_host)"
    start_ecr_mirror "$ecr"
  fi

  # Images before Argo CD: its first sync needs every tag. One per image the services in deploy/apps run
  # (ci/services.sh, ADR 0102). Each tag names the commit it's built from, read just before its build, as the
  # image's own label is (the Makefile's IMAGE_SHA).
  local images deployed
  images="$(bash ci/services.sh preview-images)" || die "couldn't list the images (ci/services.sh)"
  deployed="$(bash ci/services.sh deployed)" || die "couldn't list the services (ci/services.sh)"
  for img in $images; do
    step "Image: $img"
    built[$img]="$(build_and_push "$img" "local-$(source_tag)")"
  done

  step "Argo CD"
  hm upgrade --install argocd "$(yq '.name' "$argocd_chart")" --repo "$(yq '.repository' "$argocd_chart")" \
    --version "$(yq '.version' "$argocd_chart")" -n argocd --create-namespace -f deploy/argocd/values.yaml --wait --timeout 10m

  # Before the first sync, once: the namespaces that hold secrets git can't hold, and those secrets, kept on
  # every run after. Argo CD owns the app namespace after (its namespace Application); monitoring gets the
  # same Pod Security labels Argo CD gives the namespaces it creates (deploy/argocd/apps/platform.yaml).
  step "Namespaces, Redis's and Grafana's passwords"
  kc get namespace rarebit >/dev/null 2>&1 || kc apply -f deploy/platform/namespace/namespace.yaml
  kc get namespace monitoring >/dev/null 2>&1 || kc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: monitoring
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
EOF
  # Through stdin, not the command line, where other processes could read them; without openssl's newline.
  kc -n rarebit get secret redis >/dev/null 2>&1 ||
    openssl rand -hex 24 | tr -d '\n' | kc -n rarebit create secret generic redis --from-file=password=/dev/stdin
  kc -n monitoring get secret grafana-admin >/dev/null 2>&1 ||
    openssl rand -hex 24 | tr -d '\n' | kc -n monitoring create secret generic grafana-admin \
      --from-literal=admin-user=admin --from-file=admin-password=/dev/stdin
  if [ "$previews" = true ]; then
    step "Previews: the previews GitHub App's key"
    previews_secrets
  fi

  # This cluster as Argo CD sees it: the environment, the branch, and the images built above, which git
  # can't hold, and with previews, where they're reached and where their images come from. The ApplicationSets
  # read them from here (deploy/argocd/apps).
  step "This cluster's settings for Argo CD"
  local labels="" annotations="    rarebit/revision: \"$revision\"
    rarebit/registry: \"localhost:$registry_port\""
  if [ "$previews" = true ]; then
    labels="
    rarebit/previews: enabled"
    annotations+="
    rarebit/preview-origin: \"$preview_origin\"
    rarebit/preview-registry: \"$ecr\"
    rarebit/preview-ingress-class: traefik"
  fi
  # Each service's tag is its image's: the migrate Job runs the validator's own.
  while read -r svc img; do
    [ -n "${built[$img]:-}" ] || die "deploy/apps/$svc runs rarebit/$img, which wasn't built"
    annotations+="
    rarebit/image-$svc: \"${built[$img]}\""
  done <<<"$deployed"
  kc apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    rarebit/env: kind$labels
  annotations:
$annotations
type: Opaque
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
EOF

  step "The root application ($revision)"
  REVISION="$revision" yq '(select(.kind == "Application") | .spec.source.targetRevision) = strenv(REVISION)' \
    deploy/argocd/root.yaml | kc apply -f -

  step "Argo CD syncs everything from git (5 to 10 min)"
  for f in deploy/envs/kind/platform/*.yaml; do apps+=("$(yq '.addon' "$f")"); done
  for f in deploy/apps/*/; do apps+=("$(basename "$f")"); done
  wait_synced root "${apps[@]}"

  step "Check"
  curl -fsS --retry 10 --retry-delay 3 --retry-all-errors --max-time 5 "http://127.0.0.1:$port/" | grep -q 'id="root"' ||
    die "the page at http://127.0.0.1:$port doesn't answer (docs/runbooks/kind.md)"
  # An Application without its ServiceMonitor or ScaledObject is Synced and Healthy all the same (ADR 0183).
  step "Each service has its metrics and its scaling"
  bash deploy/wait-add-on-kinds.sh "$ctx" kind || exit 1
  printf '\nRarebit on kind: http://127.0.0.1:%s\n' "$port"
  if [ "$previews" = true ]; then
    printf 'Previews: pull requests labeled preview, at %s (ECR token good for 12 hours: run up again to renew it)\n' "$preview_origin"
  fi
  printf 'Argo CD: kubectl --context %s -n argocd port-forward svc/argocd-server 8091:80, then http://127.0.0.1:8091 as admin\n' "$ctx"
  printf '         (password: kubectl --context %s -n argocd get secret argocd-initial-admin-secret -o jsonpath={.data.password} | base64 -d)\n' "$ctx"
  printf 'Grafana: kubectl --context %s -n monitoring port-forward svc/kube-prometheus-stack-grafana 8092:80, then http://127.0.0.1:8092 as admin\n' "$ctx"
  printf '         (password: kubectl --context %s -n monitoring get secret grafana-admin -o jsonpath={.data.admin-password} | base64 -d)\n' "$ctx"
}

down() {
  step "Cluster"
  kind delete cluster --name "$cluster"
  step "Registries (the local one and the ECR mirror), and the images built for it"
  docker rm -fv "$registry" "$ecr_mirror" >/dev/null 2>&1 || true
  local image
  docker image ls --format '{{.Repository}}:{{.Tag}}' | grep "^localhost:$registry_port/rarebit/" |
    while IFS= read -r image; do docker image rm "$image" >/dev/null; done || true
  printf '\nkind is down: no cluster, no registry, no local images.\n'
}

[ $# -eq 1 ] || usage
case "$1" in
  up | down) ;;
  *) usage ;;
esac
cd "$(dirname "$0")/../.."
preflight
"$1"
