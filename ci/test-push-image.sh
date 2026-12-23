#!/usr/bin/env bash
# Tests the image push (ADR 0185), run by make check (the ci-tests hook): the Push step of
# .github/workflows/_build-service.yml, taken from the workflow as it is and run against a fake registry. GHCR's
# tags can be moved, so the step must never push over a tag, or hand on a digest, that isn't the image the build
# job saved.
#
# The fakes stand in for curl and docker: a registry is a folder of manifests by tag and by digest.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
workflow="$here/../.github/workflows/_build-service.yml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

for tool in yq jq tar gzip; do
  command -v "$tool" >/dev/null || { echo "test-push-image.sh: needs $tool (mise install)" >&2; exit 2; }
done

yq '.jobs.push.steps[] | select(.name == "Push") | .run' "$workflow" >"$tmp/push.sh"
[ -s "$tmp/push.sh" ] || { echo "FAIL: no Push step in _build-service.yml's push job" >&2; exit 1; }

secret=the-jobs-own-token
commit=0123456789abcdef0123456789abcdef01234567
tag=pr-7-0123456
event=pull_request
hex() { printf "$1%.0s" $(seq 64); }
ours="sha256:$(hex a)"
theirs="sha256:$(hex b)"
image_manifest() { jq -nc --arg c "$1" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json", config: {digest: $c}, layers: []}'; }
digest_of() { echo "sha256:$(sha256sum "$1" | cut -d' ' -f1)"; }

mkdir "$tmp/bin"
cat >"$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >>"$FAKE/calls"
config="" out=/dev/stdout format="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -K) config=$2; shift ;;
    -o) out=$2; shift ;;
    -w) format=$2; shift ;;
    -H | --retry | --max-time) shift ;;
    http*) url=$1 ;;
  esac
  shift
done
case "$url" in
  https://ghcr.io/token*)
    if [ -n "$config" ] && grep -q "^user = \".*:$SECRET\"$" "$config"; then echo '{"token":"ci"}'
    elif [ -e "$FAKE/public" ]; then echo '{"token":"anyone"}'
    else echo '{"errors":[{"code":"DENIED"}]}'; fi
    ;;
  https://ghcr.io/v2/levtovhaim/rarebit/game/manifests/*)
    ref=${url##*/}
    file="$FAKE/manifests/${ref//:/_}"
    status=404
    [ -e "$file" ] && status=200
    [ -e "$FAKE/status" ] && status="$(cat "$FAKE/status")"
    grep -qE 'Bearer (ci|anyone)"$' "$config" || status=401
    if [ "$status" = 200 ]; then cat "$file" >"$out"; else echo '{"errors":[]}' >"$out"; fi
    printf '%s' "${format//'%{http_code}'/$status}"
    ;;
  *) echo "fake curl: unexpected $url" >&2; exit 9 ;;
esac
FAKE
cat >"$tmp/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >>"$FAKE/calls"
case "$1" in
  login) [ "$(cat)" = "$SECRET" ] || exit 1 ;;
  tag) ;;
  push)
    digest="sha256:$(sha256sum "$FAKE/built" | cut -d' ' -f1)"
    cp "$FAKE/built" "$FAKE/manifests/${digest//:/_}"
    cp "$FAKE/built" "$FAKE/manifests/${3##*:}"
    # Another job moves the tag right after, or the registry keeps other bytes
    [ ! -e "$FAKE/moved" ] || cp "$FAKE/moved" "$FAKE/manifests/${3##*:}"
    [ ! -e "$FAKE/garbled" ] || cp "$FAKE/garbled" "$FAKE/manifests/${digest//:/_}"
    ;;
  image) echo "ghcr.io/levtovhaim/rarebit/game@sha256:$(sha256sum "$FAKE/built" | cut -d' ' -f1)" ;;
esac
FAKE
chmod +x "$tmp/bin/curl" "$tmp/bin/docker"

