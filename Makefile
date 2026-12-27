# markdownlint-cli version for lint-md, the same as in CI.
MARKDOWNLINT_VERSION ?= 0.45.0

help: ## Show the targets.
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "%-18s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

setup: ## Get the dependencies.
	mix deps.get

check: lint test ## What CI checks.

lint: export MIX_ENV = test
lint: lint-md lint-sh ## Formatting, compiler warnings, credo, dialyzer and Markdown.
	mix format --check-formatted
	mix compile --warnings-as-errors
	mix credo --strict
	mix dialyzer

lint-md: ## Run markdownlint on every Markdown file.
	@npx --yes markdownlint-cli@$(MARKDOWNLINT_VERSION) --config .markdownlint.json --ignore deps --ignore _build --ignore .superpowers '**/*.md'

lint-sh: ## Run shellcheck on every shell script.
	shellcheck $$(git ls-files '*.sh')

test: ## Every test level, with the coverage floor. Needs Docker.
	mix test --cover --warnings-as-errors

test-unit: ## Unit tests only.
	mix test test/unit

test-functional: ## Functional tests only.
	mix test test/functional

test-integration: ## Integration tests only. Needs Docker.
	mix test test/integration

test-scripts: ## Run the bats tests of the shell scripts. Needs bats.
	bats scripts

e2e: ## Two CSMSs and one station in Docker (examples/two-csms).
	examples/two-csms/check.sh

format: ## Format the code.
	mix format

.PHONY: help setup check lint lint-md lint-sh test test-unit test-functional test-integration test-scripts e2e format
