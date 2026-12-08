#!/usr/bin/env bats
#
# Unit tests for scripts/build-bundle.sh and the helpers it relies on.
# Network and container runtime are never touched: the resolver stage is
# exercised in CI by tests/integration/offline-resolve.sh instead.

load test_helper

setup() {
	common_setup
	unset DOK_DOCKER_VERSION DOK_TARGET DOK_ARCH DOK_OUTPUT_DIR DOK_SIGN_KEY
}

teardown() {
	common_teardown
}

@test "build-bundle: --help prints usage and exits 0" {
	run "${REPO_ROOT}/scripts/build-bundle.sh" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"Usage: build-bundle.sh"* ]]
	[[ "$output" == *"--docker-version"* ]]
}

@test "build-bundle: unknown option exits 2" {
	run "${REPO_ROOT}/scripts/build-bundle.sh" --bogus
	[ "$status" -eq 2 ]
	[[ "$output" == *"Unknown option: --bogus"* ]]
}

@test "version match: major stream picks newest 29.x (madison order)" {
	source_script scripts/build-bundle.sh
	run dok_match_docker_version 29 <<'EOF'
5:30.0.0-1~ubuntu.24.04~noble
5:29.2.1-1~ubuntu.24.04~noble
5:29.2.0-1~ubuntu.24.04~noble
5:28.5.2-1~ubuntu.24.04~noble
EOF
	[ "$status" -eq 0 ]
	[ "$output" = "5:29.2.1-1~ubuntu.24.04~noble" ]
}

@test "version match: minor stream" {
	source_script scripts/build-bundle.sh
	run dok_match_docker_version 29.1 <<'EOF'
5:29.2.0-1~ubuntu.24.04~noble
5:29.1.5-1~ubuntu.24.04~noble
5:29.1.4-1~ubuntu.24.04~noble
EOF
	[ "$status" -eq 0 ]
	[ "$output" = "5:29.1.5-1~ubuntu.24.04~noble" ]
}

@test "version match: exact version does not match a longer patch number" {
	source_script scripts/build-bundle.sh
	run dok_match_docker_version 29.1.3 <<'EOF'
5:29.1.30-1~ubuntu.24.04~noble
5:29.1.3-1~ubuntu.24.04~noble
EOF
	[ "$status" -eq 0 ]
	[ "$output" = "5:29.1.3-1~ubuntu.24.04~noble" ]
}

@test "version match: no candidate returns 1" {
	source_script scripts/build-bundle.sh
	run dok_match_docker_version 31 <<<"5:29.1.3-1~ubuntu.24.04~noble"
	[ "$status" -eq 1 ]
}

@test "version match: malformed version is a usage error" {
	source_script scripts/build-bundle.sh
	run dok_match_docker_version "29.x" </dev/null
	[ "$status" -eq 2 ]
}

@test "upstream version strips epoch and revision" {
	source_script scripts/build-bundle.sh
	run dok_upstream_version "5:29.1.3-1~ubuntu.24.04~noble"
	[ "$output" = "29.1.3" ]
}

@test "config: defaults load, environment beats defaults" {
	source_script scripts/build-bundle.sh
	export DOK_DOCKER_VERSION=28
	load_config
	[ "$DOK_DOCKER_VERSION" = "28" ]
	[ "$DOK_OS_CODENAME" = "noble" ]
	[ "$DOK_ARCH" = "amd64" ]
}

@test "config: --config file beats environment, CLI beats both" {
	source_script scripts/build-bundle.sh
	export DOK_DOCKER_VERSION=28
	printf 'DOK_DOCKER_VERSION=29.1\nDOK_EXTRA_PACKAGES="pigz jq"\n' >"${TEST_TMP}/site.env"
	CLI_CONFIG="${TEST_TMP}/site.env"
	load_config
	[ "$DOK_DOCKER_VERSION" = "29.1" ]
	[ "$DOK_EXTRA_PACKAGES" = "pigz jq" ]

	CLI_DOCKER_VERSION=29.1.3
	load_config
	[ "$DOK_DOCKER_VERSION" = "29.1.3" ]
}

@test "config: env files are parsed, never executed" {
	source_script scripts/build-bundle.sh
	# shellcheck disable=SC2016
	printf 'DOK_EVIL=$(touch %s/pwned)\n' "${TEST_TMP}" >"${TEST_TMP}/evil.env"
	dok_load_env "${TEST_TMP}/evil.env"
	[ ! -e "${TEST_TMP}/pwned" ]
	[[ "$DOK_EVIL" == '$(touch '* ]]
}