# new_case: a fresh fake registry and a build job's saved image, whose config is ours
new_case() {
  rm -rf "$tmp/case"
  mkdir -p "$tmp/case/fake/manifests" "$tmp/case/runner/image" "$tmp/case/tar"
  fake="$tmp/case/fake"
  jq -nc --arg c "blobs/sha256/${ours#sha256:}" '[{Config: $c}]' >"$tmp/case/tar/manifest.json"
  tar -czf "$tmp/case/runner/image/image.tar.gz" -C "$tmp/case/tar" manifest.json
  image_manifest "$ours" >"$fake/built"
  : >"$fake/calls"
}
# run_push: runs the step as GitHub does; its status in $rc, its output in $out, the digest it hands on in $handed
run_push() {
  out="$(PATH="$tmp/bin:$PATH" FAKE="$fake" SECRET="$secret" SERVICE=game GH_TOKEN="$secret" GITHUB_ACTOR=someone \
    EVENT="$event" PR_NUMBER="$([ "$event" = pull_request ] && echo 7)" COMMIT="$commit" TAG=main-fffffff \
    RUNNER_TEMP="$tmp/case/runner" GITHUB_STEP_SUMMARY="$tmp/case/summary" \
    bash --noprofile --norc -eo pipefail "$tmp/push.sh" 2>&1)"
  rc=$?
  handed="$(cat "$tmp/case/runner/digest/game" 2>/dev/null)"
  pushes="$(grep -c '^docker push' "$fake/calls")"
}
check() { # check <name> <test arguments...>
  local name=$1
  shift
  if test "$@"; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    printf 'FAIL: %s\n  status %s, %s push(es), handed on: %s\n%s\n' "$name" "$rc" "$pushes" "${handed:-nothing}" "$out" >&2
  fi
}
refused() { check "$1: refused" "$rc" -ne 0; check "$1: nothing handed on" -z "$handed"; }

new_case; run_push
check "a new tag: pushed once" "$rc $pushes" = "0 1"
check "a new tag: its own digest is handed on" "$handed" = "$tag@$(digest_of "$fake/built")"
check "a private package: a warning says so" "$(grep -c '^::warning title=A private package::' <<<"$out")" = 1
check "the token is on no command line" "$(grep -c "$secret" "$fake/calls")" = 0
check "a tag from outside the step is never used" "$(grep -c 'main-fffffff' "$fake/calls")" = 0

event=push tag=main-0123456
new_case; run_push
check "a push to main: main-<sha7>" "$rc $handed" = "0 $tag@$(digest_of "$fake/built")"
event=merge_group
new_case; run_push
refused "an event that pushes no image"
check "an event that pushes no image: nothing pushed" "$pushes" = 0
event=pull_request tag=pr-7-0123456

new_case; touch "$fake/public"; run_push
check "a public package: no warning" "$rc $(grep -c '^::warning' <<<"$out")" = "0 0"

new_case; cp "$fake/built" "$fake/manifests/$tag"; cp "$fake/built" "$fake/manifests/$(digest_of "$fake/built" | tr : _)"; run_push
check "a tag that holds this image already: kept, not pushed" "$rc $pushes $handed" = "0 0 $tag@$(digest_of "$fake/built")"

new_case; image_manifest "$theirs" >"$fake/manifests/$tag"; run_push
refused "a tag that holds another image"
check "a tag that holds another image: not pushed over" "$pushes" = 0
check "a tag that holds another image: the error says so" "$(grep -c '^::error::.* exists with other content' <<<"$out")" = 1

for status in 401 403 429 500 000; do
  new_case; echo "$status" >"$fake/status"; run_push
  refused "a registry that answers $status"
  check "a registry that answers $status: nothing pushed" "$pushes" = 0
done

new_case; image_manifest "$theirs" >"$fake/moved"; run_push
check "a tag moved right after the push: this build's digest is still the one handed on" "$rc $handed" = "0 $tag@$(digest_of "$fake/built")"

new_case; image_manifest "$theirs" >"$fake/built"; run_push
refused "a pushed image that isn't the one the build job saved"

