#!/usr/bin/env bash
#
# build-bundle.sh - build a verified offline Docker CE bundle on a CONNECTED machine.
#
# The dependency closure is resolved inside a clean container of the target OS
# (config/targets/<target>.env -> AGD_BUILDER_IMAGE), against the image's
# pristine dpkg state, so the result does not depend on what happens to be
# installed on the build host. Output: one .tar.gz plus .sha256 (and .asc when
# signing) in AGD_OUTPUT_DIR.
#
# Requires: bash >= 4.4, docker or podman, GNU tar, gzip, sha256sum; gpg when signing.

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "${SCRIPT_DIR}/.." && pwd)
# shellcheck source=scripts/lib/logging.sh
source "${SCRIPT_DIR}/lib/logging.sh"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
	cat <<'EOF'
Usage: build-bundle.sh [OPTIONS]

Build an offline Docker CE bundle for an air-gapped target. Run on a machine
with internet access and docker (or podman).

Options:
  -d, --docker-version VER   Docker CE version or stream: 29, 29.1, 29.1.3
                             (default: AGD_DOCKER_VERSION from config/defaults.env)
  -t, --target NAME          Target definition in config/targets/ (default: ubuntu-24.04)
      --codename NAME        Override the target's OS codename (advanced)
  -a, --arch ARCH            Architecture (Phase 1: amd64 only)
  -o, --output-dir DIR       Where to write the bundle (default: dist)
  -c, --config FILE          Extra KEY=VALUE file overriding config/defaults.env
      --sign-key KEYID       GPG key to sign SHA256SUMS and the tarball with
      --no-sign              Do not sign, even if AGD_SIGN_KEY is set
      --runtime NAME         Container runtime: docker | podman (default: docker)
      --builder-image IMG    Override the clean builder image (pin by digest!)
      --keep-workdir         Keep the temporary work directory for debugging
  -v, --verbose              Debug logging
  -h, --help                 Show this help

Environment:
  AGD_GPG_PASSPHRASE         Passphrase for the signing key (CI); uses loopback pinentry
  SOURCE_DATE_EPOCH          Timestamp for reproducible archives (default: last commit)

Examples:
  ./scripts/build-bundle.sh
  ./scripts/build-bundle.sh --docker-version 29.1.3 --sign-key 0xDEADBEEF
  make bundle DOCKER_VERSION=29

Exit codes: 0 ok, 2 usage, 3 missing tool, 8 build failed (see docs/USAGE.md).
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
CLI_DOCKER_VERSION=""
CLI_TARGET=""
CLI_CODENAME=""
CLI_ARCH=""
CLI_OUTPUT_DIR=""
CLI_CONFIG=""
CLI_SIGN_KEY=""
CLI_RUNTIME=""
CLI_BUILDER_IMAGE=""
NO_SIGN=0
KEEP_WORKDIR=0
IN_CONTAINER=0
CONTAINER_OUT=""

parse_args() {
	while (($#)); do
		case "$1" in
		-d | --docker-version)
			CLI_DOCKER_VERSION=${2:?$1 needs a value}
			shift
			;;
		-t | --target)
			CLI_TARGET=${2:?$1 needs a value}
			shift
			;;
		--codename)
			CLI_CODENAME=${2:?$1 needs a value}
			shift
			;;
		-a | --arch)
			CLI_ARCH=${2:?$1 needs a value}
			shift
			;;
		-o | --output-dir)
			CLI_OUTPUT_DIR=${2:?$1 needs a value}
			shift
			;;
		-c | --config)
			CLI_CONFIG=${2:?$1 needs a value}
			shift
			;;
		--sign-key)
			CLI_SIGN_KEY=${2:?$1 needs a value}
			shift
			;;
		--no-sign) NO_SIGN=1 ;;
		--runtime)
			CLI_RUNTIME=${2:?$1 needs a value}
			shift
			;;
		--builder-image)
			CLI_BUILDER_IMAGE=${2:?$1 needs a value}
			shift
			;;
		--keep-workdir) KEEP_WORKDIR=1 ;;
		-v | --verbose) AGD_LOG_LEVEL=DEBUG ;;
		-h | --help)
			usage
			exit "${EXIT_OK}"
			;;
		# Internal: the second stage, executed inside the builder container.
		--in-container) IN_CONTAINER=1 ;;
		--out)
			CONTAINER_OUT=${2:?$1 needs a value}
			shift
			;;
		*)
			log_error "Unknown option: $1"
			usage >&2
			exit "${EXIT_USAGE}"
			;;
		esac
		shift
	done
}

