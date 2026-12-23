#!/usr/bin/env bash
# Tests for deploy/check-images.sh (ADR 0185), run by make check (the ci-tests hook): an environment's images count
# only when each is pinned by digest and anyone can pull it. A fake curl stands in for the registry.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../deploy/check-images.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

for tool in yq jq; do
  command -v "$tool" >/dev/null || { echo "test-check-images.sh: needs $tool (mise install)" >&2; exit 2; }
done

# A repository with two services on one image, as the validator and its migrate Job, and an upstream one
repo="$tmp/repo"
mkdir -p "$repo/ci" "$repo"/deploy/apps/{game,validator,validator-migrate,redis} "$repo"/deploy/envs/prod/{game,validator,validator-migrate}
cp "$here/services.sh" "$repo/ci/"
echo 'image: {repository: rarebit/game}' >"$repo/deploy/apps/game/values.yaml"
echo 'image: {repository: rarebit/validator}' | tee "$repo/deploy/apps/validator/values.yaml" >"$repo/deploy/apps/validator-migrate/values.yaml"
echo 'image: {registry: public.ecr.aws, repository: docker/library/redis}' >"$repo/deploy/apps/redis/values.yaml"
digest="sha256:$(printf 'a%.0s' $(seq 64))"
pin() { printf '# a comment\nimage:\n  tag: %s\n' "$2" >"$repo/deploy/envs/prod/$1/image-tags.yaml"; }
pins() { pin game "main-0123456@$digest"; pin validator "main-0123456@$digest"; pin validator-migrate "main-0123456@$digest"; }

mkdir "$tmp/bin"
cat >"$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
url="${*: -1}"
case "$url" in
  *"/token?"*"rarebit/$PRIVATE:"*) echo '{"errors":[{"code":"DENIED"}]}' ;;
  *"/token?"*) echo '{"token":"anyone"}' ;;
  *"/rarebit/$GONE/manifests/"*) printf 404 ;;
  */manifests/sha256:*) [[ $* == *"Bearer anyone"* ]] && printf 200 || printf 401 ;;
  *) exit 9 ;;
esac
FAKE
chmod +x "$tmp/bin/curl"

# check <name> <expected exit> <text its output must hold> <VAR=value...>
check() {
  local name=$1 want=$2 text=$3 out rc=0
  shift 3
  out="$(env PATH="$tmp/bin:$PATH" RAREBIT_REPO_ROOT="$repo" PRIVATE=none GONE=none "$@" bash "$script" "${environment:-prod}" 2>&1)" || rc=$?
  if [ "$rc" = "$want" ] && grep -qF -- "$text" <<<"$out"; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    printf 'FAIL: %s: exit %s, want %s with "%s"\n%s\n' "$name" "$rc" "$want" "$text" "$out" >&2
  fi
}

pins
check "every image public and there" 0 "validator-migrate: rarebit/validator:main-0123456@$digest"
check "a private package" 1 "game: ghcr.io/levtovhaim/rarebit/game gives no access without a login" PRIVATE=game
check "a digest the registry no longer has" 1 "ghcr.io/levtovhaim/rarebit/validator@$digest isn't there (HTTP 404)" GONE=validator
check "one image missing: the others are still listed" 1 "game: rarebit/game:main-0123456" GONE=validator
pin game "main-0123456"
check "a tag without a digest" 1 "game: deploy/envs/prod/game/image-tags.yaml pins no main-<sha7>@sha256 image"
pin game "pr-1-0123456@$digest"
check "a pull request's image" 1 "pins no main-<sha7>@sha256 image"
rm "$repo/deploy/envs/prod/game/image-tags.yaml"
check "a service with no pin yet" 1 "merge its promotion first"
environment=nowhere check "an environment that doesn't exist" 2 "no environment 'nowhere'"

echo "check-images tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
