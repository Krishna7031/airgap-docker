# shellcheck shell=bash
#
# Shared helpers for the bats suites. Deliberately uses only core bats
# (no bats-assert) so the suite runs anywhere bats-core >= 1.5 is installed.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")/../.." && pwd)"
export REPO_ROOT
export AGD_LOG_COLOR=never
export NO_COLOR=1

common_setup() {
	TEST_TMP="$(mktemp -d "${BATS_TMPDIR:-/tmp}/agd-test.XXXXXX")"
	export TEST_TMP
	MOCK_BIN="${TEST_TMP}/bin"
	mkdir -p "${MOCK_BIN}"
	export PATH="${MOCK_BIN}:${PATH}"
}

common_teardown() {
	[[ -n "${TEST_TMP:-}" ]] && rm -rf "${TEST_TMP}"
}

# source_script <scripts/name.sh> - load functions without running main.
source_script() {
	# shellcheck disable=SC1090
	source "${REPO_ROOT}/$1"
	# The scripts run with `set -u`; bats internals are not -u clean.
	set +u
}

# mock <name> <body> - put an executable stub on PATH.
mock() {
	local name=$1 body=$2
	printf '#!/usr/bin/env bash\n%s\n' "${body}" >"${MOCK_BIN}/${name}"
	chmod +x "${MOCK_BIN}/${name}"
}

# write_os_release <id> <version> <codename>
write_os_release() {
	cat >"${TEST_TMP}/os-release" <<EOF
NAME="Ubuntu"
ID=$1
VERSION_ID="$2"
VERSION_CODENAME=$3
EOF
	export AGD_OS_RELEASE_FILE="${TEST_TMP}/os-release"
}

# make_fake_bundle <dir> - an extracted-bundle-shaped directory with fake debs
# whose "control fields" are readable by the dpkg-deb mock below.
make_fake_bundle() {
	local dir=$1
	mkdir -p "${dir}/lib" "${dir}/config" "${dir}/debs" "${dir}/keys"
	cp "${REPO_ROOT}"/scripts/{install,uninstall,verify}.sh "${dir}/"
	cp "${REPO_ROOT}"/scripts/lib/*.sh "${dir}/lib/"
	cp -R "${REPO_ROOT}/config/." "${dir}/config/"
	# Tests decide pinning themselves; never inherit the project's real release key.
	sed -i 's/^AGD_SIGNING_KEY_FINGERPRINT=.*/AGD_SIGNING_KEY_FINGERPRINT=/' "${dir}/config/defaults.env"
	cp "${REPO_ROOT}/VERSION" "${dir}/"
	local spec name ver
	for spec in docker-ce:5:29.1.3-1 containerd.io:2.1.4-1 libfoo1:1.0-1; do
		name=${spec%%:*}
		ver=${spec#*:}
		printf 'Package: %s\nVersion: %s\n' "${name}" "${ver}" >"${dir}/debs/${name}_${ver//:/%3a}_amd64.deb"
	done
	printf 'Package: docker-ce\n' >"${dir}/debs/Packages"
	cat >"${dir}/bundle.env" <<'EOF'
AGD_BUNDLE_KIT_VERSION=0.1.0
AGD_BUNDLE_TARGET=ubuntu-24.04
AGD_BUNDLE_OS_ID=ubuntu
AGD_BUNDLE_OS_VERSION_ID=24.04
AGD_BUNDLE_OS_CODENAME=noble
AGD_BUNDLE_ARCH=amd64
AGD_BUNDLE_DOCKER_VERSION=29.1.3
AGD_BUNDLE_DOCKER_PKG_VERSION=5:29.1.3-1
AGD_BUNDLE_INSTALL_SPECS="docker-ce=5:29.1.3-1 containerd.io"
EOF
	# shellcheck disable=SC2094  # SHA256SUMS is excluded from find
	(cd "${dir}" && find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
}

# mock_dpkg_deb - `dpkg-deb -f FILE FIELD` reads "Field: value" lines from fake debs.
mock_dpkg_deb() {
	# shellcheck disable=SC2016  # the body is a script for the mock; it must not expand here
	mock dpkg-deb '
[[ "$1" == "-f" ]] || exit 2
awk -v f="$3" -F": " "\$1 == f { print \$2 }" "$2"'
}

# mock_dpkg_query <status-file> - answer `dpkg-query -W -f=... PKG` from "pkg version" lines.
mock_dpkg_query() {
	local status_file=$1
	mock dpkg-query "
pkg=\"\${@: -1}\"
line=\$(awk -v p=\"\${pkg}\" '\$1 == p' '${status_file}')
[[ -n \"\${line}\" ]] || exit 1
printf 'install ok installed|%s' \"\$(awk '{print \$2}' <<<\"\${line}\")\""
}

# gen_test_key - throwaway ed25519 signing key in an isolated GNUPGHOME.
# Sets TEST_FPR. Call directly (not in $(...)) so GNUPGHOME stays exported.
gen_test_key() {
	export GNUPGHOME="${TEST_TMP}/gnupg"
	mkdir -p "${GNUPGHOME}"
	chmod 700 "${GNUPGHOME}"
	gpg --batch --quiet --passphrase '' --quick-gen-key "agd-test <test@example.invalid>" ed25519 sign never 2>/dev/null
	TEST_FPR=$(gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
	export TEST_FPR
}