@test "config: non-DOK keys are rejected" {
	source_script scripts/build-bundle.sh
	printf 'PATH=/tmp\n' >"${TEST_TMP}/bad.env"
	run dok_load_env "${TEST_TMP}/bad.env"
	[ "$status" -eq 2 ]
	[[ "$output" == *"only DOK_* keys"* ]]
}

@test "config: unknown target is a usage error" {
	source_script scripts/build-bundle.sh
	CLI_TARGET=debian-99
	run load_config
	[ "$status" -eq 2 ]
	[[ "$output" == *"Unsupported target 'debian-99'"* ]]
}

@test "validate: non-amd64 architecture is rejected" {
	source_script scripts/build-bundle.sh
	load_config
	DOK_ARCH=arm64
	run validate_config
	[ "$status" -eq 2 ]
	[[ "$output" == *"Phase 1: amd64 only"* ]]
}

@test "bundle name encodes kit, docker, target and arch" {
	source_script scripts/build-bundle.sh
	load_config
	run bundle_name 0.1.0 29.1.3
	[ "$output" = "docker-offline-kit-0.1.0-docker29.1.3-ubuntu-24.04-amd64" ]
}

@test "checksums cover every file except SHA256SUMS and its signature" {
	source_script scripts/build-bundle.sh
	local d="${TEST_TMP}/b"
	mkdir -p "$d/debs"
	echo a >"$d/debs/a.deb"
	echo b >"$d/install.sh"
	echo sig >"$d/SHA256SUMS.asc"
	write_checksums "$d"
	run cat "$d/SHA256SUMS"
	[[ "$output" == *"./debs/a.deb"* ]]
	[[ "$output" == *"./install.sh"* ]]
	[[ "$output" != *"SHA256SUMS.asc"* ]]
	(cd "$d" && sha256sum --check --strict --quiet SHA256SUMS)
}

@test "tarball is byte-for-byte reproducible" {
	source_script scripts/build-bundle.sh
	local p="${TEST_TMP}/stage"
	mkdir -p "$p/kit/debs"
	echo one >"$p/kit/debs/x.deb"
	echo two >"$p/kit/install.sh"
	create_tarball "$p" kit "${TEST_TMP}/a.tar.gz" 1700000000
	sleep 1
	touch "$p/kit/install.sh"
	create_tarball "$p" kit "${TEST_TMP}/b.tar.gz" 1700000000
	[ "$(sha256sum <"${TEST_TMP}/a.tar.gz")" = "$(sha256sum <"${TEST_TMP}/b.tar.gz")" ]
}

@test "manifest.json is valid JSON with package checksums" {
	command -v jq >/dev/null || skip "jq not installed"
	source_script scripts/build-bundle.sh
	load_config
	local s="${TEST_TMP}/stage"
	mkdir -p "$s/debs"
	echo x >"$s/debs/docker-ce_5%3a29.1.3-1_amd64.deb"
	echo y >"$s/debs/libfoo1_1.0-1_amd64.deb"
	mock dpkg-deb 'exit 1' # force the filename fallback
	write_manifest "$s" 0.1.0 "5:29.1.3-1~ubuntu.24.04~noble" 1700000000 abc123 false "ubuntu:24.04@sha256:deadbeef"
	run jq -r '.docker.version, .target.codename, (.packages | length), .packages[0].sha256' "$s/manifest.json"
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = "29.1.3" ]
	[ "${lines[1]}" = "noble" ]
	[ "${lines[2]}" = "2" ]
	[ "${#lines[3]}" -eq 64 ]
}

@test "bundle.env is parseable by install.sh's loader" {
	source_script scripts/build-bundle.sh
	load_config
	write_bundle_env "${TEST_TMP}" 0.1.0 "5:29.1.3-1~ubuntu.24.04~noble" "docker-ce=5:29.1.3-1~ubuntu.24.04~noble containerd.io"
	unset DOK_BUNDLE_INSTALL_SPECS DOK_BUNDLE_DOCKER_VERSION
	dok_load_env "${TEST_TMP}/bundle.env" override
	[ "$DOK_BUNDLE_DOCKER_VERSION" = "29.1.3" ]
	[ "$DOK_BUNDLE_INSTALL_SPECS" = "docker-ce=5:29.1.3-1~ubuntu.24.04~noble containerd.io" ]
}
