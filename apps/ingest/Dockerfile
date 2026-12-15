# The ingest image, made by plat new-service (ADR 0102). Build it from the repo root with
# `make ingest-image` (needs BuildKit: the build context is limited by Dockerfile.dockerignore next to
# this file).
#
# The contract, checked by `make ingest-image-smoke`:
#   - runs as a numeric non-root user, works on a read-only root filesystem, has no shell;
#   - /ingest is the entrypoint, in exec form, so it receives SIGTERM as PID 1; serving is the default;
#   - `ingest version` prints the git SHA passed in the GIT_SHA build arg;
#   - no file in the image is world-writable, setuid or setgid, and it's at most 30 MB unpacked.

# ---- Build stage: a static Go binary ----------------------------------------------------------------

# The validator's builder (apps/validator/Dockerfile), by the same digest.
FROM golang:1.27.4-trixie@sha256:f18c3d73a184fb0582828510722e723b63a93f7188d11dd223d9be6f6880e65d AS build

# Modules before the source, so this layer is reused until go.mod or go.sum changes. This is the only step
# with network access.
WORKDIR /src/apps/ingest
COPY apps/ingest/go.mod apps/ingest/go.sum ./
RUN go mod download

COPY apps/ingest/*.go ./
# The commit: 7 hex characters, with -dirty when the tree had uncommitted changes. Checked, because it goes
# into the linker flags. No cgo: the binary needs no C library, so the runtime image has none.
ARG GIT_SHA
ENV CGO_ENABLED=0
RUN --network=none { expr "$GIT_SHA" : '[0-9a-f]\{7\}$' >/dev/null \
        || expr "$GIT_SHA" : '[0-9a-f]\{7\}-dirty$' >/dev/null \
        || { echo "GIT_SHA must be 7 hex characters, optionally with -dirty; got '$GIT_SHA'" >&2; exit 1; }; } \
    && go build -trimpath -ldflags "-s -w -X main.version=${GIT_SHA}" -o /out/ingest .

# ---- Runtime stage: the binary, nothing else ----------------------------------------------------------

# distroless static: CA certificates, tzdata and /etc/passwd; no libc, no shell, no package manager. This
# build: 2026-11-22.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

ARG GIT_SHA
LABEL org.opencontainers.image.source="https://github.com/levtovhaim/rarebit" \
      org.opencontainers.image.description="Rarebit ingest: Reads the game's scored answers from the Redis stream and stores them in Postgres, with no room, player or address, for the rarity job." \
      org.opencontainers.image.revision="${GIT_SHA}"

COPY --from=build /out/ingest /ingest

# Numeric, so Kubernetes can check runAsNonRoot without looking the name up.
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/ingest"]
