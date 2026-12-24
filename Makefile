# Common entry points for humans, agents and CI (CLAUDE.md → Commands).
# Tools come from .mise.toml: run `mise install` once.
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help
MAKEFLAGS += --no-builtin-rules
# The goals of one command run in the order given, even when MAKEFLAGS asks for parallel jobs (as a vendor's
# CI runners did, docs/legacy/incredibuild-runners.md): CI runs `make game game-integration` and
# `make game bots bots-integration`, and the integration tests need what make game and make bots install.
# Inside a recipe, the tools (cmake --build, go test, npm) still run in parallel.
.NOTPARALLEL:

.PHONY: help check infra deploy cli native hebrew-lib validator validator-integration validator-image validator-image-smoke game game-integration game-image game-image-smoke bots bots-integration bots-image bots-image-smoke web web-image web-image-smoke up smoke e2e e2e-fake down kind-up kind-smoke kind-down

help: ## Show the targets
	@grep -hE '^[a-zA-Z_ -]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  %-24s %s\n", $$1, $$2}'

check: ## Lint the repo with the pre-commit hooks. Run before every commit.
	pre-commit run --all-files --show-diff-on-failure

# Terraform keeps one copy of each provider here instead of one per directory (the AWS provider is
# several hundred MB). make infra's Terragrunt working copies go to INFRA_TG_DOWNLOAD_DIR, apart from
# the ones real runs use (TG_DOWNLOAD_DIR in .mise.toml), because they're built with a placeholder
# account ID and no backend.
TF_PLUGIN_CACHE_DIR ?= $(HOME)/.cache/terraform/plugins
INFRA_TG_DOWNLOAD_DIR ?= $(HOME)/.cache/terragrunt-make-infra

# make infra runs with no AWS credentials at all. `terraform test` applies for real unless a test
# mocks its provider, so a test that forgot the mock fails at provider setup instead of creating
# resources with whoever's credentials are active.
NO_AWS_CREDENTIALS = unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
	AWS_SESSION_TOKEN AWS_SECURITY_TOKEN AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE \
	AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_CREDENTIALS_RELATIVE_URI; \
	export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true

