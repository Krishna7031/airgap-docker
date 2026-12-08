#!/usr/bin/env bats
#
# Unit tests for install.sh, verify.sh, uninstall.sh and lib/preflight.sh.
# Nothing here needs root, systemd or a real Ubuntu host: system touch points
# are replaced with PATH mocks and overridable file locations.

load test_helper

setup() {
	common_setup
	BUNDLE="${TEST_TMP}/bundle"
	make_fake_bundle "${BUNDLE}"
	export AGD_BUNDLE_DIR="${BUNDLE}"
	unset AGD_STORAGE_DRIVER AGD_CONTAINERD_ENABLE_CRI AGD_SIGNING_KEY_FINGERPRINT
}

teardown() {
	common_teardown
}

load_install() {
	source_script scripts/install.sh
	load_config
}

# --- CLI --------------------------------------------------------------------

@test "install: --help prints usage with exit codes" {
	run "${REPO_ROOT}/scripts/install.sh" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"--dry-run"* ]]
	[[ "$output" == *"--no-config"* ]]
	[[ "$output" == *"Exit codes"* ]]
}

@test "install: unknown option exits 2" {
	run "${REPO_ROOT}/scripts/install.sh" --frobnicate
	[ "$status" -eq 2 ]
}

@test "install: refuses to run from a git checkout (no debs/)" {
	AGD_BUNDLE_DIR="${TEST_TMP}/empty" run "${REPO_ROOT}/scripts/install.sh" --dry-run
	[ "$status" -eq 2 ]
	[[ "$output" == *"run this from an extracted bundle"* ]]
}

@test "install: invalid --installer is a usage error" {
	run "${REPO_ROOT}/scripts/install.sh" --installer yum --dry-run
	[ "$status" -eq 2 ]
}

@test "uninstall and verify: --help works" {
	run "${REPO_ROOT}/scripts/uninstall.sh" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"--purge-data"* ]]
	run "${REPO_ROOT}/scripts/verify.sh" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"--require-signature"* ]]
}

# --- Config loading -----------------------------------------------------------

@test "config: bundle.env defines the install target" {
	load_install
	[ "$AGD_OS_VERSION_ID" = "24.04" ]
	[ "$AGD_BUNDLE_DOCKER_VERSION" = "29.1.3" ]
	[ "$AGD_INSTALLER" = "apt" ]
}

@test "config: --config overrides defaults" {
	printf 'AGD_STORAGE_DRIVER=containerd\nAGD_LOG_MAX_FILE=5\n' >"${TEST_TMP}/site.env"
	source_script scripts/install.sh
	CLI_CONFIG="${TEST_TMP}/site.env"
	load_config
	[ "$AGD_STORAGE_DRIVER" = "containerd" ]
	[ "$AGD_LOG_MAX_FILE" = "5" ]
}

# --- Preflight ------------------------------------------------------------------

@test "preflight: Ubuntu 24.04 passes" {
	load_install
	write_os_release ubuntu 24.04 noble
	run preflight_os
	[ "$status" -eq 0 ]
	[[ "$output" == *"matches bundle target"* ]]
}

@test "preflight: Ubuntu 22.04 is refused with exit 3" {
	load_install
	write_os_release ubuntu 22.04 jammy
	run preflight_os
	[ "$status" -eq 3 ]
	[[ "$output" == *"targets 'ubuntu 24.04'"* ]]
}

@test "preflight: AGD_ALLOW_UNSUPPORTED_OS downgrades the OS check to a warning" {
	load_install
	write_os_release debian 12 bookworm
	AGD_ALLOW_UNSUPPORTED_OS=1 run preflight_os
	[ "$status" -eq 0 ]
	[[ "$output" == *"WARN"* ]]
}

@test "preflight: non-root is refused" {
	load_install
	AGD_EUID=1000 run preflight_root
	[ "$status" -eq 3 ]
}

@test "preflight: missing systemd is refused" {
	load_install
	AGD_SYSTEMD_RUN_DIR="${TEST_TMP}/nope" run preflight_systemd
	[ "$status" -eq 3 ]
}

@test "preflight: wrong architecture is refused" {
	load_install
	mock dpkg 'echo arm64'
	run preflight_arch
	[ "$status" -eq 3 ]
	[[ "$output" == *"'arm64'"* ]]
}

