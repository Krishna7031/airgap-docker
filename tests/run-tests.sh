#!/usr/bin/env bash
#
# run-tests.sh - lint (shellcheck, shfmt) and unit-test (bats) the repository.
#
#   tests/run-tests.sh              run everything with locally installed tools
#   tests/run-tests.sh --in-docker  build tests/docker/Dockerfile.test and run inside it
#   tests/run-tests.sh --lint-only | --unit-only
#
# Needs: shellcheck >= 0.9, shfmt >= 3.7, bats-core >= 1.5, jq, gpg.

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "${REPO_ROOT}"

usage() {
	sed -n '3,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

DO_LINT=1
DO_UNIT=1
IN_DOCKER=0
while (($#)); do
	case "$1" in
	--lint-only) DO_UNIT=0 ;;
	--unit-only) DO_LINT=0 ;;
	--in-docker) IN_DOCKER=1 ;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "Unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	esac
	shift
done

if ((IN_DOCKER)); then
	image=airgap-docker-test:local
	docker build -q -t "${image}" -f tests/docker/Dockerfile.test tests/docker >/dev/null
	args=()
	((DO_LINT)) || args+=(--unit-only)
	((DO_UNIT)) || args+=(--lint-only)
	exec docker run --rm -v "${REPO_ROOT}:/src:ro" -w /src "${image}" tests/run-tests.sh "${args[@]}"
fi

mapfile -t SHELL_FILES < <(find scripts tests -type f \( -name '*.sh' -o -name '*.bash' \) | LC_ALL=C sort)
failed=0

section() { printf '\n\033[1m== %s ==\033[0m\n' "$1"; }

if ((DO_LINT)); then
	section "shellcheck (${#SHELL_FILES[@]} files)"
	if shellcheck -x "${SHELL_FILES[@]}"; then echo "ok"; else failed=1; fi

	section "shfmt -d"
	# Style comes from .editorconfig (tabs, no case indent, binary ops at line end).
	if shfmt -d "${SHELL_FILES[@]}"; then echo "ok"; else failed=1; fi
fi

if ((DO_UNIT)); then
	section "bats"
	if bats --print-output-on-failure tests/bats; then :; else failed=1; fi
fi

if ((failed)); then
	section "FAILED"
	exit 1
fi
section "all checks passed"