infra: ## Check infra/ with no AWS credentials: validate and test each module (AWS mocked) and its example, validate each Terragrunt unit
	@$(NO_AWS_CREDENTIALS); \
	mkdir -p "$(TF_PLUGIN_CACHE_DIR)"; export TF_PLUGIN_CACHE_DIR="$(TF_PLUGIN_CACHE_DIR)"; \
	for m in infra/modules/*/; do \
		m="$${m%/}"; echo "== $$m"; \
		terraform -chdir="$$m" init -backend=false -input=false -lockfile=readonly -no-color >/dev/null; \
		terraform -chdir="$$m" validate -no-color; \
		terraform -chdir="$$m" test -no-color; \
		terraform -chdir="$$m/examples/basic" init -backend=false -input=false -lockfile=readonly -no-color >/dev/null; \
		terraform -chdir="$$m/examples/basic" validate -no-color; \
	done; \
	units="$$(find infra/live -name terragrunt.hcl -not -path '*/.terragrunt-cache/*' -exec dirname {} \; | sort)"; \
	[ -n "$$units" ] || { echo "make infra: no Terragrunt units found under infra/live" >&2; exit 1; }; \
	echo "== infra/live (a placeholder account ID and admin address, no backend; nothing reaches AWS)"; \
	export TG_DOWNLOAD_DIR="$(INFRA_TG_DOWNLOAD_DIR)" TG_NON_INTERACTIVE=true TG_LOG_LEVEL=error; \
	export RAREBIT_ADMIN_CIDR=192.0.2.1/32; \
	for u in $$units; do \
		if RAREBIT_AWS_ACCOUNT_ID= terragrunt render --working-dir "$$u" --format json >/dev/null 2>&1; then \
			echo "make infra: $$u renders with an empty account ID, so its account check would be off" >&2; exit 1; \
		fi; \
		RAREBIT_AWS_ACCOUNT_ID=000000000000 terragrunt run --working-dir "$$u" --no-auto-init -- \
			init -backend=false -input=false -lockfile=readonly -no-color >/dev/null; \
		RAREBIT_AWS_ACCOUNT_ID=000000000000 terragrunt run --working-dir "$$u" --no-auto-init -- validate -no-color >/dev/null; \
		lock="$$(RAREBIT_AWS_ACCOUNT_ID=000000000000 terragrunt render --working-dir "$$u" --format json \
			| jq -c '[(.terraform.extra_arguments.lock_timeout // {}) | .arguments, ((["apply","destroy","import"] - (.commands // [])) == [])]')"; \
		[ "$$lock" = '[["-lock-timeout=10m"],true]' ] || { \
			echo "make infra: $$u doesn't wait 10 minutes for the state lock on apply, destroy and import (lock_timeout in infra/live/root.hcl): $$lock" >&2; exit 1; }; \
		echo "$$u: valid, refuses an empty account ID, waits 10 minutes for the state lock"; \
	done; \
	echo "== infra/live: no destroy reaches a _global unit (ADR 0037)"; \
	planned="$$(RAREBIT_AWS_ACCOUNT_ID=000000000000 terragrunt find --working-dir infra/live --as plan)"; \
	destroyed="$$(RAREBIT_AWS_ACCOUNT_ID=000000000000 terragrunt find --working-dir infra/live --as destroy)"; \
	grep -q '^_global/' <<<"$$planned" || { echo "make infra: terragrunt find listed no _global unit to plan, so the destroy check would prove nothing" >&2; exit 1; }; \
	if grep -q '^_global/' <<<"$$destroyed"; then \
		echo "make infra: a destroy would reach $$(grep '^_global/' <<<"$$destroyed" | tr '\n' ' ')(the exclude block in infra/live/root.hcl)" >&2; exit 1; \
	fi; \
	echo "$$(grep -c '^_global/' <<<"$$planned") _global units, none queued for destroy"; \
	echo "== infra/live: a deliberate destroy names one unit (ADR 0186)"; \
	bash infra/test-deliberate-destroy.sh

deploy: ## Lint and unit-test the shared Helm chart, render every service, validate it with kubeconform and kube-linter
	bash deploy/test/test-fetch.sh
	bash deploy/test/render.sh
	bash deploy/test/add-on-kinds.sh

# The CMake preset for this OS (native/CMakePresets.json): Windows sets OS=Windows_NT, macOS
# reports Darwin, anything else (Linux, WSL) uses GCC. Override it, e.g. for the sanitizer
# build: make native NATIVE_PRESET=linux-gcc-asan
NATIVE_PRESET ?= $(if $(filter Windows_NT,$(OS)),windows-msvc,$(if $(filter Darwin,$(shell uname -s)),macos-clang,linux-gcc))

cli: ## Install plat's locked dependencies and run its tests (platform/cli, ADR 0066)
	cd platform/cli && uv sync --locked && uv run pytest -q

native: ## Build and test the C++ code in native/ (NATIVE_PRESET=linux-gcc-asan for sanitizers)
	cd native && cmake --preset $(NATIVE_PRESET) && cmake --build --preset $(NATIVE_PRESET) && ctest --preset $(NATIVE_PRESET)

# The validator calls native/hebrew-normalize through cgo (Linux; macOS unverified; on Windows use WSL).
# hebrew-lib installs the archive and headers into HN_PREFIX, and cgo finds them there.
HN_PREFIX ?= $(CURDIR)/native/build/hn-prefix
CGO_ENV = CGO_ENABLED=1 CGO_CFLAGS="-I$(HN_PREFIX)/include" CGO_LDFLAGS="-L$(HN_PREFIX)/lib"
POSTGRES_IMAGE := postgres:18.7@sha256:c699303802144847d238196173655dbbecf7a96aeca1565f2b02eb671a1f0b6b

hebrew-lib: ## Build the hebrew-normalize archive for cgo (Release, no tests) into native/build/hn-prefix
	cmake -S native -B native/build/hn-release -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_LIBDIR=lib
	cmake --build native/build/hn-release
	cmake --install native/build/hn-release --prefix "$(HN_PREFIX)"

# Each app target checks its unit tests' coverage against its floor in ci/coverage-floors.json (ADR 0138): line
# coverage of src/ from vitest, statement coverage from go test. What's measured is set here, not in the app: the
# unit tests run with these flags, from an empty coverage/ (a report left there is never read), and
# ci/test-coverage-floor.sh refuses coverage settings in an app's vite or vitest config and coverage-ignore hints in
# its src/. A missing report gives an empty value, which fails.
VITEST_COVERAGE = rm -rf coverage && ./node_modules/.bin/vitest run --coverage.enabled --coverage.provider=v8 \
	'--coverage.include=src/**' --coverage.reporter=text-summary --coverage.reporter=json-summary \
	--coverage.reportsDirectory=coverage
VITEST_LINES = node -e 'const r = JSON.parse(require("fs").readFileSync("coverage/coverage-summary.json", "utf8")); \
	process.stdout.write(String(r.total.lines.pct))'
GO_STATEMENTS = go tool cover -func=build/cover.out | awk '$$1 == "total:" { sub("%", "", $$3); print $$3 }'

validator: hebrew-lib ## Vet, test (race detector, coverage floor) and build apps/validator into apps/validator/build/
	cd apps/validator && mkdir -p build && $(CGO_ENV) go vet ./... && \
		$(CGO_ENV) go test -race -coverprofile=build/cover.out ./... && \
		bash ../../ci/coverage-floor.sh validator "$$($(GO_STATEMENTS))" && \
		$(CGO_ENV) go build -o build/validator ./cmd/validator

validator-integration: hebrew-lib ## Run the validator's Postgres tests against a throwaway container (Docker)
	. apps/validator/test/pg.sh; \
	name="rarebit-validator-it-$$$$"; \
	trap 'docker rm -fv "$$name" >/dev/null 2>&1' EXIT; \
	pg_start "$$name" $(POSTGRES_IMAGE); \
	cd apps/validator && RAREBIT_REQUIRE_INTEGRATION=1 VALIDATOR_TEST_DATABASE_URL="postgres://postgres:$$PG_PASSWORD@127.0.0.1:$$(pg_port "$$name")/postgres?sslmode=disable" \
		$(CGO_ENV) go test -race -tags integration -count=1 ./...

REDIS_IMAGE := redis:8.10.3-alpine@sha256:7958cfbb9d152f87dadfbc89f1b0b15938f0b81ff8982feb327476f4911935c3

game: ## Install the locked npm packages, type-check, unit-test (coverage floor) and build apps/game
	cd apps/game && npm ci --no-fund && npm run typecheck && $(VITEST_COVERAGE) '--exclude=**/*.integration.test.ts' && \
		bash ../../ci/coverage-floor.sh game "$$($(VITEST_LINES))" && npm run build && test -f dist/main.js

