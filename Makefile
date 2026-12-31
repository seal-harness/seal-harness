# Developer task runner for seal-harness.
#
# Every recipe runs inside the Nix dev shell (`nix develop --command ...`), so
# you do NOT need cabal, ghc, hlint, or age installed on your host — only Nix.
# Run `make` (or `make help`) to list the available targets.

# Run a command inside the project's Nix dev shell, unless make already runs
# in it (entering the shell again costs seconds after every source edit).
NIX := $(if $(IN_NIX_SHELL),,nix develop --command)

# Extra arguments for `make run`, e.g. `make run ARGS="--help"`.
ARGS ?=

.DEFAULT_GOAL := help
.PHONY: help build test lint check run tui ghci clean shell frontend-install frontend-test hardened coverage dev-backend dev-frontend e2e dist package static

help: ## List the available targets
	@echo "seal-harness — make targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "} {printf "  \033[36m%-8s\033[0m %s\n", $$1, $$2}'

build: frontend-build ## Build the library and executable (-Werror)
	$(NIX) cabal build all
 
frontend-build: frontend-install ## Build the web UI (the build also writes its sentinel manifest)
	$(NIX) npm --prefix frontend run build

test: ## Run the test suite
	$(NIX) cabal test

lint: ## Run hlint over src/, test/ and src-test-harness/ (must report: No hints)
	$(NIX) hlint src/ test/ src-test-harness/