load_config() {
	agd_load_env "${REPO_ROOT}/config/defaults.env"
	[[ -n "${CLI_CONFIG}" ]] && agd_load_env "${CLI_CONFIG}" override
	[[ -n "${CLI_TARGET}" ]] && AGD_TARGET=${CLI_TARGET}
	agd_load_target "${REPO_ROOT}/config"

	[[ -n "${CLI_DOCKER_VERSION}" ]] && AGD_DOCKER_VERSION=${CLI_DOCKER_VERSION}
	[[ -n "${CLI_CODENAME}" ]] && AGD_OS_CODENAME=${CLI_CODENAME}
	[[ -n "${CLI_ARCH}" ]] && AGD_ARCH=${CLI_ARCH}
	[[ -n "${CLI_OUTPUT_DIR}" ]] && AGD_OUTPUT_DIR=${CLI_OUTPUT_DIR}
	[[ -n "${CLI_SIGN_KEY}" ]] && AGD_SIGN_KEY=${CLI_SIGN_KEY}
	[[ -n "${CLI_RUNTIME}" ]] && AGD_CONTAINER_RUNTIME=${CLI_RUNTIME}
	[[ -n "${CLI_BUILDER_IMAGE}" ]] && AGD_BUILDER_IMAGE=${CLI_BUILDER_IMAGE}
	((NO_SIGN)) && AGD_SIGN_KEY=""
	return 0
}

validate_config() {
	if [[ "${AGD_ARCH}" != "amd64" ]]; then
		die "Architecture '${AGD_ARCH}' is not supported yet (Phase 1: amd64 only)" "${EXIT_USAGE}"
	fi
	case "${AGD_CONTAINER_RUNTIME}" in
	docker | podman) ;;
	*) die "Unsupported container runtime '${AGD_CONTAINER_RUNTIME}' (docker|podman)" "${EXIT_USAGE}" ;;
	esac
	# Validates the version format early (dies on garbage).
	agd_match_docker_version "${AGD_DOCKER_VERSION}" </dev/null >/dev/null || true
	return 0
}

# ===========================================================================
# Stage 2: inside the clean builder container
# ===========================================================================