# The failover tests (ADR 0163) get a primary and a replica of their own, on one Docker network so the replica can
# reach the primary by name, with a password (each run's own) so the reconnects authenticate again.
game-integration: ## Run the game's Redis tests (several servers as pods) against throwaway Redis containers (Docker): one, and a pair for the failover tests
	name="rarebit-game-it-$$$$"; pass="$$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"; \
	trap 'docker rm -fv "$$name" "$$name-b" "$$name-c" >/dev/null 2>&1; docker network rm "$$name" >/dev/null 2>&1' EXIT; \
	docker network create "$$name" >/dev/null; \
	docker run -d --name "$$name" -p 127.0.0.1::6379 $(REDIS_IMAGE) >/dev/null; \
	for c in b c; do \
		docker run -d --name "$$name-$$c" --network "$$name" -p 127.0.0.1::6379 $(REDIS_IMAGE) \
			redis-server --requirepass "$$pass" --masterauth "$$pass" >/dev/null; \
	done; \
	for c in "$$name" "$$name-b" "$$name-c"; do \
		for _ in $$(seq 30); do docker exec -e REDISCLI_AUTH="$$pass" "$$c" redis-cli --no-auth-warning ping 2>/dev/null | grep -q PONG && break; sleep 0.5; done; \
	done; \
	port() { docker port "$$1" 6379/tcp | head -n1 | sed 's/.*://'; }; \
	cd apps/game && RAREBIT_REQUIRE_INTEGRATION=1 TEST_REDIS_URL="redis://127.0.0.1:$$(port "$$name")" \
		TEST_REDIS_PRIMARY_URL="redis://:$$pass@127.0.0.1:$$(port "$$name-b")" TEST_REDIS_PRIMARY_HOST="$$name-b" \
		TEST_REDIS_REPLICA_URL="redis://:$$pass@127.0.0.1:$$(port "$$name-c")" TEST_REDIS_REPLICA_HOST="$$name-c" \
		npm run test:integration