new_case; jq -c '.layers = [{digest: "sha256:other"}]' "$fake/built" >"$fake/garbled"; run_push # the same config
refused "a digest under which the registry serves other bytes"

# An index: an image pushed with its attestations. The linux/amd64 image's config counts.
index_of() { # index_of <config>: the index on stdout, its amd64 image in the registry
  local child="$tmp/case/child.json" d
  image_manifest "$1" >"$child"
  d="$(digest_of "$child")"
  cp "$child" "$fake/manifests/${d//:/_}"
  jq -nc --arg d "$d" --arg o "sha256:$(hex c)" '{schemaVersion: 2, manifests: [
    {digest: $o, platform: {os: "unknown", architecture: "unknown"}}, {digest: $d, platform: {os: "linux", architecture: "amd64"}}]}'
}
new_case; index_of "$ours" >"$tmp/case/index"; cp "$tmp/case/index" "$fake/built"; run_push
check "an image pushed as an index: the index's digest is handed on" "$rc $handed" = "0 $tag@$(digest_of "$fake/built")"
new_case; index_of "$theirs" >"$tmp/case/index"; cp "$tmp/case/index" "$fake/built"; run_push
refused "an index whose amd64 image isn't the one the build job saved"

# An index a runtime could read another way than the check does: refused, for a tag that exists and after a push
serve_index() { # serve_index <file>: the tag holds it, and the registry has it by its digest too
  local d; d="$(digest_of "$1")"
  cp "$1" "$fake/manifests/$tag"
  cp "$1" "$fake/manifests/${d//:/_}"
}
odd_index() { # odd_index <jq filter over the index>: the index of our image, changed
  index_of "$ours" >"$tmp/case/index"
  jq -c --arg evil "sha256:$(hex d)" "$1" "$tmp/case/index" >"$tmp/case/odd"
  serve_index "$tmp/case/odd"
}
while IFS='|' read -r name filter; do
  new_case; odd_index "$filter"; run_push
  refused "a tag that holds an index with $name"
  check "a tag that holds an index with $name: because of the index" "$(grep -c "couldn't read what" <<<"$out")" = 1
  check "a tag that holds an index with $name: not pushed over" "$pushes" = 0
done <<'ODD'
a second image, spelled x86_64|.manifests |= [{digest: $evil, platform: {os: "linux", architecture: "x86_64"}}] + .
a second image for amd64|.manifests += [{digest: $evil, platform: {os: "linux", architecture: "amd64"}}]
an image with no platform|.manifests += [{digest: $evil}]
no image at all|.manifests |= map(select(.platform.os == "unknown"))
an image for another platform only|(.manifests[] | select(.platform.os == "linux") | .platform.architecture) = "arm64"
ODD
new_case; index_of "$ours" >"$tmp/case/index"; serve_index "$tmp/case/index"; run_push
check "a tag that holds this image in a plain index: kept" "$rc $pushes $handed" = "0 0 $tag@$(digest_of "$tmp/case/index")"
new_case # an index inside the index, whose own config field is ours
jq -nc --arg c "$ours" '{schemaVersion: 2, config: {digest: $c}, manifests: []}' >"$tmp/case/child.json"
d="$(digest_of "$tmp/case/child.json")"; cp "$tmp/case/child.json" "$fake/manifests/${d//:/_}"
jq -nc --arg d "$d" '{schemaVersion: 2, manifests: [{digest: $d, platform: {os: "linux", architecture: "amd64"}}]}' >"$tmp/case/outer"
serve_index "$tmp/case/outer"; run_push
refused "a tag that holds an index in an index"

echo '[{"Config": "nonsense"}]' >"$tmp/nonsense.json"
new_case; cp "$tmp/nonsense.json" "$tmp/case/tar/manifest.json"
tar -czf "$tmp/case/runner/image/image.tar.gz" -C "$tmp/case/tar" manifest.json; run_push
refused "a saved image with no config digest"

echo "push-image tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
