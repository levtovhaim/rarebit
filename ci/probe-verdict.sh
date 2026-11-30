#!/usr/bin/env bash
# The runner policy workflow's verdict on its probes (runner-policy.yml, the verify job), here so that
# ci/test-resolve-runners.sh can test it without GitHub. Reads the probe jobs on stdin, as a JSON array
# of the jobs API's objects (name "<class> on <os>", status, conclusion, labels, runner_name,
# runner_group_name, created_at).
#
#   EXPECTED_GROUPS  the resolver's groups output: {class: {os: runner group}}
#   WANT             how many probes there are
#   NOW              the time, in epoch seconds (default: the clock)
#   STUCK_AFTER      how long a probe may wait for a runner, in seconds (default 600)
#
# Exit 3: not settled yet, so ask again. Exit 0: every probe passed in its expected runner group. Exit 1:
# a probe failed or ran in another group, or waited longer than STUCK_AFTER with no other probe on its
# label passing: that label's fleet isn't taking jobs (docs/runbooks/ci-runner-fallback.md).
#
# A probe GitHub never started passes with a warning when another probe on the same label passed in the
# same group: the label decides where a job runs, so that probe already proves it. GitHub's own macOS
# pool left two of three probes on one label queued for 15 minutes and then dropped them (2026-11-30);
# switching fleets, the runbook's fix, can't help with that.
set -euo pipefail

: "${EXPECTED_GROUPS:?the groups output of the resolver}" "${WANT:?how many probes there are}"
now="${NOW:-$(date +%s)}"
stuck_after="${STUCK_AFTER:-600}"

probes="$(jq -c --argjson groups "$EXPECTED_GROUPS" --argjson now "$now" --argjson after "$stuck_after" '
  map(. + {
    key: ((.labels // []) | join(",")),
    expected: ((.name | split(" on ")) as [$class, $os] | $groups[$class][$os] // ""),
    ran: ((.runner_name // "") != ""),
    age: ($now - (.created_at | fromdateiso8601))
  })
  | . as $all
  | map(.key as $key | .expected as $expected | . + {
      # Another probe on this label that passed in this group.
      proof: (first($all[] | select(.ran and .key == $key and .status == "completed"
                and .conclusion == "success" and .runner_group_name == $expected) | .name) // ""),
      # One that got a runner and is still going, so it may yet prove the label.
      running: any($all[]; .ran and .key == $key and .status != "completed")
    })
  | map(. + {
      overdue: ((.ran | not) and .status != "completed" and .age > $after),
      dropped: ((.ran | not) and .status == "completed")
    })
  | map(. + {covered: ((.overdue or .dropped) and .proof != "")})
')"

stuck="$(jq -r '[.[] | select(.overdue and .proof == "" and (.running | not)) | .name] | join(", ")' <<<"$probes")"
if [ -n "$stuck" ]; then
  echo "::error::still queued after $((stuck_after / 60)) minutes, and no other probe passed on their label, so their fleet isn't taking jobs: $stuck (docs/runbooks/ci-runner-fallback.md)"
  exit 1
fi
if [ "$(jq length <<<"$probes")" -lt "$WANT" ] ||
  jq -e 'any(.[]; .status != "completed" and (.covered | not))' <<<"$probes" >/dev/null; then
  exit 3
fi

summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
{
  echo "| probe | result | runner group | expected | runner |"
  echo "|---|---|---|---|---|"
} >>"$summary"
fail=0
# \x1f between fields: read would merge the empty fields of a tab-separated line.
while IFS=$'\x1f' read -r name conclusion group expected runner covered proof key; do
  if [ "$covered" = true ]; then
    echo "| $name | not started by GitHub | | $expected | $proof passed on $key |" >>"$summary"
    echo "::warning::$name: GitHub never gave it a runner on $key; $proof passed on that label in '$expected'"
  else
    echo "| $name | $conclusion | $group | $expected | $runner |" >>"$summary"
    if [ "$conclusion" != success ] || [ "$group" != "$expected" ]; then
      echo "::error::$name: $conclusion in runner group '$group', expected '$expected'"
      fail=1
    fi
  fi
done < <(jq -r '.[] | [.name, (.conclusion // "none"), (.runner_group_name // ""), .expected,
  (.runner_name // ""), (.covered | tostring), .proof, .key] | join("\u001f")' <<<"$probes")
exit "$fail"