web: ## Install the locked npm packages, type-check, unit-test (coverage floor) and build apps/web (static files in dist/)
	cd apps/web && npm ci --no-fund && npm run typecheck && $(VITEST_COVERAGE) && \
		bash ../../ci/coverage-floor.sh web "$$($(VITEST_LINES))" && npm run build && test -f dist/index.html

# Sets $sha for an image's GIT_SHA build arg: exactly 7 characters (`--short` grows when 7 are
# ambiguous), the same as the <sha7> in image tags, plus -dirty when the tree has uncommitted
# changes, so a local build never claims a commit it doesn't match. Each git call is its own
# command, so its failure stops the recipe with a message. (Inside one assignment, a git failure
# was lost: the status of an assignment with several $(…) is the last one's, and an empty SHA
# went on to docker build.)
IMAGE_SHA = head="$$(git rev-parse HEAD)" && status="$$(git status --porcelain)" \
	|| { echo "$@: git can't read the commit or the tree's status" >&2; exit 1; }; \
	sha="$${head:0:7}$${status:+-dirty}"

WEB_IMAGE ?= rarebit-web:dev

web-image: ## Build the web UI image (apps/web/Dockerfile; the context is the repo root)
	$(IMAGE_SHA); \
	docker build -f apps/web/Dockerfile --build-arg GIT_SHA="$$sha" -t "$(WEB_IMAGE)" .

web-image-smoke: web-image ## Run the web image non-root and read-only: the UI under any prefix, caching, the contract, the stop
	bash apps/web/test/image-smoke.sh "$(WEB_IMAGE)"

bots: ## Install the locked npm packages, type-check, unit-test (coverage floor) and build apps/bots
	cd apps/bots && npm ci --no-fund && npm run typecheck && $(VITEST_COVERAGE) '--exclude=**/*.integration.test.ts' && \
		bash ../../ci/coverage-floor.sh bots "$$($(VITEST_LINES))" && npm run build && test -f dist/main.js

bots-integration: ## Run the bots against two real game servers, a throwaway Redis and a fake validator (needs make game and make bots)
	test -f apps/game/dist/main.js || { echo "apps/game isn't built: run make game first" >&2; exit 2; }; \
	test -f apps/bots/dist/main.js || { echo "apps/bots isn't built: run make bots first" >&2; exit 2; }; \
	name="rarebit-bots-it-$$$$"; \
	trap 'docker rm -fv "$$name" >/dev/null 2>&1' EXIT; \
	docker run -d --name "$$name" -p 127.0.0.1::6379 $(REDIS_IMAGE) >/dev/null; \
	for _ in $$(seq 30); do docker exec "$$name" redis-cli ping 2>/dev/null | grep -q PONG && break; sleep 0.5; done; \
	port="$$(docker port "$$name" 6379/tcp | head -n1 | sed 's/.*://')"; \
	cd apps/bots && RAREBIT_REQUIRE_INTEGRATION=1 TEST_REDIS_URL="redis://127.0.0.1:$$port" npm run test:integration

BOTS_IMAGE ?= rarebit-bots:dev

bots-image: ## Build the bots image (apps/bots/Dockerfile; the context is the repo root)
	$(IMAGE_SHA); \
	docker build -f apps/bots/Dockerfile --build-arg GIT_SHA="$$sha" -t "$(BOTS_IMAGE)" .

bots-image-smoke: bots-image ## Check the bots image's contract: non-root, read-only, word lists, SIGTERM
	bash apps/bots/test/image-smoke.sh "$(BOTS_IMAGE)"

GAME_IMAGE ?= rarebit-game:dev

game-image: ## Build the game image (apps/game/Dockerfile; the context is the repo root)
	$(IMAGE_SHA); \
	docker build -f apps/game/Dockerfile --build-arg GIT_SHA="$$sha" -t "$(GAME_IMAGE)" .

game-image-smoke: game-image ## Run the game image non-root and read-only against a throwaway Redis (needs make game first)
	bash apps/game/test/image-smoke.sh "$(GAME_IMAGE)" "$(REDIS_IMAGE)"

VALIDATOR_IMAGE ?= rarebit-validator:dev

