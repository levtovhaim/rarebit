#!/usr/bin/env bash
# The previews' janitor (ADR 0081), from .github/workflows/previews.yml. Argo CD ends a preview by itself when its
# pull request closes or loses the label preview (deploy/argocd/apps/previews.yaml); this keeps git and GitHub
# tidy around it.
#
#   bash ci/preview-janitor.sh closed <number>   a pull request closed: its state file leaves the previews branch
#   bash ci/preview-janitor.sh sweep             every state file whose pull request isn't open leaves, and an
#                                                open pull request labeled preview with no update for IDLE_HOURS
#                                                (default 48) loses the label, which ends its preview
#
# Environment: GH_TOKEN (contents and pull requests, write), GITHUB_REPOSITORY.
set -euo pipefail

die() {
  printf 'preview-janitor: %s\n' "$*" >&2
  exit 2
}

[[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY isn't owner/name"
repo=$GITHUB_REPOSITORY
branch=previews
idle_hours=${IDLE_HOURS:-48}
[[ $idle_hours =~ ^[1-9][0-9]*$ ]] || die "IDLE_HOURS isn't a number of hours"

# drop_state <number>: deletes pr-<number>.yaml from the previews branch, if it's there
drop_state() {
  local n=$1 blob
  blob="$(gh api "repos/$repo/contents/pr-$n.yaml?ref=$branch" --jq .sha 2>/dev/null)" || return 0
  jq -n --arg m "chore: preview of #$n ended" --arg s "$blob" --arg b "$branch" '{message: $m, sha: $s, branch: $b}' |
    gh api -X DELETE "repos/$repo/contents/pr-$n.yaml" --input - --silent
  printf 'preview-janitor: dropped the state of #%s\n' "$n"
}

case "${1:-}" in
  closed)
    [[ ${2:-} =~ ^[1-9][0-9]{0,6}$ ]] || die "usage: bash ci/preview-janitor.sh closed <number>"
    drop_state "$2"
    ;;
  sweep)
    [ $# -eq 1 ] || die "usage: bash ci/preview-janitor.sh sweep"
    if gh api "repos/$repo/branches/$branch" --silent 2>/dev/null; then
      while IFS= read -r n; do
        [ "$(gh api "repos/$repo/pulls/$n" --jq .state)" = open ] || drop_state "$n"
      done < <(gh api "repos/$repo/contents?ref=$branch" --jq '.[].name | select(test("^pr-[0-9]+\\.yaml$")) | ltrimstr("pr-") | rtrimstr(".yaml")')
    fi
    cutoff="$(date -u -d "-$idle_hours hours" +%Y-%m-%dT%H:%M:%SZ)"
    while IFS= read -r n; do
      gh api -X DELETE "repos/$repo/issues/$n/labels/preview" --silent
      jq -n --arg h "$idle_hours" '{body: ("No update for \($h) hours, so the preview has ended (label preview removed). Add the label and push to bring it back.")}' |
        gh api "repos/$repo/issues/$n/comments" --input - --silent
      printf 'preview-janitor: #%s idle since before %s: label removed\n' "$n" "$cutoff"
    done < <(gh api --paginate "repos/$repo/issues?labels=preview&state=open&per_page=100" \
      --jq ".[] | select(.pull_request) | select(.updated_at < \"$cutoff\") | .number")
    ;;
  *) die "usage: bash ci/preview-janitor.sh closed <number> | sweep" ;;
esac