@test "preflight: conflicting distro packages are reported" {
	load_install
	mock dpkg-query '[[ "${@: -1}" == docker.io ]] && printf "install ok installed" || exit 1'
	run preflight_conflicts
	[ "$status" -eq 3 ]
	[[ "$output" == *"docker.io"* ]]
}

# --- Rendering --------------------------------------------------------------------

@test "daemon.json (overlay2 default): BuildKit, rotation, systemd cgroups" {
	command -v jq >/dev/null || skip "jq not installed"
	load_install
	compute_render_vars
	render_template "${REPO_ROOT}/config/docker-daemon.json.tmpl" "${TEST_TMP}/daemon.json"
	run jq -r '."storage-driver", .features.buildkit, .features."containerd-snapshotter", ."exec-opts"[0], ."log-opts"."max-size", ."log-opts"."max-file", ."live-restore"' "${TEST_TMP}/daemon.json"
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = "overlay2" ]
	[ "${lines[1]}" = "true" ]
	[ "${lines[2]}" = "false" ]
	[ "${lines[3]}" = "native.cgroupdriver=systemd" ]
	[ "${lines[4]}" = "10m" ]
	[ "${lines[5]}" = "3" ]
	[ "${lines[6]}" = "true" ]
}

@test "daemon.json (containerd image store): no storage-driver key, snapshotter on" {
	command -v jq >/dev/null || skip "jq not installed"
	load_install
	AGD_STORAGE_DRIVER=containerd
	compute_render_vars
	render_template "${REPO_ROOT}/config/docker-daemon.json.tmpl" "${TEST_TMP}/daemon.json"
	run jq -r 'has("storage-driver"), .features."containerd-snapshotter"' "${TEST_TMP}/daemon.json"
	[ "${lines[0]}" = "false" ]
	[ "${lines[1]}" = "true" ]
}

@test "daemon.json: invalid knobs are rejected with exit 6" {
	load_install
	AGD_STORAGE_DRIVER=btrfs
	run compute_render_vars
	[ "$status" -eq 6 ]
	AGD_STORAGE_DRIVER=overlay2
	AGD_LOG_MAX_SIZE=lots
	run compute_render_vars
	[ "$status" -eq 6 ]
}

@test "containerd config.toml: SystemdCgroup on, CRI disabled by default" {
	load_install
	compute_render_vars
	render_template "${REPO_ROOT}/config/containerd-config.toml.tmpl" "${TEST_TMP}/config.toml"
	run cat "${TEST_TMP}/config.toml"
	[[ "$output" == *"version = 3"* ]]
	[[ "$output" == *"SystemdCgroup = true"* ]]
	[[ "$output" == *'disabled_plugins = ["io.containerd.grpc.v1.cri"]'* ]]
}

@test "containerd config.toml: CRI can be enabled" {
	load_install
	AGD_CONTAINERD_ENABLE_CRI=true
	compute_render_vars
	render_template "${REPO_ROOT}/config/containerd-config.toml.tmpl" "${TEST_TMP}/config.toml"
	run cat "${TEST_TMP}/config.toml"
	[[ "$output" != *"disabled_plugins"* ]]
}

@test "containerd config.toml: migrates to the native schema and keeps SystemdCgroup" {
	command -v containerd >/dev/null || skip "containerd not installed"
	load_install
	compute_render_vars
	render_template "${REPO_ROOT}/config/containerd-config.toml.tmpl" "${TEST_TMP}/config.toml"
	run migrate_containerd_config "${TEST_TMP}/config.toml"
	[ "$status" -eq 0 ]
	grep -q 'SystemdCgroup = true' "${TEST_TMP}/config.toml"
	grep -q 'io.containerd.grpc.v1.cri' "${TEST_TMP}/config.toml"
}

@test "templates: an unset variable fails loudly" {
	load_install
	printf '{"x": "${AGD_DOES_NOT_EXIST}"}\n' >"${TEST_TMP}/t.tmpl"
	run render_template "${TEST_TMP}/t.tmpl" "${TEST_TMP}/out"
	[ "$status" -eq 6 ]
	[[ "$output" == *"AGD_DOES_NOT_EXIST"* ]]
}

