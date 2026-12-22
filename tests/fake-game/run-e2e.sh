#!/usr/bin/env bash
# The browser tests (tests/e2e) against the fake game (this folder), on the machine it runs on: builds the web
# UI, starts the fake on E2E_FAKE_PORT with short games, plays the suite with E2E_TARGET=fake, stops the fake.
# The e2e-fake check runs it on Linux, Windows (Git Bash) and macOS (ADR 0120); `make e2e-fake` runs it locally.
# Nothing here needs Docker, Redis, Postgres or the validator, and the fake holds no secret.
#
# Environment:
#   E2E_FAKE_PORT     the fake's port on 127.0.0.1 (default 8081)
#   E2E_PROJECTS      the suite's projects, separated by spaces (default: chromium firefox webkit)
#   E2E_ROUND_SECONDS a round's length, 3 to 14 (default 5, the stack's; CI's Windows runner plays 8)
#   E2E_BROWSER_DEPS  --with-deps to install the browsers' system libraries too (Linux CI; uses sudo)
#   RUNNER_TEMP       set in CI: the browsers go to the job's own temporary folder, as in `make e2e`, and on
#                     Windows (RUNNER_OS) their profiles too
#
# Prints the machine (cores, memory, disk), each phase's seconds and the whole machine's peak memory in use.
set -euo pipefail

die() {
  printf 'e2e-fake: %s\n' "$*" >&2
  exit 1
}

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

port="${E2E_FAKE_PORT:-8081}"
[[ $port =~ ^[0-9]{4,5}$ ]] && [ "$port" -ge 1024 ] && [ "$port" -le 65535 ] || die "E2E_FAKE_PORT must be a port from 1024 to 65535"
read -ra projects <<<"${E2E_PROJECTS:-chromium firefox webkit}"
[ "${#projects[@]}" -gt 0 ] || die "E2E_PROJECTS names no project"
for p in "${projects[@]}"; do
  case "$p" in chromium | firefox | webkit) ;; *) die "E2E_PROJECTS: unknown project '$p' (chromium, firefox, webkit)" ;; esac
done
# Over 14, a round's last five seconds come later than motion.spec.ts waits for them.
round_seconds="${E2E_ROUND_SECONDS:-5}"
[[ $round_seconds =~ ^([3-9]|1[0-4])$ ]] || die "E2E_ROUND_SECONDS must be a number of seconds from 3 to 14"
deps=()
case "${E2E_BROWSER_DEPS:-}" in
  "") ;;
  --with-deps) deps=(--with-deps) ;;
  *) die "E2E_BROWSER_DEPS must be empty or --with-deps" ;;
esac
if [ -n "${RUNNER_TEMP:-}" ]; then
  export PLAYWRIGHT_BROWSERS_PATH="$RUNNER_TEMP/ms-playwright"
  if [ "${RUNNER_OS:-}" = Windows ]; then
    # The browsers' profiles too: GitHub's Windows runner has %TEMP% on C:, the system's disk, and the job's
    # folder on D:. A new Firefox writes about 95 MB of profile, and when Windows itself keeps C: busy in the
    # same seconds, the pages stand still (docs/runbooks/e2e.md, "Slow machine").
    mkdir -p "$RUNNER_TEMP/tmp"
    TEMP="$(cygpath -w "$RUNNER_TEMP/tmp")"
    export TEMP TMP="$TEMP"
  fi
fi

tmp="$(mktemp -d)"
fake=""
sampler=""
# shellcheck disable=SC2329 # called by the EXIT trap below
stop() {
  local pid
  for pid in ${fake:+"$fake"} ${sampler:+"$sampler"}; do
    if [ -f "/proc/$pid/winpid" ]; then
      # Git Bash: kill can't signal a native Windows process; end it, and anything it started, by its Windows id.
      taskkill //F //T //PID "$(cat "/proc/$pid/winpid")" >/dev/null 2>&1 || true
    else
      kill "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$tmp"
}
trap stop EXIT