validator-image: ## Build the validator image (apps/validator/Dockerfile; the context is the repo root)
	$(IMAGE_SHA); \
	docker build -f apps/validator/Dockerfile --build-arg GIT_SHA="$$sha" -t "$(VALIDATOR_IMAGE)" .

validator-image-smoke: validator-image ## Run the image non-root and read-only against a throwaway Postgres
	bash apps/validator/test/image-smoke.sh "$(VALIDATOR_IMAGE)" "$(POSTGRES_IMAGE)"

# The services plat new-service made (ADR 0102): <name>, <name>-image and <name>-image-smoke for each, written
# here, where the Makefile's code owners review them, never in a file under apps/.

# ingest, made by plat new-service (ADR 0102)
.PHONY: ingest ingest-integration ingest-image ingest-image-smoke
INGEST_IMAGE ?= rarebit-ingest:dev

ingest: ## Vet, test (race detector) and build apps/ingest into apps/ingest/build/
	cd apps/ingest && go vet ./... && go vet -tags integration ./... && go test -race ./... && go build -o build/ingest .

# The tables come from the validator's migrations (ADR 0177): the tests apply them from apps/validator.
ingest-integration: ## Run ingest against a throwaway Redis and Postgres: the game's events in, rows out, kills, redeliveries (Docker)
	. apps/validator/test/pg.sh; \
	pg="rarebit-ingest-it-pg-$$$$"; redis="rarebit-ingest-it-redis-$$$$"; \
	trap 'docker rm -fv "$$pg" "$$redis" >/dev/null 2>&1' EXIT; \
	docker run -d --name "$$redis" -p 127.0.0.1::6379 $(REDIS_IMAGE) >/dev/null; \
	pg_start "$$pg" $(POSTGRES_IMAGE); \
	for _ in $$(seq 30); do docker exec "$$redis" redis-cli ping 2>/dev/null | grep -q PONG && break; sleep 0.5; done; \
	redis_port="$$(docker port "$$redis" 6379/tcp | head -n1 | sed 's/.*://')"; \
	cd apps/ingest && RAREBIT_REQUIRE_INTEGRATION=1 \
		INGEST_TEST_DATABASE_URL="postgres://postgres:$$PG_PASSWORD@127.0.0.1:$$(pg_port "$$pg")/postgres?sslmode=disable" \
		INGEST_TEST_REDIS_URL="redis://127.0.0.1:$$redis_port" \
		go test -race -tags integration -count=1 ./...

ingest-image: ## Build the ingest image (apps/ingest/Dockerfile; the context is the repo root)
	$(IMAGE_SHA); \
	docker build -f apps/ingest/Dockerfile --build-arg GIT_SHA="$$sha" -t "$(INGEST_IMAGE)" .

ingest-image-smoke: ingest-image ## Run the ingest image non-root and read-only: the contract, the endpoints, the drain
	bash apps/ingest/test/image-smoke.sh "$(INGEST_IMAGE)"

# plat new-service adds each new service's targets above this line (ADR 0102).

COMPOSE := docker compose -f compose/compose.yaml
# The port nginx publishes on 127.0.0.1; compose reads it from the environment.
RAREBIT_PORT ?= 8080
export RAREBIT_PORT

# The stack's Postgres passwords are random and kept in compose/.env (git-ignored; compose reads it)
# for as long as the stack exists, so a second `make up` reuses them. `make down` removes them with
# the database. Three of them: the superuser's, the owner's (migrate) and the read-only role's (the
# validator, ADR 0155). A compose/.env from before the last two belongs to a database without those
# roles, so make up stops and asks for make down first.
PG_PASSWORDS := RAREBIT_PG_PASSWORD RAREBIT_PG_APP_PASSWORD RAREBIT_PG_VALIDATOR_PASSWORD
up: validator-image game-image web-image ## Start the local stack (compose/compose.yaml) and wait until it's healthy
	test -f compose/.env || for v in $(PG_PASSWORDS); do \
		printf '%s=%s\n' "$$v" "$$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"; done > compose/.env
	for v in $(PG_PASSWORDS); do grep -Eq "^$$v=[0-9a-f]{32}$$" compose/.env || \
		{ echo "up: compose/.env has no $$v (a stack from before it): make down, then make up" >&2; exit 1; }; done
	$(COMPOSE) up -d --wait --wait-timeout 180
	@echo "up: http://127.0.0.1:$(RAREBIT_PORT) (make smoke plays a game through it; make down removes it all)"

