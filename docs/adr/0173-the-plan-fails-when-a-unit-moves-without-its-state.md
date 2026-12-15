# 0173. The plan fails when a unit moves without its state

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

## Context

A unit's state key is its path (`infra/live/root.hcl`: `<path>/terraform.tfstate`). A pull request that moves or renames a unit directory without moving its state gives the unit an empty state at its new key: its plan wants to create every resource again, while the real ones stay under the old key, which nothing manages anymore. Applied, that means duplicates, or name clashes halfway through an apply. The runbook has the move ([terraform-state.md](../runbooks/terraform-state.md) → Move or rename a unit: pull the state, move the directory, push the state), but nothing caught a pull request that skipped it: the plan comment showed "N to add" like for any new unit (issue #62).

From a plan alone, a moved unit and a new unit look the same: both plan to create everything on an empty state. What tells them apart is the old unit: a move removes a unit whose state still holds resources.

## Decision

The plan job (`.github/workflows/_tf-plan.yml`) runs `ci/tf-plan-moved-units.sh` after the plans, and the job fails, with the reason at the top of the plan comment, when one pull request does both:

- **adds a unit that plans to create everything on an empty state:** its plan's prior state holds no managed resource (data sources don't count), and it creates at least one;
- **removes a unit whose state still holds managed resources** (in the root module or any module), read with `terragrunt show -json` in the base branch's copy of that unit, under the same read-only role (`gha-tf-plan`, ADR 0038).

It passes after the runbook's move (the new unit plans `No changes`, or only the pull request's own changes on top), a move done with `import` blocks (the plan imports, it creates nothing), a move of a unit whose resources are all destroyed (prod while it's down), a new unit in a pull request that removes none, and a removed unit with nothing added. The check fails closed ("couldn't tell") when a removed unit's state can't be read or isn't one `terraform show -json` document, when a plan isn't one, and when no units are listed on either side. Units with private state aren't planned and their state can't be read (ADR 0042): when one is added or removed in a pull request that both adds and removes units, the comment asks to check by hand, and the job doesn't fail on it. A removed unit counts as private by the base's list, the one the role's deny was applied from, not the pull request's.

It catches a mistake. Like the plans themselves (ADR 0062), it runs in a job the pull request's author controls, so a hostile pull request can switch it off; review is the control for that.

## Alternatives considered

- **Fail whenever a unit plans to create everything:** a new unit does that by design, and while prod is down every prod unit does it too, on the state the teardown emptied. It would fail every new unit, and every infra pull request while prod is down.
- **Match the added unit with the removed one** (same module source, same resource addresses): more precise, but a rename often comes with other changes, and the guard only needs to know that resources would be left behind. Both lists are named in the comment.
- **Keep a list of units that must have state:** one more file to keep in step with `infra/live`, and still wrong for prod's units while prod is down.
- **Read the old key from the state bucket directly:** it needs the bucket's name and key layout in the script; Terragrunt in the base's copy reads it exactly as an apply would.

## Consequences

- A move must go in its own pull request with the state moved first, as the runbook says: then the new unit plans `No changes` and the check passes.
- The plan job checks out the base branch's `infra/` too (`.base`, sparse, with the two `deploy/` paths units read), and reads a removed unit's state only when the pull request also adds a unit that plans to create everything; any other pull request reads no extra state.
- A move of a private-state unit is checked by hand, from the comment's note.
- A unit moved together with destroying its resources (state emptied first) isn't flagged: nothing is left behind.
- A unit can still move out of sight if the pull request that removes it is merged apart from the one that adds it; the second's plan then looks like a new unit. The runbook's move keeps both in one pull request.

## How we'll know it was right

- `ci/test-tf-plan-moved-units.sh` (run by `make check`): a move without the state fails; the runbook's move, `import` blocks, a destroyed unit and a new unit pass; private units pass with a note to check by hand; an unreadable, empty or two-document old state, a two-document plan and an empty unit list fail closed. Each of its checks has a control (a broken copy of the script that a test catches).
- A real plan JSON from Terraform (an empty state with a data source, resources in a module) gives the counts the script expects.
- The first pull request that moves a unit: its plan comment names both units and the job fails until the state is moved.
