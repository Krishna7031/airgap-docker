#!/usr/bin/env bash
#
# install.sh - install and configure Docker CE from a airgap-docker bundle
# on an AIR-GAPPED Ubuntu host. Makes no network connections.
#
# Phases: preflight -> verify -> record state -> install packages ->
#         start & check daemon -> apply configuration -> enable services.
# On failure after packages start changing, uninstall.sh --rollback <run-id>
# is invoked automatically (disable with --no-rollback).
#
# Requires: bash >= 4.4, root, systemd, dpkg/apt (all present on Ubuntu 24.04).

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_DIR=${AGD_BUNDLE_DIR:-${SCRIPT_DIR}}
LIB_DIR="${SCRIPT_DIR}/lib"
if [[ -d "${SCRIPT_DIR}/config" ]]; then
	CONFIG_DIR="${SCRIPT_DIR}/config" # extracted bundle
else
	CONFIG_DIR="${SCRIPT_DIR}/../config" # repository checkout
fi
# shellcheck source=scripts/lib/logging.sh
source "${LIB_DIR}/logging.sh"
# shellcheck source=scripts/lib/common.sh
source "${LIB_DIR}/common.sh"
# shellcheck source=scripts/lib/preflight.sh
source "${LIB_DIR}/preflight.sh"

readonly TOTAL_STEPS=7
readonly DAEMON_JSON=/etc/docker/daemon.json
readonly CONTAINERD_TOML=/etc/containerd/config.toml

usage() {
	cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]

Install Docker CE from this offline bundle, apply a hardened default
configuration and start the service. Run from the extracted bundle directory.

Options:
      --dry-run             Run preflight + verification, simulate the package
                            transaction and show the config diff; change nothing
      --config FILE         KEY=VALUE file overriding config/defaults.env
                            (see docs/CONFIGURATION.md)
      --no-config           Install packages only; leave daemon.json and
                            containerd config.toml untouched
      --installer MODE      apt (default) | dpkg  (see docs/ARCHITECTURE.md)
      --key FILE            Public key for signature checks (default: keys/ in the bundle)
      --fingerprint FPR     Pin the bundle signer's GPG fingerprint (out of band)
      --require-signature   Refuse an unsigned bundle or unpinned signer
      --skip-verify         Skip checksum verification (NOT recommended)
      --no-rollback         Leave a failed install in place for debugging
  -v, --verbose             Debug logging
  -h, --help                Show this help

Exit codes:
  0  success                    5  package installation failed (rolled back)
  1  unexpected error           6  configuration/daemon start failed (rolled back)
  2  usage error                7  rollback itself failed - manual cleanup needed
  3  preflight check failed     8  (build only)
  4  bundle verification failed

Logs: /var/log/airgap-docker/install-<timestamp>.log
EOF
}

# ---------------------------------------------------------------------------
# Arguments and configuration
# ---------------------------------------------------------------------------
CLI_CONFIG=""
CLI_INSTALLER=""
CLI_FINGERPRINT=""
CLI_KEY=""
NO_CONFIG=0
SKIP_VERIFY=0
REQUIRE_SIG=0
NO_ROLLBACK=0

parse_args() {
	while (($#)); do
		case "$1" in
		--dry-run) AGD_DRY_RUN=1 ;;
		--config)
			CLI_CONFIG=${2:?$1 needs a value}
			shift
			;;
		--no-config) NO_CONFIG=1 ;;
		--installer)
			CLI_INSTALLER=${2:?$1 needs a value}
			shift
			;;
		--fingerprint)
			CLI_FINGERPRINT=${2:?$1 needs a value}
			shift
			;;
		--key)
			CLI_KEY=${2:?$1 needs a value}
			shift
			;;
		--require-signature) REQUIRE_SIG=1 ;;
		--skip-verify) SKIP_VERIFY=1 ;;
		--no-rollback) NO_ROLLBACK=1 ;;
		-v | --verbose) AGD_LOG_LEVEL=DEBUG ;;
		-h | --help)
			usage
			exit "${EXIT_OK}"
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
	agd_load_env "${CONFIG_DIR}/defaults.env"
	if [[ -r "${BUNDLE_DIR}/bundle.env" ]]; then
		agd_load_env "${BUNDLE_DIR}/bundle.env" override
		# The bundle, not the repo default, defines what this install targets.
		AGD_TARGET=${AGD_BUNDLE_TARGET}
	fi
	agd_load_target "${CONFIG_DIR}"
	if [[ -n "${AGD_BUNDLE_TARGET:-}" ]]; then
		AGD_OS_ID=${AGD_BUNDLE_OS_ID}
		AGD_OS_VERSION_ID=${AGD_BUNDLE_OS_VERSION_ID}
		AGD_ARCH=${AGD_BUNDLE_ARCH}
	fi
	if [[ -n "${CLI_CONFIG}" ]]; then
		agd_load_env "${CLI_CONFIG}" override
		log_info "Loaded overrides from ${CLI_CONFIG}"
	fi
	[[ -n "${CLI_INSTALLER}" ]] && AGD_INSTALLER=${CLI_INSTALLER}
	case "${AGD_INSTALLER}" in
	apt | dpkg) ;;
	*) die "Invalid installer '${AGD_INSTALLER}' (apt|dpkg)" "${EXIT_USAGE}" ;;
	esac
	return 0
}

