#!/usr/bin/env bash
# Tests the one way past the guards on infra/live's _global units (ADR 0186), run by make infra. Nothing reaches AWS:
# Terraform plans against a made-up local state, with no refresh and a provider that signs in to nothing.
#
# For each unit root.hcl's destroyable lists:
#   1. RAREBIT_DESTROY_UNIT=<unit> queues that _global unit for a destroy, and no other.
#   2. Without it, a destroy of the unit's resources is refused for each prevent_destroy in its module. With the
#      override file the unit then generates, it isn't, and what holds data is deleted with its contents. The next
#      command that doesn't name the unit takes the file away again.
# And a unit the list leaves out, the state bucket's, gets neither, even when it's named.
set -euo pipefail
shopt -s inherit_errexit

cd "$(dirname "$0")/.."
export RAREBIT_AWS_ACCOUNT_ID=000000000000 RAREBIT_ADMIN_CIDR=192.0.2.1/32 TG_NON_INTERACTIVE=true TG_LOG_LEVEL=error
unset RAREBIT_DESTROY_UNIT RAREBIT_SERVER_IP
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
init=(init -backend=false -input=false -lockfile=readonly -no-color)
die() {
  echo "test-deliberate-destroy: $*" >&2
  exit 1
}

# offline <folder>: a provider that calls nothing, and a state with one instance of each of the module's resources
offline() {
  cat >"$1/offline_override.tf" <<'TF'
provider "aws" {
  region                      = "eu-central-1"
  access_key                  = "offline"
  secret_key                  = "offline"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}
TF
  sed -n 's/^resource "\([a-z0-9_]*\)" "\([a-z0-9_]*\)" {.*/\1 \2/p' "$1"/main.tf |
    jq -Rn '{version: 4, terraform_version: "1.17.2", serial: 1, lineage: "offline", outputs: {}, resources:
      [inputs | split(" ") | {mode: "managed", type: .[0], name: .[1],
        provider: "provider[\"registry.terraform.io/hashicorp/aws\"]",
        instances: [{schema_version: 0, attributes: {id: "x"}}]}]}' >"$1/terraform.tfstate"
}

# test_unit <unit>
test_unit() {
  local unit=$1 name module guards refused queue dir rendered whole
  name="$(basename "$unit")"
  rendered="$tmp/$name.json"
  queue="$(RAREBIT_DESTROY_UNIT="$unit" terragrunt find --working-dir infra/live --as destroy | grep '^_global/')" || queue=""
  [ "$queue" = "$unit" ] || die "RAREBIT_DESTROY_UNIT=$unit queues '$queue' for a destroy, not $unit alone"
  # (Its complaint that a dependency has no outputs, with no backend, is no failure: kept for when there is one.)
  RAREBIT_DESTROY_UNIT="$unit" terragrunt render --working-dir "infra/live/$unit" --format json >"$rendered" 2>"$tmp/$name.err" ||
    die "$unit doesn't render: $(cat "$tmp/$name.err")"
  module="$(jq -r '.terraform.source' "$rendered")"
  module="infra/modules/${module##*//}"
  [ -f "$module/main.tf" ] || die "$unit: no module at $module"
  guards="$(grep -cE '^ +prevent_destroy += true' "$module"/main.tf)" || guards=0

  for dir in "$tmp/$name-named" "$tmp/$name-guarded"; do
    [ "$guards" -gt 0 ] || [ "$dir" = "$tmp/$name-named" ] || continue
    mkdir "$dir"
    cp "$module"/*.tf "$module/.terraform.lock.hcl" "$dir/"
    jq '.inputs' "$rendered" >"$dir/terraform.tfvars.json"
    offline "$dir"
    terraform -chdir="$dir" "${init[@]}" >/dev/null
  done
  # As Terragrunt generates it, or nothing when the module has no guard
  jq -r '.generate.deliberate_destroy.contents // empty' "$rendered" >"$tmp/$name-named/destroy_override.tf"

  if [ "$guards" -gt 0 ]; then
    if terraform -chdir="$tmp/$name-guarded" plan -destroy -refresh=false -input=false -no-color >"$tmp/$name-guarded.txt" 2>&1; then
      die "$unit: a destroy isn't refused without the override"
    fi
    refused="$(grep -c 'Error: Instance cannot be destroyed' "$tmp/$name-guarded.txt")" || refused=0
    [ "$refused" = "$guards" ] || die "$unit: ${guards} guards in $module, ${refused} refused: $(cat "$tmp/$name-guarded.txt")"
  fi
  terraform -chdir="$tmp/$name-named" plan -destroy -refresh=false -input=false -no-color >"$tmp/$name-named.txt" 2>&1 ||
    die "$unit: named, its destroy is still refused: $(cat "$tmp/$name-named.txt")"
  # What Terraform deletes with its contents: every bucket, repository and zone says so, as the first of the two steps
  # applies it (platform/aws-empty.sh).
  whole="$(cat "$module/main.tf" "$tmp/$name-named/destroy_override.tf" | grep -cE '^ +(force_destroy|force_delete) += true')" || whole=0
  [ "$whole" = "$(grep -cE '^resource "(aws_s3_bucket|aws_ecr_repository|aws_route53_zone)" ' "$module/main.tf")" ] ||
    die "$unit: a bucket, repository or zone would refuse to go with what it holds"
  # In the unit's working copy, the file is there while the unit is named, and only then. (init: no provider starts.)
  dir="$(terragrunt info print --working-dir "infra/live/$unit" 2>>"$tmp/$name.err" | jq -r .working_dir)" ||
    die "$unit: no working copy: $(cat "$tmp/$name.err")"
  RAREBIT_DESTROY_UNIT="$unit" terragrunt run --working-dir "infra/live/$unit" --no-auto-init -- "${init[@]}" >/dev/null
  [ "$guards" = 0 ] || [ -f "$dir/destroy_override.tf" ] || die "$unit: named, it has no override in $dir"
  terragrunt run --working-dir "infra/live/$unit" --no-auto-init -- "${init[@]}" >/dev/null
  [ ! -e "$dir/destroy_override.tf" ] || die "$unit: the override stays after the destroy no longer names the unit"
  echo "$unit: ${guards} guards refuse a destroy, and only naming the unit lifts them"
}

units="$(sed -n 's/^  destroyable *= *\[\(.*\)\]$/\1/p' infra/live/root.hcl | tr -d '" ' | tr ',' ' ')"
[ "$(wc -w <<<"$units")" -ge 1 ] || die "no destroyable units in infra/live/root.hcl"

# The state bucket: named or not, no destroy reaches it, and it generates no override.
queue="$(RAREBIT_DESTROY_UNIT=_global/bootstrap terragrunt find --working-dir infra/live --as destroy | grep '^_global/')" || queue=""
[ -z "$queue" ] || die "naming the state bucket's unit queues $queue for a destroy"
jq -e '.generate.deliberate_destroy == null and .exclude.if' \
  <<<"$(RAREBIT_DESTROY_UNIT=_global/bootstrap terragrunt render --working-dir infra/live/_global/bootstrap --format json)" >/dev/null ||
  die "the state bucket's unit can be destroyed"

pids=()
for unit in $units; do
  test_unit "$unit" &
  pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
[ "$failed" = 0 ] || exit 1
echo "no destroy reaches the state bucket's unit, even named"