container_main() {
	local out=${CONTAINER_OUT:?--out is required with --in-container}
	export DEBIAN_FRONTEND=noninteractive

	log_info "container: snapshotting pristine dpkg status of ${AGD_OS_ID:-?} ${AGD_OS_CODENAME}"
	cp /var/lib/dpkg/status /tmp/pristine-status

	log_info "container: installing build tooling (not part of the bundle)"
	apt-get update -qq
	apt-get install -y -qq --no-install-recommends ca-certificates curl gnupg apt-utils >/dev/null

	log_info "container: fetching Docker apt signing key"
	curl -fsSL --retry 3 "${AGD_DOCKER_APT_URL}/gpg" -o /tmp/docker.asc
	local fpr
	fpr=$(gpg --show-keys --with-colons /tmp/docker.asc 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
	if [[ "${fpr}" != "${AGD_DOCKER_GPG_FINGERPRINT}" ]]; then
		die "Docker apt key fingerprint mismatch: got '${fpr}', expected '${AGD_DOCKER_GPG_FINGERPRINT}'" "${EXIT_BUILD}"
	fi
	log_info "container: Docker apt key fingerprint verified (${fpr})"
	install -d -m 0755 /etc/apt/keyrings
	gpg --dearmor </tmp/docker.asc >/etc/apt/keyrings/docker.gpg
	printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] %s %s %s\n' \
		"${AGD_ARCH}" "${AGD_DOCKER_APT_URL}" "${AGD_OS_CODENAME}" "${AGD_DOCKER_APT_CHANNEL}" \
		>/etc/apt/sources.list.d/docker.list
	apt-get update -qq

	log_info "container: resolving Docker CE '${AGD_DOCKER_VERSION}'"
	local docker_ver
	if ! docker_ver=$(apt-cache madison docker-ce | awk '{ print $3 }' | agd_match_docker_version "${AGD_DOCKER_VERSION}"); then
		log_error "Available docker-ce versions:"
		apt-cache madison docker-ce | awk '{ print "  " $3 }' | head -n 15 >&2
		die "No docker-ce version matches '${AGD_DOCKER_VERSION}' for ${AGD_OS_CODENAME}" "${EXIT_BUILD}"
	fi
	if ! apt-cache madison docker-ce-cli | awk '{ print $3 }' | grep -qxF "${docker_ver}"; then
		die "docker-ce-cli ${docker_ver} is not available; refusing to mix CLI/daemon versions" "${EXIT_BUILD}"
	fi
	log_info "container: selected docker-ce ${docker_ver}"

	local -a specs=("docker-ce=${docker_ver}" "docker-ce-cli=${docker_ver}"
		containerd.io docker-buildx-plugin docker-compose-plugin)
	local extra
	for extra in ${AGD_EXTRA_PACKAGES}; do specs+=("${extra}"); done

	log_info "container: downloading transitive closure of: ${specs[*]}"
	mkdir -p "${out}/debs/partial"
	# Dir::State::status -> pristine snapshot: apt resolves as if the build tooling
	# installed above did not exist, so nothing the target needs is skipped.
	if ! apt-get install --download-only -y -q --no-install-recommends \
		-o Dir::State::status=/tmp/pristine-status \
		-o Dir::Cache::Archives="${out}/debs" \
		"${specs[@]}"; then
		die "apt could not resolve/download the dependency closure (see output above)" "${EXIT_BUILD}"
	fi
	rm -rf "${out}/debs/partial" "${out}/debs/lock"

	local pkg
	for pkg in ${AGD_CORE_PACKAGES} ${AGD_EXTRA_PACKAGES}; do
		if ! compgen -G "${out}/debs/${pkg}_*.deb" >/dev/null; then
			# An extra package may legitimately be part of the pristine image.
			if grep -qx "Package: ${pkg}" /tmp/pristine-status; then
				log_info "container: ${pkg} is part of the base image; not bundled"
				continue
			fi
			if [[ " ${AGD_CORE_PACKAGES} " == *" ${pkg} "* ]]; then
				die "Core package ${pkg} missing from download set" "${EXIT_BUILD}"
			fi
			log_warn "container: extra package ${pkg} not downloaded (already in base image?)"
		fi
	done

	log_info "container: generating local apt repository index"
	(
		cd "${out}/debs"
		apt-ftparchive packages . >Packages
		gzip -9nkf Packages
		apt-ftparchive release . >Release
	)

	{
		printf 'AGD_RESOLVED_DOCKER_PKG_VERSION=%s\n' "${docker_ver}"
		printf 'AGD_RESOLVED_INSTALL_SPECS="%s"\n' "${specs[*]}"
	} >"${out}/resolved.env"

	if [[ -n "${AGD_HOST_UID:-}" ]]; then
		chown -R "${AGD_HOST_UID}:${AGD_HOST_GID:-${AGD_HOST_UID}}" "${out}"
	fi
	log_info "container: done ($(find "${out}/debs" -name '*.deb' | wc -l) packages)"
}

# ===========================================================================
# Stage 1: on the build host
# ===========================================================================

WORKDIR=""
cleanup() {
	local rc=$?
	if [[ -n "${WORKDIR}" && -d "${WORKDIR}" ]]; then
		if ((KEEP_WORKDIR)); then
			log_info "Work directory kept: ${WORKDIR}"
		else
			rm -rf "${WORKDIR}"
		fi
	fi
	return "${rc}"
}

