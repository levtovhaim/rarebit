# 0117. Every path but the promotion's image pins has a code owner, and main requires a code owner's review but no approval of the last push

- **Status:** accepted
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- Agents publish pull requests through their own GitHub App, whose token can write contents, so it could merge a green pull request (ADR 0090). A person's approval closes that.
- On 2026-12-02 the `main` ruleset began to require two things, with zero required approvals: a code owner's review, and approval of the most recent push by someone other than its pusher.
- Promotions are meant to merge by themselves: they change only `image-tags.yaml` files, which have no code owner (ADR 0084).
- **The first promotion after the change stayed blocked:** #251 had `ci-ok` green and auto-merge on, and didn't merge, while those before it merged in about 90 seconds. Nobody owns its files, so the code-owner rule shouldn't hold it. The rule on the last push applies to every pull request whatever it changes, so it's the likely cause. The ruleset's history shows that only these two settings changed.
- Without the last-push rule, paths with no owner (`apps/`, `native/`, `data/`, most of `docs/`) would merge again without a person, an agent's pull request included.

## Decision

- **Every path has a code owner.** `.github/CODEOWNERS` starts with a catch-all, `* @haimlevtov`. The last matching pattern wins, so `deploy/envs/**/image-tags.yaml` stays the only path without one, and `deploy/envs/*/platform/` keeps its owner.
- **The `main` ruleset keeps:** a green `ci-ok`, a pull request, a code owner's review, approvals dismissed by a new push, and resolved threads. Zero required approvals stays.
- **`require_last_push_approval` is off.** It's a repository setting: a person changes it, after the catch-all is on `main`, so no path is ever without either rule.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the last-push rule; a person approves each promotion | Every main build would wait on a person, which ADR 0084 exists to avoid |
| The promoter App as a bypass actor | A bypass covers every rule, `ci-ok` included, so the lane's own guard could be skipped |
| Turn the last-push rule off and add no catch-all | An agent's pull request on an unowned path could merge without a person |
| Name each remaining folder instead of a catch-all | A new top-level folder would start without an owner |

## Consequences

- **Good:**
  - promotions should merge by themselves again, and every other pull request needs the owner's approval or the owner's own bypass;
  - a new folder is owned from its first commit.
- **Bad / risks:**
  - **The owner's own pull requests can't be approved by their author,** so they merge through the admin bypass, and auto-merge doesn't work for them. The bypass also skips `ci-ok`, so it's used only after `ci-ok` is green: a rule for people, not a check.
  - **The image pins have no owner for any identity.** A token that writes contents could open a pull request that changes only them and merge it on a green `ci-ok`. The deploy check accepts only main builds by digest, so the worst case is an environment moved to another main build. `plat` refuses to publish an agent's commit under `deploy/envs/`.
  - **Every bot pull request waits for the owner** (Renovate's, the content agents').
- **Follow-ups:** none.

## How we'll know it was right

- With the setting off, #251 merges by itself, and a pull request on an owned path without an approval stays blocked (#250). If the second one doesn't hold, the setting goes back on.
- No promotion waits for a person, and no agent's pull request merges without one.
