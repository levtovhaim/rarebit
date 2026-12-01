#!/usr/bin/env bash
# The runner policy workflow's verdict on its probes (runner-policy.yml, the verify job), here so that
# ci/test-resolve-runners.sh can test it without GitHub. Reads the probe jobs on stdin, as a JSON array
# of the jobs API's objects (name "<class> on <os>", status, conclusion, labels, runner_name,
# runner_group_name, created_at).
#
#   EXPECTED_GROUPS  the groups output of the resolver: {class: {os: runner group}}
#   WANT             how many probes there are
#   NOW              the time, in epoch seconds (default: the clock)
#   STUCK_AFTER      how long a probe may wait for a runner, in seconds (default 600)
#
# Exit 75: not settled yet, so ask again (not 3, which is jq's own exit for a broken program). Exit 0:
# every probe passed in its expected runner group. Exit 1: a probe failed or ran in another group, or
# waited longer than STUCK_AFTER with no other probe passing on its label, so that label's fleet isn't
# taking jobs (docs/runbooks/ci-runner-fallback.md); or the input is broken.
#
# A probe GitHub dropped (cancelled it without ever giving it a runner) passes with a warning when
# another probe on the same label passed in the same group: the label decides where a job runs, so that
# probe already proves it (ADR 0067). A probe still queued is waited for, never assumed: a runner that
# takes it late is still checked. GitHub's own macOS pool left two of three probes on one label queued
# and dropped them at 15 minutes (2026-11-30); switching fleets, the runbook's fix, can't help with that.
set -euo pipefail

: "${EXPECTED_GROUPS:?the groups output of the resolver}" "${WANT:?how many probes there are}"
[[ $WANT =~ ^[1-9][0-9]*$ ]] || { echo "::error::WANT must be a positive whole number, not '$WANT'"; exit 1; }
now="${NOW:-$(date +%s)}"
stuck_after="${STUCK_AFTER:-600}"

input="$(cat)"
jq -e 'type == "array"' <<<"$input" >/dev/null 2>&1 || { echo "::error::the probe jobs aren't a JSON array"; exit 1; }

probes="$(jq -c --argjson groups "$EXPECTED_GROUPS" --argjson now "$now" --argjson after "$stuck_after" '
  map(. + {
    key: ((.labels // []) | join(",")),
    expected: ((.name | split(" on ")) as [$class, $os] | ($groups[$class] // {})[$os // ""] // ""),
    ran: ((.runner_name // "") != ""),
    age: ($now - (.created_at | fromdateiso8601))
  })
  | . as $all
  | map(.key as $key | .expected as $expected | . + {
      # Another probe on this label that passed in this group.
      proof: (first($all[] | select(.ran and .key == $key and .status == "completed"
                and .conclusion == "success" and .runner_group_name == $expected and $expected != "") | .name) // ""),
      # One that got a runner and is still going, so it may yet prove the label.
      running: any($all[]; .ran and .key == $key and .status != "completed")
    })
  | map(. + {
      overdue: ((.ran | not) and .status != "completed" and .age > $after),
      # Cancelled by GitHub with no runner: final, and never a success.
      dropped: ((.ran | not) and .status == "completed" and .conclusion != "success")
    })
  | map(. + {covered: (.dropped and .proof != "")})
  | map(. + {verdict: (
      if .covered then "covered"
      elif .expected != "" and .status == "completed" and .conclusion == "success"
        and .runner_group_name == .expected then "ok"
      else "bad" end)})
' <<<"$input")"

stuck="$(jq -r '[.[] | select(.overdue and .proof == "" and (.running | not)) | .name] | join(", ")' <<<"$probes")"
if [ -n "$stuck" ]; then
  echo "::error::still queued after $((stuck_after / 60)) minutes, and no other probe passed on their label, so their fleet isn't taking jobs: $stuck (docs/runbooks/ci-runner-fallback.md)"
  exit 1
fi
count="$(jq length <<<"$probes")"
if [ "$count" -lt "$WANT" ] || jq -e 'any(.[]; .status != "completed")' <<<"$probes" >/dev/null; then
  exit 75
fi

summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
{
  echo "| probe | result | runner group | expected | runner |"
  echo "|---|---|---|---|---|"
} >>"$summary"
fail=0
rows=0
# One line per probe, fields split by \x1f; jq decides each probe, every field loses its control
# characters (a runner's name is whatever its owner registered), and the runner's name comes last.
while IFS=$'\x1f' read -r verdict name conclusion group expected proof key runner; do
  rows=$((rows + 1))
  case "$verdict" in
    covered)
      echo "| $name | dropped by GitHub | | $expected | $proof passed on $key |" >>"$summary"
      echo "::warning::$name: GitHub dropped it without a runner on $key; $proof passed on that label in '$expected'"
      ;;
    ok)
      echo "| $name | $conclusion | $group | $expected | $runner |" >>"$summary"
      ;;
    *)
      echo "| $name | $conclusion | $group | $expected | $runner |" >>"$summary"
      echo "::error::$name: $conclusion in runner group '$group', expected '${expected:-no group: not in the policy}'"
      fail=1
      ;;
  esac
done < <(jq -r 'def clean: tostring | gsub("[[:cntrl:]]"; "?");
  .[] | [.verdict, .name, (.conclusion // "none"), (.runner_group_name // ""), .expected, .proof, .key,
    (.runner_name // "")] | map(clean) | join("\u001f")' <<<"$probes")
if [ "$rows" -ne "$count" ]; then
  echo "::error::checked $rows of $count probes"
  exit 1
fi
exit "$fail"