phase() {
  printf '\n== %s (%s s so far)\n' "$1" "$SECONDS"
}

# The whole machine's memory in use (total minus available), sampled every second, highest kept. On Linux
# and Windows "available" includes what the OS can reclaim; macOS's free pages count less, so it reads high.
node -e '
  const os = require("node:os"), fs = require("node:fs");
  let peak = 0;
  const sample = () => {
    const used = os.totalmem() - os.freemem();
    if (used > peak) { peak = used; fs.writeFileSync(process.argv[1], String(peak)); }
  };
  sample();
  setInterval(sample, 1000);
' "$tmp/peak" &
sampler=$!

phase "the machine"
# shellcheck disable=SC2016 # JavaScript template literals, not shell expansions
node -e '
  const os = require("node:os");
  const gb = (b) => (b / 2 ** 30).toFixed(1);
  console.log(`${os.type()} ${os.release()} ${os.arch()}, ${os.cpus().length} cores (${os.cpus()[0].model.trim()}), ` +
    `${gb(os.totalmem())} GB of memory, ${gb(os.freemem())} GB available; Node ${process.version}`);
'
df -h . | tail -n 1

phase "build the web UI (apps/web)"
(cd apps/web && npm ci --no-fund && npm run build)
[ -f apps/web/dist/index.html ] || die "the web UI build left no apps/web/dist/index.html"

phase "install the fake (tests/fake-game) and the suite (tests/e2e)"
(cd tests/fake-game && npm ci --no-fund)
(cd tests/e2e && npm ci --ignore-scripts --no-fund && npm run typecheck)
# ${deps[@]+...}: an empty array is "unbound" to set -u in bash before 4.4, macOS's /bin/bash among them
(cd tests/e2e && npx --no-install playwright install ${deps[@]+"${deps[@]}"} "${projects[@]}")

phase "start the fake on 127.0.0.1:$port"
# Short games, as in the stack's e2e run (ADR 0119): two rounds, of 5 seconds unless the machine needs longer.
node tests/fake-game/server.mjs --port "$port" --web apps/web/dist --round-seconds "$round_seconds" --rounds 2 >"$tmp/fake.log" 2>&1 &
fake=$!
ready=no
for _ in $(seq 1 60); do
  if curl -fsS --max-time 2 "http://127.0.0.1:$port/readyz" >/dev/null 2>&1; then
    ready=yes
    break
  fi
  kill -0 "$fake" 2>/dev/null || break
  sleep 0.5
done
if [ "$ready" != yes ]; then
  cat "$tmp/fake.log" >&2
  die "the fake didn't answer on 127.0.0.1:$port/readyz"
fi
head -n 1 "$tmp/fake.log"

phase "play the suite: ${projects[*]}"
args=()
for p in "${projects[@]}"; do args+=("--project=$p"); done
status=0
(cd tests/e2e && E2E_TARGET=fake E2E_BASE_URL="http://127.0.0.1:$port" npx --no-install playwright test "${args[@]}") || status=$?

phase "done"
if [ "$status" -ne 0 ]; then
  echo "the fake's log:"
  cat "$tmp/fake.log"
fi
peak="$(cat "$tmp/peak" 2>/dev/null || echo 0)"
# shellcheck disable=SC2016 # JavaScript template literals, not shell expansions
line="$(node -e '
  const os = require("node:os");
  const gb = (b) => (b / 2 ** 30).toFixed(1);
  console.log(`peak memory in use: ${gb(Number(process.argv[1]))} GB of ${gb(os.totalmem())} GB (the whole machine, each second)`);
' "$peak")"
echo "$line"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf '### e2e-fake on %s\n\n- %s\n- %s s in all; the suite %s\n' "${RUNNER_OS:-this machine}" "$line" "$SECONDS" \
    "$([ "$status" -eq 0 ] && echo passed || echo failed)" >>"$GITHUB_STEP_SUMMARY"
fi
exit "$status"
