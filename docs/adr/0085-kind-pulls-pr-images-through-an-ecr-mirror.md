# 0085. On kind, previews pull CI's images from ECR through a local mirror that holds a 12-hour token

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- kind runs images built from the checkout, from a local registry (ADR 0052). A preview runs its pull request's images, which only CI builds and pushes, to ECR (ADRs 0061, 0082).
- ECR wants a token, valid 12 hours, from `aws ecr get-login-password`. kind's nodes have no AWS credentials, and a preview's namespace is created by Argo CD, so it can't be handed a pull secret ahead of time.
- The operator's machine has an AWS session (`aws login`, ADR 0002).

## Decision

- **`make kind-up` starts a second registry container, `kind-ecr-mirror`**, the same `registry` image as the local one, in proxy mode: it pulls from the account's ECR host with a token from `aws ecr get-login-password`, and caches what it pulled.
- **Each node's containerd sends pulls for the ECR host to the mirror** (`/etc/containerd/certs.d/<host>/hosts.toml`), so pods name the real ECR image, by digest, as they would in AWS.
- **The token reaches the container through a file only the user can read,** deleted at once, never the command line. It lasts 12 hours; `make kind-up` again renews it. This reads from AWS and changes nothing there.
- **Previews are on when the previews App's settings are set** (ADR 0083) and AWS answers; otherwise kind comes up as before, without previews. `KIND_PREVIEWS=off` skips them.

## Alternatives considered

| Option | Why not |
|---|---|
| A pull secret in each preview namespace | Argo CD creates the namespace; something would have to copy a renewed secret into each one |
| AWS credentials on the nodes, with the kubelet's ECR credential provider | Long-lived keys on the nodes, or the operator's session inside containers |
| Build the pull request's images locally for kind | Not what the pull request's CI built and scanned: the preview would test something else |
| An IAM user with a pull-only key for kind | A static key (rule 5) |

## Consequences

- **Good:**
  - kind's previews run exactly CI's images, by digest;
  - nothing in the cluster holds an AWS credential.
- **Bad / risks:**
  - **The token is the operator's,** with the operator's ECR rights, in a local container for 12 hours: the mirror only pulls, but the token in its settings could push. A pull-only role for it is a follow-up.
  - After 12 hours, new previews fail to pull until `make kind-up` runs again.
- **Follow-ups:** a pull-only role the operator assumes for the mirror's token.

## How we'll know it was right

- A preview's pods on kind pull `<account>.dkr.ecr.eu-central-1.amazonaws.com/rarebit/pr/<service>@sha256:…` and start.