check-agents: ## Verify start/agents copies match their canonical agent.md (ignoring frontmatter)
	@baseline=.agents/agent-drift-baseline; \
	fail=0; \
	for f in .agents/agents/*/agent.md; do \
	  n=$$(basename $$(dirname $$f)); \
	  t=$$(mktemp); \
	  sed -e '1{/^---$$/!b' -e '}' -e '1,/^---$$/d' $$f | sed -e '/./,$$!d' > $$t; \
	  if [ ! -f .agents/skills/start/agents/$$n.md ]; then \
	    if grep -qx "$$n" $$baseline 2>/dev/null; then \
	      echo "known missing: $$n"; \
	    else \
	      echo "NO COPY: $$n  (not in $$baseline - new omission)"; fail=1; \
	    fi; \
	  elif ! diff -q $$t .agents/skills/start/agents/$$n.md >/dev/null; then \
	    if grep -qx "$$n" $$baseline 2>/dev/null; then \
	      echo "known drift: $$n"; \
	    else \
	      echo "DRIFT: $$n  (not in $$baseline - new drift)"; fail=1; \
	    fi; \
	  fi; \
	  rm -f $$t; \
	done; \
	if ! cmp -s frontend/src/styles/seal.css frontend/e2e/fixtures/seal.css; then \
	  echo "DRIFT: frontend/e2e/fixtures/seal.css is not a copy of frontend/src/styles/seal.css"; \
	  echo "       the fixture would score reviews against a stale house language"; \
	  fail=1; \
	fi; \
	exit $$fail

check: build test lint frontend-test check-agents ## Build, test, lint, frontend suite, agent-copy drift — the full local gate

run: ## Run the seal executable; pass flags via ARGS="..." (e.g. make run ARGS="--help")
	$(NIX) cabal run -v0 seal -- $(ARGS)

frontend-test: frontend-install ## Run the frontend unit tests (vitest)
	$(NIX) npm --prefix frontend test

# The hardened build: no local untrusted executor in the artifact, and
# allow_localhost = true is refused at boot. Done-when 15 says `make check`
# passes INCLUDING this configuration. CI runs it on release candidates only
# (gate.yml's `release-checks` input): it answers "does the hardened artifact
# link", which changes only when an import or the flag does — the *property* is
# asserted in-process by Seal.Tools.Exec.HardenedBuildSpec. The order matters —
# a build that links is the precondition for a test that runs.
#
# Uses its own builddir: GHC's recompilation checker would otherwise
# invalidate every module each time the flag alternates.
hardened: ## Build and test with -f remote-only-untrusted (the hardened gate)
	$(NIX) cabal build all -f remote-only-untrusted --builddir=dist-hardened
	$(NIX) cabal test     -f remote-only-untrusted --builddir=dist-hardened

coverage: frontend-install ## Measure coverage: the frontend's is gated (vitest.config.ts), Haskell's HPC is reported only
	$(NIX) npm --prefix frontend run coverage
	$(NIX) cabal test --enable-coverage

frontend-install: frontend/node_modules/.package-lock.json ## Install frontend npm dependencies from the lock file

frontend/node_modules/.package-lock.json: frontend/package-lock.json
	$(NIX) npm --prefix frontend ci --ignore-scripts

e2e: frontend-install ## Run the browser tests: fresh gateway home, passkey setup, then the app
	$(NIX) npm --prefix frontend run test:e2e

# The dev gateway gets a fresh home, apart from your real ~/.seal, so setup
# runs from scratch. It survives restarts and is removed when make exits.
dev-backend: ## Run the gateway from GHCi with a fresh home; it reloads and restarts on every save
	@home=$$(mktemp -d -t seal-dev-XXXXXX); \
	trap 'rm -rf "$$home"' EXIT INT TERM; \
	echo "dev gateway home: $$home"; \
	$(NIX) ghcid --command "cabal repl lib:seal-harness" \
	  --test "System.Environment.setEnv \"HOME\" \"$$home\" >> System.Environment.withArgs [\"serve\"] Seal.AppMain.appMain"

dev-frontend: frontend-install ## Run the web UI with hot reload, forwarding /api to the gateway (SEAL_ORIGIN=<your gateway address>)
	$(NIX) npm --prefix frontend run dev -- --port 5173 --strictPort

serve: frontend-build ## Rebuild the frontend, then launch the seal gateway and web server (pass flags via ARGS, e.g. make serve ARGS="--yolo")
	$(NIX) cabal run -v0 seal -- serve --static-dir frontend/dist $(ARGS)

tui: ## Launch the interactive terminal UI (equivalent to `seal tui`)
	$(NIX) cabal run -v0 seal -- tui

ghci: ## Open a GHCi session on the library
	$(NIX) cabal repl

clean: ## Remove build artifacts (dist-newstyle)
	$(NIX) cabal clean

shell: ## Enter an interactive Nix dev shell
	nix develop

dist: ## Build the portable release artifact (bin/seal + any bundled libs)
	nix build --print-build-logs --max-jobs auto --accept-flake-config .#dist
	@./scripts/check-portability.sh result

package: dist ## Build and package the release tarball (VERSION=... to version it)
	@VERSION="$(VERSION)"; \
	./scripts/package-release.sh "$$(nix eval --impure --raw --expr 'builtins.currentSystem')" "$$VERSION" "seal$${VERSION:+-$$VERSION}-$$(nix eval --impure --raw --expr 'builtins.currentSystem')"

static: ## Build and verify the fully static x86_64-linux binary at ./result-static/bin/seal
	@if [ "$$(uname -s)-$$(uname -m)" != "Linux-x86_64" ]; then \
		echo "error: static builds are supported on Linux x86_64 only" >&2; \
		exit 1; \
	fi
	nix build -o result-static --print-build-logs --max-jobs auto --accept-flake-config .#static
	@file result-static/bin/seal | grep -q 'statically linked' || { \
		echo "error: result-static/bin/seal is not statically linked" >&2; \
		file result-static/bin/seal >&2; \
		exit 1; \
	}
	@echo "ok: $$(file -b result-static/bin/seal)"
codegraph-sigs: ## Print all the type signatures in the project
	codegraph query "" --kind function --limit 10000 --json | node -e "const d=JSON.parse(require('fs').readFileSync(0,'utf8'));d.filter(x=>x.node.language==='haskell'&&x.node.signature).forEach(x=>console.log(x.node.qualifiedName+' :: '+x.node.signature))"
