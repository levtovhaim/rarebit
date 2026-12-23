#!/usr/bin/env bash
# Tests what ci/promote.sh checks before it touches GitHub (ADR 0185), run by make check (the ci-tests hook): it pins
# a digest only when main's tag names it in the registry. The digests reach it as artifacts, which any job of the run
# can replace. curl and gh are fakes; gh only records that the script got past its checks, and stops it there.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

for tool in yq jq git; do
  command -v "$tool" >/dev/null || { echo "test-promote.sh: needs $tool (mise install)" >&2; exit 2; }
done

secret=the-jobs-own-token
sha=0123456789abcdef0123456789abcdef01234567
repo="$tmp/repo"
mkdir -p "$repo/ci" "$repo"/deploy/apps/{game,web} "$repo"/deploy/envs/{prod,kind,preview} "$tmp/bin" "$tmp/fake"
cp "$here/promote.sh" "$here/promotion-guard.sh" "$repo/ci/"
echo 'image: {repository: rarebit/game}' >"$repo/deploy/apps/game/values.yaml"
echo 'image: {repository: rarebit/web}' >"$repo/deploy/apps/web/values.yaml"
git -C "$repo" init -q

for image in game web; do echo "{\"image\": \"$image\"}" >"$tmp/fake/$image"; done
digest_of() { echo "sha256:$(sha256sum "$tmp/fake/$1" | cut -d' ' -f1)"; }

cat >"$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >>"$FAKE/calls"
config="" out=/dev/stdout url="${*: -1}"
while [ $# -gt 0 ]; do
  case "$1" in -K) config=$2 ;; -o) out=$2 ;; esac
  shift
done
case "$url" in
  https://ghcr.io/token*) grep -q ":$SECRET\"$" "$config" && echo '{"token":"ci"}' || echo '{}' ;;
  https://ghcr.io/v2/levtovhaim/rarebit/*/manifests/main-0123456)
    image=${url#*rarebit/}
    grep -q 'Bearer ci"$' "$config" || { printf 401; exit 0; }
    [ -e "$FAKE/${image%%/*}" ] || { printf 404; exit 0; }
    cat "$FAKE/${image%%/*}" >"$out"
    printf 200
    ;;
  *) echo "fake curl: unexpected $url" >&2; exit 9 ;;
esac
FAKE
cat >"$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
echo "gh $*" >>"$FAKE/calls"
exit 1
FAKE
chmod +x "$tmp/bin/curl" "$tmp/bin/gh"

digests() { # digests <game's> <web's>: what the push jobs left
  rm -rf "$tmp/digests"
  mkdir "$tmp/digests"
  echo "main-0123456@$1" >"$tmp/digests/game"
  echo "main-0123456@$2" >"$tmp/digests/web"
}
# check <name> <yes or no: it goes on to GitHub> <text its output must hold>
check() {
  local out went=no
  : >"$tmp/fake/calls"
  out="$(cd "$repo" && PATH="$tmp/bin:$PATH" FAKE="$tmp/fake" SECRET="$secret" GH_TOKEN=app REGISTRY_TOKEN="${token-$secret}" \
    GITHUB_REPOSITORY=levtovhaim/rarebit GITHUB_ACTOR=someone PROMOTER_LOGIN='promoter[bot]' MAIN_SHA="$sha" \
    bash ci/promote.sh "$tmp/digests" 2>&1)"
  grep -q '^gh ' "$tmp/fake/calls" && went=yes
  if [ "$went" = "$2" ] && grep -qF -- "$3" <<<"$out" && ! grep -q "$secret" "$tmp/fake/calls"; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    printf 'FAIL: %s: went on to GitHub: %s, want %s with "%s"\n%s\n' "$1" "$went" "$2" "$3" "$out" >&2
  fi
}

digests "$(digest_of game)" "$(digest_of web)"
check "digests that main's tags name" yes ""
digests "sha256:$(printf 'b%.0s' $(seq 64))" "$(digest_of web)"
check "a digest file replaced with another image's" no "the digest file was replaced, or the tag was moved"
digests "$(digest_of web)" "$(digest_of web)"
check "one service's digest given for another" no "game: main-0123456 is $(digest_of game) in the registry"
digests "$(digest_of game)" "$(digest_of web)"
token=wrong check "a token that can't read the package" no "the registry answered 401"
rm "$tmp/fake/web"
check "an image that isn't in the registry" no "web: main-0123456 is nothing (the registry answered 404)"

echo "promote tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