resolve_in_container() {
	local out=$1
	local rt=${AGD_CONTAINER_RUNTIME}
	log_info "Pulling builder image ${AGD_BUILDER_IMAGE}"
	"${rt}" pull --platform "linux/${AGD_ARCH}" "${AGD_BUILDER_IMAGE}" >/dev/null ||
		die "Could not pull ${AGD_BUILDER_IMAGE}" "${EXIT_BUILD}"

	local -a envs=()
	local v
	for v in AGD_DOCKER_VERSION AGD_ARCH AGD_OS_ID AGD_OS_CODENAME AGD_DOCKER_APT_URL \
		AGD_DOCKER_APT_CHANNEL AGD_DOCKER_GPG_FINGERPRINT AGD_EXTRA_PACKAGES AGD_LOG_LEVEL; do
		envs+=(-e "${v}=${!v}")
	done
	envs+=(-e "AGD_HOST_UID=$(id -u)" -e "AGD_HOST_GID=$(id -g)" -e "AGD_LOG_COLOR=never")

	log_info "Resolving packages inside ${AGD_BUILDER_IMAGE}"
	"${rt}" run --rm --platform "linux/${AGD_ARCH}" \
		-v "${out}:/out" \
		-v "${REPO_ROOT}/scripts:/agd/scripts:ro" \
		"${envs[@]}" \
		"${AGD_BUILDER_IMAGE}" \
		bash /agd/scripts/build-bundle.sh --in-container --out /out ||
		die "Package resolution failed inside the builder container" "${EXIT_BUILD}"
}

# bundle_name <kit-version> <docker-upstream-version>
bundle_name() {
	printf 'airgap-docker-%s-docker%s-%s-%s\n' "$1" "$2" "${AGD_TARGET}" "${AGD_ARCH}"
}