@test "templates: values containing & and / are inserted literally" {
	load_install
	printf 'a=${AGD_T}\n' >"${TEST_TMP}/t.tmpl"
	AGD_T='x&y/z'
	render_template "${TEST_TMP}/t.tmpl" "${TEST_TMP}/out"
	[ "$(cat "${TEST_TMP}/out")" = "a=x&y/z" ]
}

# --- Verification -------------------------------------------------------------------

@test "verify: intact bundle passes" {
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}"
	[ "$status" -eq 0 ]
	[[ "$output" == *"no unlisted files"* ]]
	[[ "$output" == *"authenticity NOT checked"* ]]
}

@test "verify: a modified .deb fails with exit 4" {
	echo tampered >>"${BUNDLE}/debs/libfoo1_1.0-1_amd64.deb"
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}"
	[ "$status" -eq 4 ]
}

@test "verify: an injected, unlisted .deb fails with exit 4" {
	echo evil >"${BUNDLE}/debs/evil_1.0_amd64.deb"
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}"
	[ "$status" -eq 4 ]
	[[ "$output" == *"evil_1.0_amd64.deb"* ]]
}

@test "verify: --require-signature fails on an unsigned bundle" {
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --require-signature
	[ "$status" -eq 4 ]
}

@test "verify: GPG signature from the pinned key passes; wrong pin fails" {
	command -v gpg >/dev/null || skip "gpg not installed"
	gen_test_key
	local fpr=${TEST_FPR}
	gpg --batch --armor --export "${fpr}" >"${BUNDLE}/keys/release-signing-key.asc"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	gpg --batch --yes --armor --detach-sign --output "${BUNDLE}/SHA256SUMS.asc" "${BUNDLE}/SHA256SUMS"

	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --fingerprint "${fpr}" --require-signature
	[ "$status" -eq 0 ]
	[[ "$output" == *"signed by pinned key"* ]]

	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --fingerprint 0000000000000000000000000000000000000000
	[ "$status" -eq 4 ]

	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --require-signature
	[ "$status" -eq 4 ]
	[[ "$output" == *"No signer fingerprint pinned"* ]]
}

@test "verify: the fingerprint pinned in the bundle's defaults.env is enforced" {
	command -v gpg >/dev/null || skip "gpg not installed"
	gen_test_key
	gpg --batch --armor --export "${TEST_FPR}" >"${BUNDLE}/keys/release-signing-key.asc"
	sed -i "s/^AGD_SIGNING_KEY_FINGERPRINT=.*/AGD_SIGNING_KEY_FINGERPRINT=0000000000000000000000000000000000000000/" "${BUNDLE}/config/defaults.env"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	gpg --batch --yes --armor --detach-sign --output "${BUNDLE}/SHA256SUMS.asc" "${BUNDLE}/SHA256SUMS"
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}"
	[ "$status" -eq 4 ]
	[[ "$output" == *"not the pinned key 0000000000000000000000000000000000000000"* ]]

	sed -i "s/^AGD_SIGNING_KEY_FINGERPRINT=.*/AGD_SIGNING_KEY_FINGERPRINT=${TEST_FPR}/" "${BUNDLE}/config/defaults.env"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	gpg --batch --yes --armor --detach-sign --output "${BUNDLE}/SHA256SUMS.asc" "${BUNDLE}/SHA256SUMS"
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --require-signature
	[ "$status" -eq 0 ]
	[[ "$output" == *"signed by pinned key"* ]]
}

@test "verify: without gpg, falls back to gpgv with the binary keyring" {
	command -v gpg >/dev/null || skip "gpg not installed"
	command -v gpgv >/dev/null || skip "gpgv not installed"
	gen_test_key
	local fpr=${TEST_FPR}
	gpg --batch --armor --export "${fpr}" >"${BUNDLE}/keys/release-signing-key.asc"
	gpg --batch --export "${fpr}" >"${BUNDLE}/keys/release-signing-key.gpg"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	gpg --batch --yes --armor --detach-sign --output "${BUNDLE}/SHA256SUMS.asc" "${BUNDLE}/SHA256SUMS"

	AGD_GPG=/nonexistent/gpg run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --fingerprint "${fpr}" --require-signature
	[ "$status" -eq 0 ]
	[[ "$output" == *"signed by pinned key"* ]]

	AGD_GPG=/nonexistent/gpg run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --fingerprint 0000000000000000000000000000000000000000
	[ "$status" -eq 4 ]
}