smoke: bots-image ## The web UI answers at /, then bots play a full game through nginx (make up first)
	curl -fsS --max-time 5 "http://127.0.0.1:$(RAREBIT_PORT)/" | grep -q 'id="root"' || \
		{ echo "smoke: no web UI at http://127.0.0.1:$(RAREBIT_PORT)/" >&2; exit 1; }
	$(COMPOSE) run --rm bots synthetic --timeout 300

# The browser tests (tests/e2e, ADR 0119) play the stack at E2E_BASE_URL. Short games keep them fast:
#   RAREBIT_ROUND_SECONDS=5 RAREBIT_MAX_ROUNDS=2 make up e2e; make down
# Playwright downloads its own builds of the three browsers (their versions come with @playwright/test's
# pin). Their system libraries come from apt: CI installs them here (--with-deps, which uses sudo); on a
# workstation, once, `sudo npx playwright install-deps` in tests/e2e (docs/runbooks/e2e.md).
# The URL reaches the recipe's shell only through the environment, and is checked first: http(s)://host[:port].
# In CI the browsers go to the job's own temporary folder (RUNNER_TEMP, emptied for every job), never to
# a folder an earlier job on the same machine could have filled.
E2E_BASE_URL ?= http://127.0.0.1:$(RAREBIT_PORT)
export E2E_BASE_URL
E2E_BROWSER_DEPS ?= $(if $(CI),--with-deps,)
ifneq ($(RUNNER_TEMP),)
export PLAYWRIGHT_BROWSERS_PATH := $(RUNNER_TEMP)/ms-playwright
endif
E2E_REPORTS := tests/e2e/playwright-report tests/e2e/test-results

e2e: ## Play the web UI in Chromium, Firefox and WebKit at phone size, two players per game (make up first)
	@printf '%s\n' "$$E2E_BASE_URL" | grep -Eqx 'https?://[A-Za-z0-9.:-]+/?' || \
		{ echo "e2e: E2E_BASE_URL must be http(s)://host[:port]" >&2; exit 1; }
	@docker version --format 'e2e: Docker {{.Server.Version}}' 2>/dev/null || true
	curl -fsS --max-time 5 "$${E2E_BASE_URL%/}/" | grep -q 'id="root"' || \
		{ echo "e2e: no web UI at $${E2E_BASE_URL%/}/ (make up first)" >&2; exit 1; }
	cd tests/e2e && npm ci --ignore-scripts --no-fund && npm run typecheck && \
		npx --no-install playwright install $(E2E_BROWSER_DEPS) chromium firefox webkit
	@# The report and traces may be uploaded from CI: whatever the result, they're checked for the stack's
	@# own secrets (compose/.env) first. On a find, or if the check itself fails, they're removed.
	status=0; (cd tests/e2e && npm run e2e) || status=$$?; \
		python3 tests/e2e/scan-artifacts.py compose/.env $(E2E_REPORTS) || { status=1; rm -rf $(E2E_REPORTS); }; \
		exit $$status

# The same browser tests against the fake game (tests/fake-game, ADR 0120), with no Docker and no stack: the
# script builds the web UI, starts the fake on E2E_FAKE_PORT (8081) with short games and plays the suite with
# E2E_TARGET=fake. The e2e-fake check runs the same script on Linux, Windows and macOS. E2E_PROJECTS picks the
# browsers (chromium firefox webkit).
e2e-fake: ## Play the web UI against the fake game in Chromium, Firefox and WebKit (no Docker or stack needed)
	bash tests/fake-game/run-e2e.sh

down: ## Stop the local stack and remove its containers, network and data
	$(COMPOSE) down --volumes --remove-orphans
	rm -f compose/.env

kind-up: ## Local Kubernetes: kind, a registry with images from this checkout, Argo CD, then everything from git (deploy/kind/kind.sh)
	bash deploy/kind/kind.sh up

kind-smoke: bots-image ## Bots play a full game through kind's Traefik (make kind-up first)
	docker run --rm --network kind --read-only --cap-drop ALL --security-opt no-new-privileges \
		$(BOTS_IMAGE) synthetic --url http://rarebit-control-plane:30080 --origin http://127.0.0.1:8090 --timeout 300

kind-down: ## Delete the kind cluster and its registry
	bash deploy/kind/kind.sh down