# assemble_bundle <resolved-out-dir> <stage-dir>
assemble_bundle() {
	local out=$1 stage=$2
	mkdir -p "${stage}/lib" "${stage}/config" "${stage}/keys"
	install -m 0755 "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/uninstall.sh" "${SCRIPT_DIR}/verify.sh" "${stage}/"
	install -m 0644 "${SCRIPT_DIR}"/lib/*.sh "${stage}/lib/"
	cp -R "${REPO_ROOT}/config/." "${stage}/config/"
	if compgen -G "${REPO_ROOT}/keys/*.asc" >/dev/null; then
		cp "${REPO_ROOT}"/keys/*.asc "${stage}/keys/"
		# Binary copies for targets without gpg: verify.sh falls back to gpgv,
		# which every Ubuntu/Debian system has but which cannot read armoured keys.
		local asc
		for asc in "${stage}"/keys/*.asc; do
			if command -v gpg >/dev/null 2>&1; then
				gpg --batch --yes --dearmor --output "${asc%.asc}.gpg" "${asc}"
			else
				log_warn "gpg not found on the build host: no binary keyring for $(basename "${asc}"); targets without gpg cannot check signatures"
			fi
		done
	fi
	install -m 0644 "${REPO_ROOT}/VERSION" "${REPO_ROOT}/LICENSE" "${stage}/"
	mv "${out}/debs" "${stage}/debs"
}

# write_bundle_env <stage> <kit-version> <docker-pkg-version> <install-specs>
write_bundle_env() {
	local stage=$1 kit=$2 pkgver=$3 install_specs=$4
	cat >"${stage}/bundle.env" <<EOF
# Machine-readable bundle metadata (parsed by install.sh, never sourced).
AGD_BUNDLE_KIT_VERSION=${kit}
AGD_BUNDLE_TARGET=${AGD_TARGET}
AGD_BUNDLE_OS_ID=${AGD_OS_ID}
AGD_BUNDLE_OS_VERSION_ID=${AGD_OS_VERSION_ID}
AGD_BUNDLE_OS_CODENAME=${AGD_OS_CODENAME}
AGD_BUNDLE_ARCH=${AGD_ARCH}
AGD_BUNDLE_DOCKER_VERSION=$(agd_upstream_version "${pkgver}")
AGD_BUNDLE_DOCKER_PKG_VERSION=${pkgver}
AGD_BUNDLE_INSTALL_SPECS="${install_specs}"
EOF
}

# write_manifest <stage> <kit> <pkgver> <epoch> <commit> <dirty> <image-ref>
write_manifest() {
	local stage=$1 kit=$2 pkgver=$3 epoch=$4 commit=$5 dirty=$6 image=$7
	local built_at deb first=1
	built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	{
		printf '{\n'
		printf '  "schema": 1,\n'
		printf '  "kit_version": "%s",\n' "$(json_escape "${kit}")"
		printf '  "target": {\n'
		printf '    "name": "%s",\n' "$(json_escape "${AGD_TARGET}")"
		printf '    "os": "%s",\n' "$(json_escape "${AGD_OS_ID}")"
		printf '    "version": "%s",\n' "$(json_escape "${AGD_OS_VERSION_ID}")"
		printf '    "codename": "%s",\n' "$(json_escape "${AGD_OS_CODENAME}")"
		printf '    "arch": "%s"\n' "$(json_escape "${AGD_ARCH}")"
		printf '  },\n'
		printf '  "docker": {\n'
		printf '    "requested": "%s",\n' "$(json_escape "${AGD_DOCKER_VERSION}")"
		printf '    "version": "%s",\n' "$(json_escape "$(agd_upstream_version "${pkgver}")")"
		printf '    "package_version": "%s"\n' "$(json_escape "${pkgver}")"
		printf '  },\n'
		printf '  "build": {\n'
		printf '    "timestamp": "%s",\n' "${built_at}"
		printf '    "source_date_epoch": %s,\n' "${epoch}"
		printf '    "git_commit": "%s",\n' "$(json_escape "${commit}")"
		printf '    "git_dirty": %s,\n' "${dirty}"
		printf '    "builder_image": "%s"\n' "$(json_escape "${image}")"
		printf '  },\n'
		printf '  "packages": [\n'
		for deb in "${stage}"/debs/*.deb; do
			((first)) || printf ',\n'
			first=0
			printf '    { "name": "%s", "version": "%s", "file": "debs/%s", "sha256": "%s" }' \
				"$(json_escape "$(dpkg-deb -f "${deb}" Package 2>/dev/null || basename "${deb}" | cut -d_ -f1)")" \
				"$(json_escape "$(dpkg-deb -f "${deb}" Version 2>/dev/null || basename "${deb}" | cut -d_ -f2)")" \
				"$(json_escape "$(basename "${deb}")")" \
				"$(sha256sum "${deb}" | awk '{ print $1 }')"
		done
		printf '\n  ]\n}\n'
	} >"${stage}/manifest.json"
}

write_bundle_readme() {
	local stage=$1 name=$2
	cat >"${stage}/README.txt" <<EOF
${name}

Offline Docker CE bundle produced by airgap-docker
https://github.com/Krishna7031/airgap-docker

On the air-gapped target (as root):

  sudo ./verify.sh                 # SHA256SUMS (+ GPG signature if present)
  sudo ./install.sh                # preflight, verify, install, configure, start
  sudo ./install.sh --dry-run      # show what would happen
  sudo ./uninstall.sh              # remove what install.sh added, restore config

Logs:   /var/log/airgap-docker/
State:  /var/lib/airgap-docker/
Help:   ./install.sh --help
EOF
}

# write_checksums <dir> - SHA256SUMS over every file except the sums and signature.
write_checksums() {
	local dir=$1
	# shellcheck disable=SC2094  # SHA256SUMS is excluded from find; never read while written
	(
		cd "${dir}"
		find . -type f ! -name SHA256SUMS ! -name SHA256SUMS.asc -print0 |
			LC_ALL=C sort -z |
			xargs -0 sha256sum >SHA256SUMS
	)
}

# gpg_sign <file> - detached ASCII-armoured signature -> <file>.asc
gpg_sign() {
	local file=$1
	local -a args=(--batch --yes --armor --detach-sign --local-user "${AGD_SIGN_KEY}" --output "${file}.asc")
	if [[ -n "${AGD_GPG_PASSPHRASE:-}" ]]; then
		gpg "${args[@]}" --pinentry-mode loopback --passphrase-fd 3 "${file}" 3<<<"${AGD_GPG_PASSPHRASE}"
	else
		gpg "${args[@]}" "${file}"
	fi
	log_info "Signed $(basename "${file}") -> $(basename "${file}").asc"
}

# create_tarball <parent-dir> <name> <output.tar.gz> <epoch>
# Deterministic: sorted entries, fixed mtime/owner, no gzip timestamp.
create_tarball() {
	local parent=$1 name=$2 output=$3 epoch=$4
	local tmp="${output}.tmp.$$"
	tar --sort=name \
		--mtime="@${epoch}" \
		--owner=0 --group=0 --numeric-owner \
		--format=gnu \
		-C "${parent}" -cf - "${name}" | gzip -9n >"${tmp}"
	mv -f "${tmp}" "${output}"
}

host_main() {
	load_config
	validate_config
	require_cmd "${AGD_CONTAINER_RUNTIME}" tar gzip sha256sum find sort xargs
	if ! tar --version 2>/dev/null | grep -q 'GNU tar'; then
		die "GNU tar is required for reproducible archives (on macOS: brew install gnu-tar and put gtar first in PATH)" "${EXIT_PREFLIGHT}"
	fi
	if [[ -n "${AGD_SIGN_KEY}" ]]; then
		require_cmd gpg
		gpg --batch --list-secret-keys "${AGD_SIGN_KEY}" >/dev/null 2>&1 ||
			die "Signing key '${AGD_SIGN_KEY}' not found in the GPG keyring" "${EXIT_PREFLIGHT}"
	fi

	local kit commit dirty epoch
	kit=$(agd_kit_version "${REPO_ROOT}")
	commit=$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null || echo unknown)
	dirty=false
	if [[ "${commit}" != unknown && -n "$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null)" ]]; then
		dirty=true
		log_warn "Working tree has uncommitted changes; manifest will record git_dirty=true"
	fi
	epoch=${SOURCE_DATE_EPOCH:-$(git -C "${REPO_ROOT}" log -1 --format=%ct 2>/dev/null || date +%s)}

	log_info "airgap-docker ${kit}: Docker '${AGD_DOCKER_VERSION}' for ${AGD_TARGET} (${AGD_OS_CODENAME}) ${AGD_ARCH}"

	WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/agd-build.XXXXXX")
	trap cleanup EXIT
	mkdir -p "${WORKDIR}/out" "${WORKDIR}/stage"

	resolve_in_container "${WORKDIR}/out"

	local AGD_RESOLVED_DOCKER_PKG_VERSION="" AGD_RESOLVED_INSTALL_SPECS=""
	agd_load_env "${WORKDIR}/out/resolved.env" override
	local pkgver=${AGD_RESOLVED_DOCKER_PKG_VERSION:?resolver did not report a version}
	local upstream name stage
	upstream=$(agd_upstream_version "${pkgver}")
	name=$(bundle_name "${kit}" "${upstream}")
	stage="${WORKDIR}/stage/${name}"

	log_info "Assembling ${name}"
	assemble_bundle "${WORKDIR}/out" "${stage}"
	write_bundle_env "${stage}" "${kit}" "${pkgver}" "${AGD_RESOLVED_INSTALL_SPECS}"
	local image_ref
	image_ref=$("${AGD_CONTAINER_RUNTIME}" image inspect --format '{{index .RepoDigests 0}}' "${AGD_BUILDER_IMAGE}" 2>/dev/null || echo "${AGD_BUILDER_IMAGE}")
	write_manifest "${stage}" "${kit}" "${pkgver}" "${epoch}" "${commit}" "${dirty}" "${image_ref}"
	write_bundle_readme "${stage}" "${name}"
	write_checksums "${stage}"
	[[ -n "${AGD_SIGN_KEY}" ]] && gpg_sign "${stage}/SHA256SUMS"

	mkdir -p "${AGD_OUTPUT_DIR}"
	local tarball
	tarball="$(cd "${AGD_OUTPUT_DIR}" && pwd)/${name}.tar.gz"
	[[ -e "${tarball}" ]] && log_warn "Replacing existing ${tarball}"
	create_tarball "${WORKDIR}/stage" "${name}" "${tarball}" "${epoch}"
	(cd "$(dirname "${tarball}")" && sha256sum "$(basename "${tarball}")" >"$(basename "${tarball}").sha256")
	rm -f "${tarball}.asc"
	[[ -n "${AGD_SIGN_KEY}" ]] && gpg_sign "${tarball}"

	local count size
	count=$(find "${stage}/debs" -name '*.deb' | wc -l)
	size=$(du -h "${tarball}" | cut -f1)
	log_info "Bundle ready: ${tarball} (${size}, ${count} packages, Docker ${upstream})"
	log_info "SHA256: $(cut -d' ' -f1 "${tarball}.sha256")"
	[[ -z "${AGD_SIGN_KEY}" ]] && log_warn "Bundle is NOT signed (set AGD_SIGN_KEY or --sign-key)"
	return 0
}

main() {
	trap agd_on_err ERR
	parse_args "$@"
	if ((IN_CONTAINER)); then
		container_main
	else
		host_main
	fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