# compute_render_vars - derive template values from user-facing knobs, validating them.
# The AGD_RENDER_* variables are read indirectly (${!var}) by render_template.
# shellcheck disable=SC2034
compute_render_vars() {
	case "${AGD_STORAGE_DRIVER}" in
	overlay2)
		AGD_RENDER_STORAGE_DRIVER=$'\n  "storage-driver": "overlay2",'
		AGD_RENDER_CONTAINERD_SNAPSHOTTER=false
		;;
	containerd)
		AGD_RENDER_STORAGE_DRIVER=""
		AGD_RENDER_CONTAINERD_SNAPSHOTTER=true
		;;
	*) die "AGD_STORAGE_DRIVER must be 'overlay2' or 'containerd' (got '${AGD_STORAGE_DRIVER}')" "${EXIT_CONFIG}" ;;
	esac
	case "${AGD_CGROUP_DRIVER}" in
	systemd | cgroupfs) ;;
	*) die "AGD_CGROUP_DRIVER must be 'systemd' or 'cgroupfs'" "${EXIT_CONFIG}" ;;
	esac
	[[ "${AGD_LOG_MAX_FILE}" =~ ^[0-9]+$ ]] || die "AGD_LOG_MAX_FILE must be an integer" "${EXIT_CONFIG}"
	[[ "${AGD_LOG_MAX_SIZE}" =~ ^[0-9]+[kmg]$ ]] || die "AGD_LOG_MAX_SIZE must look like 10m / 512k / 1g" "${EXIT_CONFIG}"
	[[ "${AGD_DATA_ROOT}" == /* ]] || die "AGD_DATA_ROOT must be an absolute path" "${EXIT_CONFIG}"
	if is_true "${AGD_LIVE_RESTORE}"; then AGD_RENDER_LIVE_RESTORE=true; else AGD_RENDER_LIVE_RESTORE=false; fi
	if is_true "${AGD_CONTAINERD_SYSTEMD_CGROUP}"; then AGD_CONTAINERD_SYSTEMD_CGROUP=true; else AGD_CONTAINERD_SYSTEMD_CGROUP=false; fi
	if is_true "${AGD_CONTAINERD_ENABLE_CRI}"; then
		AGD_RENDER_CONTAINERD_DISABLED_PLUGINS="# CRI plugin enabled (AGD_CONTAINERD_ENABLE_CRI=true)"
	else
		# shellcheck disable=SC2089  # literal TOML text for the template, never word-split
		AGD_RENDER_CONTAINERD_DISABLED_PLUGINS='disabled_plugins = ["io.containerd.grpc.v1.cri"]'
	fi
}

# ---------------------------------------------------------------------------
# State (rollback support)
#
#   $AGD_STATE_DIR/install.state         last run id + status
#   $AGD_STATE_DIR/packages.installed    every package any run added (cumulative)
#   $AGD_STATE_DIR/original/<path>       config as it was before the kit first touched it
#   $AGD_STATE_DIR/runs/<id>/            per-run: packages.before, backup/<path>, run.state
# ---------------------------------------------------------------------------
RUN_ID=""
RUN_DIR=""
STATE_STARTED=0

installed_packages() {
	dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^.i/ { print $2 }' | LC_ALL=C sort -u
}

state_init() {
	RUN_ID=$(agd_timestamp)
	RUN_DIR="${AGD_STATE_DIR}/runs/${RUN_ID}"
	mkdir -p "${RUN_DIR}/backup" "${AGD_STATE_DIR}/original"
	chmod 0700 "${AGD_STATE_DIR}"
	installed_packages >"${RUN_DIR}/packages.before"
	dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' 2>/dev/null |
		awk '$1 ~ /^.i/ { print $2, $3 }' | LC_ALL=C sort -k1,1 >"${RUN_DIR}/versions.before"
	local preexisted=false containerd_preexisted=false
	[[ -d "${AGD_DATA_ROOT}" ]] && preexisted=true
	[[ -d "${AGD_CONTAINERD_ROOT}" ]] && containerd_preexisted=true
	cat >"${RUN_DIR}/run.state" <<EOF
AGD_RUN_ID=${RUN_ID}
AGD_RUN_BUNDLE=$(basename "${BUNDLE_DIR}")
AGD_RUN_DOCKER_VERSION=${AGD_BUNDLE_DOCKER_VERSION:-unknown}
AGD_RUN_DATA_ROOT=${AGD_DATA_ROOT}
AGD_RUN_DATA_ROOT_PREEXISTED=${preexisted}
AGD_RUN_CONTAINERD_ROOT=${AGD_CONTAINERD_ROOT}
AGD_RUN_CONTAINERD_ROOT_PREEXISTED=${containerd_preexisted}
EOF
	state_set_status in-progress
	STATE_STARTED=1
	log_info "State recorded in ${RUN_DIR}"
}

state_set_status() {
	cat >"${AGD_STATE_DIR}/install.state" <<EOF
AGD_STATE_LAST_RUN=${RUN_ID}
AGD_STATE_STATUS=$1
AGD_STATE_UPDATED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
AGD_STATE_DATA_ROOT=${AGD_DATA_ROOT}
EOF
}

state_record_added_packages() {
	local added
	added=$(LC_ALL=C comm -13 "${RUN_DIR}/packages.before" <(installed_packages))
	printf '%s\n' "${added}" >"${RUN_DIR}/packages.added"
	{
		[[ -f "${AGD_STATE_DIR}/packages.installed" ]] && cat "${AGD_STATE_DIR}/packages.installed"
		printf '%s\n' "${added}"
	} | sed '/^$/d' | LC_ALL=C sort -u >"${AGD_STATE_DIR}/packages.installed.tmp"
	mv "${AGD_STATE_DIR}/packages.installed.tmp" "${AGD_STATE_DIR}/packages.installed"
	log_info "Packages added by this run: $(wc -w <<<"${added}")"
}

# backup_file <abs-path> - save the current file (or its absence) for this run,
# and as the "original" if the kit has never touched it before.
backup_file() {
	local path=$1 dest
	for dest in "${RUN_DIR}/backup${path}" "${AGD_STATE_DIR}/original${path}"; do
		if [[ "${dest}" == "${AGD_STATE_DIR}/original"* ]] && [[ -e "${dest}" || -e "${dest}.absent" ]]; then
			continue
		fi
		mkdir -p "$(dirname "${dest}")"
		if [[ -e "${path}" ]]; then
			cp -a "${path}" "${dest}"
		else
			: >"${dest}.absent"
		fi
	done
}

# ---------------------------------------------------------------------------
# Failure handling
# ---------------------------------------------------------------------------
on_exit() {
	local rc=$?
	[[ -n "${APT_TMP:-}" ]] && rm -rf "${APT_TMP}"
	if ((rc == 0)) || ((STATE_STARTED == 0)) || [[ "${AGD_DRY_RUN}" == 1 ]]; then
		exit "${rc}"
	fi
	state_set_status failed || true
	log_error "Installation failed (exit ${rc}) during run ${RUN_ID}"
	if ((NO_ROLLBACK)) || ! is_true "${AGD_ROLLBACK_ON_FAILURE}"; then
		log_warn "Rollback disabled. To roll back manually: sudo ${SCRIPT_DIR}/uninstall.sh --rollback ${RUN_ID}"
		exit "${rc}"
	fi
	log_warn "Rolling back run ${RUN_ID}..."
	if AGD_STATE_DIR=${AGD_STATE_DIR} AGD_LOG_FILE=${AGD_LOG_FILE} \
		"${SCRIPT_DIR}/uninstall.sh" --rollback "${RUN_ID}" --yes; then
		log_warn "Rollback complete; the system is back to its pre-install state"
		exit "${rc}"
	fi
	log_error "Rollback FAILED. See docs/TROUBLESHOOTING.md#rollback-failed"
	exit "${EXIT_ROLLBACK}"
}

dump_daemon_diagnostics() {
	log_error "docker.service did not become healthy. Last journal lines:"
	journalctl -u containerd.service -u docker.service -n 40 --no-pager 2>&1 | while IFS= read -r l; do log_error "  ${l}"; done || true
}

wait_for_docker() {
	local i
	[[ "${AGD_DRY_RUN}" == 1 ]] && return 0
	for ((i = 0; i < AGD_DAEMON_TIMEOUT; i++)); do
		if docker info >/dev/null 2>&1; then
			log_info "Docker daemon is responding (after ${i}s)"
			return 0
		fi
		sleep 1
	done
	dump_daemon_diagnostics
	return 1
}

# ---------------------------------------------------------------------------
# Package installation
# ---------------------------------------------------------------------------
APT_TMP=""

# apt_offline_opts <tmpdir> - apt options that see ONLY the bundle's local repo
# and leave the system's apt lists, caches and sources untouched.
apt_offline_opts() {
	local t=$1
	APT_OPTS=(
		-o "Dir::Etc::sourcelist=${t}/sources.list"
		-o "Dir::Etc::sourceparts=${t}/empty"
		-o "Dir::Etc::preferences=${t}/none"
		-o "Dir::Etc::preferencesparts=${t}/empty"
		-o "Dir::State::Lists=${t}/lists"
		-o "Dir::Cache=${t}/cache"
		-o "APT::Get::List-Cleanup=0"
		-o "APT::Sandbox::User=root"
		-o "Acquire::Languages=none"
		-o "Dpkg::Options::=--force-confdef"
		-o "Dpkg::Options::=--force-confold"
	)
}

install_packages_apt() {
	local repo="${BUNDLE_DIR}/debs"
	[[ -f "${repo}/Packages" ]] || die "Bundle has no debs/Packages index" "${EXIT_INSTALL}"
	APT_TMP=$(mktemp -d "${TMPDIR:-/tmp}/agd-apt.XXXXXX")
	mkdir -p "${APT_TMP}/lists/partial" "${APT_TMP}/cache/archives/partial" "${APT_TMP}/empty"
	# trusted=yes: authenticity of the repo comes from SHA256SUMS (+ GPG) verified
	# in step 2, which covers Packages, Release and every .deb.
	printf 'deb [trusted=yes] file:%s ./\n' "${repo}" >"${APT_TMP}/sources.list"
	local -a APT_OPTS
	apt_offline_opts "${APT_TMP}"

	local -a specs
	read -r -a specs <<<"${AGD_BUNDLE_INSTALL_SPECS:?bundle.env has no AGD_BUNDLE_INSTALL_SPECS}"

	log_info "Indexing local repository ${repo}"
	local out
	if ! out=$(apt-get "${APT_OPTS[@]}" -q update 2>&1); then
		apt_fail "apt could not read the bundle's local repository" "${out}"
	fi
	log_debug "${out}"

	if [[ "${AGD_DRY_RUN}" == 1 ]]; then
		if ! out=$(apt-get "${APT_OPTS[@]}" -s -y --no-install-recommends install "${specs[@]}" 2>&1); then
			apt_fail "apt simulation failed" "${out}"
		fi
		log_info "[dry-run] apt would perform:"
		{ grep -E '^(Inst|Conf|Remv)' <<<"${out}" || echo "(nothing to do: everything already installed)"; } |
			while IFS= read -r l; do log_info "  ${l}"; done
		return 0
	fi

	log_info "Installing: ${specs[*]}"
	if ! out=$(DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" -y -q --no-install-recommends install "${specs[@]}" 2>&1); then
		apt_fail "apt failed to install from the bundle" "${out}"
	fi
	log_lines INFO "apt" "${out}"
}

# apt_fail <message> <apt-output> - log apt's output, add a hint, exit EXIT_INSTALL.
apt_fail() {
	local msg=$1 out=$2 l
	log_lines ERROR "apt" "${out}"
	if grep -q 'DOWNGRADED\|downgraded' <<<"${out}"; then
		log_error "The installed Docker packages are NEWER than this bundle. Downgrades are refused on purpose:"
		log_error "use a bundle >= the installed version, or run uninstall.sh first."
	elif grep -q 'Unable to locate package\|Depends:' <<<"${out}"; then
		log_error "The bundle does not satisfy a dependency on this host; see docs/TROUBLESHOOTING.md#unmet-dependencies"
	fi
	die "${msg}" "${EXIT_INSTALL}"
}

# dpkg_install_set - print .deb paths not already installed at >= the bundled version.
dpkg_install_set() {
	local deb pkg ver status
	for deb in "${BUNDLE_DIR}"/debs/*.deb; do
		pkg=$(dpkg-deb -f "${deb}" Package)
		ver=$(dpkg-deb -f "${deb}" Version)
		status=$(dpkg-query -W -f='${Status}|${Version}' "${pkg}" 2>/dev/null || true)
		if [[ "${status%%|*}" == "install ok installed" ]] && dpkg --compare-versions "${status#*|}" ge "${ver}"; then
			log_debug "skip ${pkg} ${ver} (installed: ${status#*|})"
			continue
		fi
		printf '%s\n' "${deb}"
	done
}

install_packages_dpkg() {
	local -a todo
	mapfile -t todo < <(dpkg_install_set)
	if ((${#todo[@]} == 0)); then
		log_info "All bundled packages already installed at the same or newer version"
		return 0
	fi
	log_info "dpkg will install ${#todo[@]} package(s)"
	# One dpkg invocation: dpkg unpacks everything, then configures in dependency order.
	if ! agd_run env DEBIAN_FRONTEND=noninteractive dpkg --force-confold -i "${todo[@]}"; then
		die "dpkg -i failed; unmet dependencies usually mean the target needs --installer apt" "${EXIT_INSTALL}"
	fi
}

# ---------------------------------------------------------------------------
# Daemon and configuration
# ---------------------------------------------------------------------------
start_daemon() {
	agd_run systemctl daemon-reload
	agd_run systemctl start containerd.service
	agd_run systemctl start docker.service
	wait_for_docker || die "Docker daemon failed to start with package defaults" "${EXIT_INSTALL}"
}

warn_storage_switch() {
	local root=${AGD_DATA_ROOT}
	if [[ "${AGD_STORAGE_DRIVER}" == containerd && -d "${root}/overlay2" ]] &&
		[[ -n "$(ls -A "${root}/overlay2" 2>/dev/null)" ]]; then
		log_warn "Existing overlay2 data in ${root}: images/containers there are hidden (not deleted) while the containerd image store is active"
	fi
	if [[ "${AGD_STORAGE_DRIVER}" == overlay2 && -d /var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots ]] &&
		[[ -n "$(ls -A /var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots 2>/dev/null)" ]]; then
		log_warn "Existing containerd image store data found: those images are hidden (not deleted) while overlay2 is active"
	fi
}

# render_configs <outdir> - render both templates into outdir and validate them.
render_configs() {
	local out=$1
	compute_render_vars
	render_template "${CONFIG_DIR}/docker-daemon.json.tmpl" "${out}/daemon.json"
	render_template "${CONFIG_DIR}/containerd-config.toml.tmpl" "${out}/config.toml"

	if command -v dockerd >/dev/null 2>&1; then
		dockerd --validate --config-file="${out}/daemon.json" >/dev/null 2>&1 ||
			die "Rendered daemon.json rejected by 'dockerd --validate'" "${EXIT_CONFIG}"
		log_info "daemon.json validated by dockerd"
	elif command -v python3 >/dev/null 2>&1; then
		python3 -m json.tool "${out}/daemon.json" >/dev/null ||
			die "Rendered daemon.json is not valid JSON" "${EXIT_CONFIG}"
	fi
}

containerd_major() {
	command -v containerd >/dev/null 2>&1 || {
		echo 0
		return
	}
	containerd --version 2>/dev/null | awk '{ v = $3; sub(/^v/, "", v); split(v, p, "."); print p[1] + 0 }'
}

# migrate_containerd_config <file> - the template uses schema v3 (containerd 2.0);
# newer containerd 2.x releases use a later schema and log a migration warning on
# every start. `containerd config migrate` rewrites it in the installed version's
# native schema (with defaults made explicit), then the result is validated.
migrate_containerd_config() {
	local file=$1 migrated="${1}.migrated" schema
	if containerd --config "${file}" config migrate >"${migrated}" 2>/dev/null && [[ -s "${migrated}" ]]; then
		schema=$(awk -F' = ' '$1 == "version" { print $2; exit }' "${migrated}")
		{
			printf '# Managed by airgap-docker: rendered from config/containerd-config.toml.tmpl,\n'
			printf '# then converted to schema version %s with "containerd config migrate".\n' "${schema:-?}"
			printf '# Local edits are overwritten by the next install; use --config to change values.\n'
			printf '# Drop-in files in /etc/containerd/conf.d/ (if imported below) survive reinstalls.\n\n'
			cat "${migrated}"
		} >"${file}"
		log_info "containerd config converted to native schema version ${schema:-?}"
	else
		log_warn "containerd config migrate unavailable; installing the schema-3 template as rendered"
	fi
	rm -f "${migrated}"
	containerd --config "${file}" config dump >/dev/null 2>&1 ||
		die "Rendered containerd config.toml rejected by 'containerd config dump'" "${EXIT_CONFIG}"
	grep -q 'SystemdCgroup = true' "${file}" || [[ "${AGD_CONTAINERD_SYSTEMD_CGROUP}" != true ]] ||
		die "SystemdCgroup=true was lost while converting the containerd config" "${EXIT_CONFIG}"
	log_info "containerd config.toml validated"
}

show_diff() {
	local current=$1 new=$2
	if [[ -f "${current}" ]]; then
		if diff -q "${current}" "${new}" >/dev/null 2>&1; then
			log_info "${current}: unchanged"
			return
		fi
		diff -u "${current}" "${new}" 2>&1 | while IFS= read -r l; do log_info "  ${l}"; done || true
	else
		log_info "${current}: will be created"
	fi
}

apply_config() {
	local tmp
	tmp=$(mktemp -d "${TMPDIR:-/tmp}/agd-cfg.XXXXXX")
	render_configs "${tmp}"
	warn_storage_switch

	local cmaj write_containerd=1
	cmaj=$(containerd_major)
	if ((cmaj > 0 && cmaj < 2)); then
		log_warn "containerd ${cmaj}.x detected; config.toml template targets containerd 2.x - leaving ${CONTAINERD_TOML} untouched"
		write_containerd=0
	elif ((cmaj >= 2)); then
		migrate_containerd_config "${tmp}/config.toml"
	fi

	show_diff "${DAEMON_JSON}" "${tmp}/daemon.json"
	((write_containerd)) && show_diff "${CONTAINERD_TOML}" "${tmp}/config.toml"

	if [[ "${AGD_DRY_RUN}" == 1 ]]; then
		log_info "[dry-run] would write ${DAEMON_JSON}$( ((write_containerd)) && echo " and ${CONTAINERD_TOML}") and restart containerd + docker"
		rm -rf "${tmp}"
		return 0
	fi

	backup_file "${DAEMON_JSON}"
	install -D -m 0644 "${tmp}/daemon.json" "${DAEMON_JSON}"
	if ((write_containerd)); then
		backup_file "${CONTAINERD_TOML}"
		install -D -m 0644 "${tmp}/config.toml" "${CONTAINERD_TOML}"
	fi
	rm -rf "${tmp}"

	log_info "Restarting containerd and docker with the new configuration"
	systemctl restart containerd.service
	systemctl restart docker.service
	wait_for_docker || die "Docker daemon failed to start with the new configuration" "${EXIT_CONFIG}"
}

enable_and_check() {
	agd_run systemctl enable containerd.service docker.service docker.socket
	[[ "${AGD_DRY_RUN}" == 1 ]] && return 0

	local info
	info=$(docker info --format '{{.ServerVersion}}|{{.Driver}}|{{.CgroupDriver}}|{{.CgroupVersion}}' 2>/dev/null) ||
		die "docker info failed after enabling services" "${EXIT_INSTALL}"
	IFS='|' read -r server driver cgdriver cgversion <<<"${info}"
	log_info "Docker ${server}: storage=${driver} cgroup-driver=${cgdriver} cgroup=v${cgversion}"
	if [[ -n "${AGD_BUNDLE_DOCKER_VERSION:-}" && "${server}" != "${AGD_BUNDLE_DOCKER_VERSION}" ]]; then
		log_warn "Running daemon is ${server}, bundle contains ${AGD_BUNDLE_DOCKER_VERSION}"
	fi
	if ((!NO_CONFIG)) && [[ "${cgdriver}" != "${AGD_CGROUP_DRIVER}" ]]; then
		die "Daemon reports cgroup driver '${cgdriver}', expected '${AGD_CGROUP_DRIVER}'" "${EXIT_CONFIG}"
	fi
	log_info "$(docker buildx version 2>/dev/null || echo 'buildx: NOT available')"
	log_info "$(docker compose version 2>/dev/null || echo 'compose: NOT available')"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
	trap agd_on_err ERR
	parse_args "$@"
	load_config

	if [[ "${AGD_DRY_RUN}" != 1 ]]; then
		log_init_file "${AGD_LOG_DIR}/install-$(agd_timestamp).log" ||
			log_warn "Could not create log file in ${AGD_LOG_DIR}"
	fi
	log_info "airgap-docker install: bundle $(basename "${BUNDLE_DIR}") (Docker ${AGD_BUNDLE_DOCKER_VERSION:-?}, installer=${AGD_INSTALLER}$([[ "${AGD_DRY_RUN}" == 1 ]] && echo ', DRY RUN'))"
	[[ -d "${BUNDLE_DIR}/debs" ]] || die "No debs/ directory next to install.sh: run this from an extracted bundle, not the git checkout" "${EXIT_USAGE}"

	log_step 1 "${TOTAL_STEPS}" "Preflight checks"
	if [[ "${AGD_DRY_RUN}" == 1 && "${AGD_EUID:-${EUID}}" -ne 0 ]]; then
		log_warn "preflight: not root (allowed for --dry-run only)"
		preflight_commands
		preflight_os
		preflight_arch
		preflight_systemd
		preflight_cgroup
		preflight_kernel
		preflight_conflicts
	else
		preflight_all
	fi

	log_step 2 "${TOTAL_STEPS}" "Verifying bundle"
	if ((SKIP_VERIFY)); then
		log_warn "Checksum verification SKIPPED (--skip-verify)"
	else
		local -a vargs=(--bundle-dir "${BUNDLE_DIR}")
		((REQUIRE_SIG)) && vargs+=(--require-signature)
		[[ -n "${CLI_FINGERPRINT}" ]] && vargs+=(--fingerprint "${CLI_FINGERPRINT}")
		[[ -n "${CLI_KEY}" ]] && vargs+=(--key "${CLI_KEY}")
		[[ "${AGD_LOG_LEVEL}" == DEBUG ]] && vargs+=(--verbose)
		"${SCRIPT_DIR}/verify.sh" "${vargs[@]}" || die "Bundle verification failed; nothing was changed" "${EXIT_VERIFY}"
	fi

	if [[ "${AGD_DRY_RUN}" != 1 ]]; then
		mkdir -p "$(dirname "${AGD_STATE_DIR}")"
		exec 9>"${AGD_STATE_DIR}.lock"
		flock -n 9 || die "Another airgap-docker install/uninstall is running" "${EXIT_PREFLIGHT}"
	fi

	trap on_exit EXIT

	log_step 3 "${TOTAL_STEPS}" "Recording pre-install state"
	if [[ "${AGD_DRY_RUN}" == 1 ]]; then
		log_info "[dry-run] would record state in ${AGD_STATE_DIR}"
	else
		state_init
	fi

	log_step 4 "${TOTAL_STEPS}" "Installing packages (${AGD_INSTALLER})"
	"install_packages_${AGD_INSTALLER}"
	[[ "${AGD_DRY_RUN}" == 1 ]] || state_record_added_packages

	log_step 5 "${TOTAL_STEPS}" "Starting Docker with package defaults"
	if [[ "${AGD_DRY_RUN}" == 1 ]] && ! command -v docker >/dev/null 2>&1; then
		log_info "[dry-run] would start containerd.service and docker.service"
	else
		start_daemon
	fi

	log_step 6 "${TOTAL_STEPS}" "Applying configuration"
	if ((NO_CONFIG)); then
		log_info "--no-config: leaving ${DAEMON_JSON} and ${CONTAINERD_TOML} as they are"
	else
		apply_config
	fi

	log_step 7 "${TOTAL_STEPS}" "Enabling services and final checks"
	enable_and_check

	if [[ "${AGD_DRY_RUN}" == 1 ]]; then
		log_info "Dry run complete: no changes were made"
	else
		state_set_status complete
		log_info "Docker CE ${AGD_BUNDLE_DOCKER_VERSION:-} installed and running. Log: ${AGD_LOG_FILE:-n/a}"
		log_info "Uninstall/revert with: sudo ${SCRIPT_DIR}/uninstall.sh"
	fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
