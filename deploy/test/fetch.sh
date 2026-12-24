# shellcheck shell=bash disable=SC2154
# (SC2154: tmp, here and kube_version come from the script that sources this, below.)
# What the deploy check downloads: Helm charts from their repositories, and Kubernetes' schemas from GitHub.
# Sourced by deploy/test/render.sh, tested by deploy/test/test-fetch.sh.
# Those sites refuse now and then, and GitHub's runners share their addresses with everyone else's jobs: on
# 2026-12-24 public.ecr.aws answered 429 ("Data limit exceeded") to two runs and the schemas' site failed a third,
# none of them about the change they tested. So: one download per chart and run, several tries, and a copy in the
# repository of the chart whose registry counts by address (ADR 0196).
# Needs, from the script that sources it: tmp (a folder it deletes), here (deploy/test) and kube_version.

# Seconds to wait before each further try.
read -ra fetch_waits <<<"${FETCH_WAITS:-5 15 40}"

# kconform <kubeconform args...>: kubeconform with the schemas of $kube_version, not the newest published ones. It
# downloads each schema it needs into its cache folder, so another try asks only for the ones it didn't get. A
# manifest that breaks its schema fails at once.
kconform() {
  local out rc wait
  for wait in "${fetch_waits[@]}" last; do
    out="$(kubeconform -kubernetes-version "$kube_version" "$@" 2>&1)" && rc=0 || rc=$?
    [ "$rc" -ne 0 ] && grep -q 'downloading schema' <<<"$out" && [ "$wait" != last ] || break
    sleep "$wait"
  done
  printf '%s\n' "$out"
  return "$rc"
}

# pull_chart <chart> <repository> <version>: prints the folder of that chart, downloaded once per run. A repository
# without a scheme is an OCI registry, as Argo CD writes it (deploy/envs/prod/platform/karpenter.yaml). When the
# repository answers "too many requests", a copy in deploy/test/charts stands in for it, at once, and the run says so
# (ADR 0196). Never for another error: a chart, a version or a repository that doesn't exist must fail here, not on
# the cluster. On failure: nothing, and the reason in $tmp/charts/<chart>-<version>.log.
pull_chart() {
  local name=$1 repo=$2 version=$3 from wait
  local dir="$tmp/charts/$name-$version" copy="$here/charts/$name-$version.tgz"
  from=("$name" --repo "$repo")
  [[ $repo == https://* ]] || from=("oci://$repo/$name")
  mkdir -p "$tmp/charts"
  for wait in "${fetch_waits[@]}" last; do
    [ -d "$dir/$name" ] && break
    rm -rf "$dir"
    helm pull "${from[@]}" --version "$version" --untar -d "$dir" >"$dir.log" 2>&1 && break
    rm -rf "$dir"
    if [ -f "$copy" ] && grep -qiE 'toomanyrequests|status code 429' "$dir.log"; then
      echo "note: $name $version is its copy in deploy/test/charts, since $repo refused: $(grep -m1 -v '^$' "$dir.log" | cut -c1-300)" >&2
      mkdir -p "$dir" && tar -xzf "$copy" -C "$dir" && touch "$dir.copy"
      break
    fi
    [ "$wait" = last ] || sleep "$wait"
  done
  [ -d "$dir/$name" ] && printf '%s\n' "$dir/$name"
}

# copy_matches <copy.tgz>: the copy is the chart its repository served in this run, byte for byte. Passes when the
# repository refused, or when this run didn't need the chart.
copy_matches() {
  local id dir other
  id="$(basename "$1" .tgz)" dir="$tmp/charts/$(basename "$1" .tgz)" other="$tmp/charts/copy-of-$(basename "$1" .tgz)"
  [ -d "$dir" ] && [ ! -e "$dir.copy" ] || return 0
  rm -rf "$other" && mkdir -p "$other" && tar -xzf "$1" -C "$other" && diff -r "$other" "$dir" && return 0
  echo "$id.tgz isn't what the repository serves"
  return 1
}
