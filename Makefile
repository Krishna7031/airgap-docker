# docker-offline-kit developer tasks. `make help` lists targets.

SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

DOCKER_VERSION ?=
SIGN_KEY ?=
OUTPUT_DIR ?= dist
BUILD_ARGS ?=

SHELL_FILES := $(shell find scripts tests -type f \( -name '*.sh' -o -name '*.bash' \) | LC_ALL=C sort)

.PHONY: help
help: ## Show this help
	@awk 'BEGIN { FS = ":.*## " } /^[a-zA-Z_-]+:.*## / { printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

.PHONY: lint
lint: ## shellcheck all shell sources
	shellcheck -x $(SHELL_FILES)

.PHONY: fmt
fmt: ## Format shell sources in place with shfmt
	shfmt -w $(SHELL_FILES)

.PHONY: fmt-check
fmt-check: ## Show shfmt diffs without changing files
	shfmt -d $(SHELL_FILES)

.PHONY: test
test: ## Lint + unit tests with locally installed tools
	tests/run-tests.sh

.PHONY: test-docker
test-docker: ## Lint + unit tests inside tests/docker/Dockerfile.test (same as CI)
	tests/run-tests.sh --in-docker

.PHONY: bundle
bundle: ## Build a bundle (DOCKER_VERSION=29.1.3 SIGN_KEY=<fpr> to override)
	./scripts/build-bundle.sh --output-dir $(OUTPUT_DIR) \
		$(if $(DOCKER_VERSION),--docker-version $(DOCKER_VERSION)) \
		$(if $(SIGN_KEY),--sign-key $(SIGN_KEY)) \
		$(BUILD_ARGS)

.PHONY: verify
verify: ## Verify every bundle in OUTPUT_DIR
	@shopt -s nullglob; files=($(OUTPUT_DIR)/*.tar.gz); \
	(( $${#files[@]} )) || { echo "no bundles in $(OUTPUT_DIR)"; exit 1; }; \
	for f in "$${files[@]}"; do ./scripts/verify.sh --tarball "$$f"; done

.PHONY: integration
integration: ## Offline (--network none) install test of the bundles in OUTPUT_DIR
	@for f in $(OUTPUT_DIR)/*.tar.gz; do tests/integration/offline-resolve.sh "$$f"; done

.PHONY: clean
clean: ## Remove build output
	rm -rf $(OUTPUT_DIR)