@test "verify: without gpg and without a binary keyring, explains what is missing" {
	command -v gpg >/dev/null || skip "gpg not installed"
	command -v gpgv >/dev/null || skip "gpgv not installed"
	gen_test_key
	gpg --batch --armor --export "${TEST_FPR}" >"${BUNDLE}/keys/release-signing-key.asc"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	gpg --batch --yes --armor --detach-sign --output "${BUNDLE}/SHA256SUMS.asc" "${BUNDLE}/SHA256SUMS"
	AGD_GPG=/nonexistent/gpg run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}"
	[ "$status" -eq 4 ]
	[[ "$output" == *"binary keyring"* ]]
}

@test "verify: tampered SHA256SUMS breaks the signature" {
	command -v gpg >/dev/null || skip "gpg not installed"
	gen_test_key
	local fpr=${TEST_FPR}
	gpg --batch --armor --export "${fpr}" >"${BUNDLE}/keys/release-signing-key.asc"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	gpg --batch --yes --armor --detach-sign --output "${BUNDLE}/SHA256SUMS.asc" "${BUNDLE}/SHA256SUMS"
	# Attacker swaps a deb AND regenerates SHA256SUMS, but cannot re-sign.
	echo evil >"${BUNDLE}/debs/libfoo1_1.0-1_amd64.deb"
	(cd "${BUNDLE}" && find . -type f ! -name 'SHA256SUMS*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
	run "${BUNDLE}/verify.sh" --bundle-dir "${BUNDLE}" --fingerprint "${fpr}"
	[ "$status" -eq 4 ]
	[[ "$output" == *"INVALID"* ]]
}

@test "verify: tarball mode checks the .sha256 sidecar" {
	local t="${TEST_TMP}/kit.tar.gz"
	tar -C "${TEST_TMP}" -czf "$t" bundle
	(cd "${TEST_TMP}" && sha256sum kit.tar.gz >kit.tar.gz.sha256)
	run "${REPO_ROOT}/scripts/verify.sh" --tarball "$t"
	[ "$status" -eq 0 ]
	echo x >>"$t"
	run "${REPO_ROOT}/scripts/verify.sh" --tarball "$t"
	[ "$status" -eq 4 ]
}

# --- dpkg installer mode ------------------------------------------------------------

@test "dpkg mode: skips packages installed at same/newer version, keeps the rest" {
	command -v dpkg >/dev/null || skip "dpkg not installed (needed for --compare-versions)"
	load_install
	mock_dpkg_deb
	# libfoo1 newer on the host, containerd.io older, docker-ce absent.
	printf 'libfoo1 2.0-1\ncontainerd.io 1.7.0-1\n' >"${TEST_TMP}/status"
	mock_dpkg_query "${TEST_TMP}/status"
	run dpkg_install_set
	[ "$status" -eq 0 ]
	[[ "$output" == *"docker-ce_"* ]]
	[[ "$output" == *"containerd.io_"* ]]
	[[ "$output" != *"libfoo1_"* ]]
}

# --- uninstall ------------------------------------------------------------------------

@test "uninstall: restore_tree restores files and removes ones that did not exist" {
	source_script scripts/uninstall.sh
	local root="${TEST_TMP}/backup" live="${TEST_TMP}/live"
	mkdir -p "${root}${live}" "${live}"
	echo original >"${root}${live}/daemon.json"
	: >"${root}${live}/config.toml.absent"
	echo changed >"${live}/daemon.json"
	echo created >"${live}/config.toml"
	restore_tree "${root}"
	[ "$(cat "${live}/daemon.json")" = "original" ]
	[ ! -e "${live}/config.toml" ]
}

@test "uninstall: invalid rollback run id is rejected" {
	run "${REPO_ROOT}/scripts/uninstall.sh" --rollback '../../etc' --dry-run
	[ "$status" -eq 2 ]
}
