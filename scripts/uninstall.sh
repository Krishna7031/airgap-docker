#!/usr/bin/env bash
#
# uninstall.sh - remove what airgap-docker installed and restore configuration.
#
# Two modes:
#   (default)          full uninstall: stop services, purge every package any kit
#                      run added, restore daemon.json/config.toml to their state
#                      before the kit first touched them, delete kit state.
#   --rollback RUN_ID  undo ONE install run (used automatically by install.sh on
#                      failure): purge packages that run added, restore config
#                      to exactly what it was before that run.
#
# Container data (/var/lib/docker, /var/lib/containerd) is only deleted with
# --purge-data, or during rollback of a run that created it.

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB_DIR="${SCRIPT_DIR}/lib"
if [[ -d "${SCRIPT_DIR}/config" ]]; then CONFIG_DIR="${SCRIPT_DIR}/config"; else CONFIG_DIR="${SCRIPT_DIR}/../config"; fi
# shellcheck source=scripts/lib/logging.sh
source "${LIB_DIR}/logging.sh"
# shellcheck source=scripts/lib/common.sh
source "${LIB_DIR}/common.sh"
# shellcheck source=scripts/lib/preflight.sh
source "${LIB_DIR}/preflight.sh"

usage() {
	cat <<'EOF'
Usage: sudo ./uninstall.sh [OPTIONS]

Remove Docker CE installed by airgap-docker and restore configuration.

Options:
      --rollback RUN_ID     Undo a single install run (see /var/lib/airgap-docker/runs/)
      --purge-data          Also delete Docker/containerd data (images, containers,
                            volumes). IRREVERSIBLE.
  -y, --yes                 Do not ask for confirmation
      --dry-run             Show what would be removed/restored; change nothing
  -v, --verbose             Debug logging
  -h, --help                Show this help

Exit codes: 0 ok, 1 error, 2 usage, 3 not root, 7 rollback/uninstall incomplete.
EOF
}

ROLLBACK_RUN=""
PURGE_DATA=0
ASSUME_YES=0

parse_args() {
	while (($#)); do
		case "$1" in
		--rollback)
			ROLLBACK_RUN=${2:?$1 needs a value}
			shift
			;;
		--purge-data) PURGE_DATA=1 ;;
		-y | --yes) ASSUME_YES=1 ;;
		--dry-run) AGD_DRY_RUN=1 ;;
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
	if [[ -n "${ROLLBACK_RUN}" && ! "${ROLLBACK_RUN}" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]; then
		die "Invalid run id '${ROLLBACK_RUN}'" "${EXIT_USAGE}"
	fi
}

confirm() {
	((ASSUME_YES)) && return 0
	[[ "${AGD_DRY_RUN}" == 1 ]] && return 0
	if [[ ! -t 0 ]]; then
		die "Refusing to proceed without a terminal; re-run with --yes" "${EXIT_USAGE}"
	fi
	local reply
	read -r -p "$1 [y/N] " reply
	[[ "${reply}" =~ ^[Yy]([Ee][Ss])?$ ]] || die "Aborted by user" "${EXIT_GENERIC}"
}

installed_versions() {
	dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' 2>/dev/null | awk '$1 ~ /^.i/ { print $2, $3 }' | LC_ALL=C sort -k1,1
}

installed_packages() {
	dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^.i/ { print $2 }' | LC_ALL=C sort -u
}

# packages_to_remove - print packages to purge, docker components first.
packages_to_remove() {
	local list
	if [[ -n "${ROLLBACK_RUN}" ]]; then
		local before="${AGD_STATE_DIR}/runs/${ROLLBACK_RUN}/packages.before"
		[[ -f "${before}" ]] || die "No state for run ${ROLLBACK_RUN} (${before})" "${EXIT_ROLLBACK}"
		list=$(LC_ALL=C comm -13 "${before}" <(installed_packages))
	elif [[ -f "${AGD_STATE_DIR}/packages.installed" ]]; then
		list=$(LC_ALL=C comm -12 "${AGD_STATE_DIR}/packages.installed" <(installed_packages))
	else
		log_warn "No kit state found; removing only the core Docker packages"
		list=$(LC_ALL=C comm -12 <(tr ' ' '\n' <<<"${AGD_CORE_PACKAGES}" | LC_ALL=C sort -u) <(installed_packages))
	fi
	local core p
	for core in ${AGD_CORE_PACKAGES} docker-ce-rootless-extras; do
		grep -qxF "${core}" <<<"${list}" && printf '%s\n' "${core}"
	done
	while IFS= read -r p; do
		[[ -z "${p}" ]] && continue
		[[ " ${AGD_CORE_PACKAGES} docker-ce-rootless-extras " == *" ${p} "* ]] && continue
		printf '%s\n' "${p}"
	done <<<"${list}"
}

stop_services() {
	local u
	for u in docker.socket docker.service containerd.service; do
		if systemctl list-unit-files "${u}" >/dev/null 2>&1; then
			agd_run systemctl disable --now "${u}" >/dev/null 2>&1 || log_warn "Could not stop/disable ${u}"
		fi
	done
}

# purge_packages <pkg...> - purge in one dpkg call; if that fails because other
# software now depends on a library we added, purge one by one and keep the rest.
purge_packages() {
	(($#)) || {
		log_info "No packages to remove"
		return 0
	}
	log_info "Purging $# package(s): $*"
	local out
	if out=$(agd_run env DEBIAN_FRONTEND=noninteractive dpkg --purge "$@" 2>&1); then
		log_lines DEBUG "dpkg" "${out}"
		return 0
	fi
	log_lines DEBUG "dpkg" "${out}"
	log_warn "Batch purge failed; retrying individually"
	local p failed=0
	for p in "$@"; do
		if ! out=$(agd_run env DEBIAN_FRONTEND=noninteractive dpkg --purge "${p}" 2>&1); then
			log_lines DEBUG "dpkg" "${out}"
			log_warn "Kept ${p}: another installed package still depends on it"
			# A failed --purge leaves the selection at "purge"; put it back.
			printf '%s install\n' "${p}" | dpkg --set-selections 2>/dev/null || true
			if [[ " ${AGD_CORE_PACKAGES} " == *" ${p} "* ]]; then failed=1; fi
		fi
	done
	return "${failed}"
}

# report_upgrades <versions-before-file> - warn about packages this run upgraded,
# which a rollback does not downgrade.
report_upgrades() {
	local before=$1 changed
	[[ -f "${before}" ]] || return 0
	changed=$(LC_ALL=C join "${before}" <(installed_versions) | awk '$2 != $3 { printf "%s (%s -> %s) ", $1, $2, $3 }')
	if [[ -n "${changed}" ]]; then
		log_warn "Upgraded by this run and NOT downgraded by rollback: ${changed}"
		log_warn "To return to the previous version: uninstall.sh, then install.sh from the older bundle (docs/TROUBLESHOOTING.md#rollback-after-upgrade)"
	fi
}

# restore_tree <backup-root> - copy files back; *.absent markers mean "delete".
restore_tree() {
	local root=$1 f target
	[[ -d "${root}" ]] || {
		log_info "No configuration backups to restore"
		return 0
	}
	while IFS= read -r -d '' f; do
		target=${f#"${root}"}
		if [[ "${target}" == *.absent ]]; then
			target=${target%.absent}
			if [[ -e "${target}" ]]; then
				log_info "Removing ${target} (did not exist before)"
				agd_run rm -f "${target}"
			fi
		else
			log_info "Restoring ${target}"
			agd_run install -D -m 0644 "${f}" "${target}"
		fi
	done < <(find "${root}" -type f -print0)
}

# purge_data <dir...> - delete container data directories (irreversible).
purge_data() {
	local d
	for d in "$@"; do
		[[ -n "${d}" && "${d}" == /* && "${d}" != / ]] || continue
		[[ -d "${d}" ]] || continue
		log_warn "Deleting ${d}"
		agd_run rm -rf --one-file-system "${d}"
	done
}

main() {
	trap agd_on_err ERR
	parse_args "$@"
	if [[ -r "${CONFIG_DIR}/defaults.env" ]]; then agd_load_env "${CONFIG_DIR}/defaults.env"; fi
	[[ "${AGD_DRY_RUN}" == 1 ]] || preflight_root
	require_cmd dpkg dpkg-query systemctl comm find

	if [[ -z "${AGD_LOG_FILE}" && "${AGD_DRY_RUN}" != 1 ]]; then
		log_init_file "${AGD_LOG_DIR}/uninstall-$(agd_timestamp).log" || true
	fi

	local AGD_STATE_DATA_ROOT="" AGD_RUN_DATA_ROOT_PREEXISTED="" AGD_RUN_DATA_ROOT=""
	local AGD_RUN_CONTAINERD_ROOT="" AGD_RUN_CONTAINERD_ROOT_PREEXISTED=""
	[[ -f "${AGD_STATE_DIR}/install.state" ]] && agd_load_env "${AGD_STATE_DIR}/install.state" override
	local data_root=${AGD_STATE_DATA_ROOT:-${AGD_DATA_ROOT}}

	local -a pkgs
	mapfile -t pkgs < <(packages_to_remove)

	if [[ -n "${ROLLBACK_RUN}" ]]; then
		local run_dir="${AGD_STATE_DIR}/runs/${ROLLBACK_RUN}"
		agd_load_env "${run_dir}/run.state" override
		log_info "Rolling back install run ${ROLLBACK_RUN}"
		confirm "Roll back run ${ROLLBACK_RUN}: purge ${#pkgs[@]} package(s) and restore config?"
		stop_services
		local rc=0
		purge_packages "${pkgs[@]}" || rc=1
		restore_tree "${run_dir}/backup"
		report_upgrades "${run_dir}/versions.before"
		# Only delete data directories that this run created.
		[[ "${AGD_RUN_DATA_ROOT_PREEXISTED}" == false ]] && purge_data "${AGD_RUN_DATA_ROOT:-${data_root}}"
		[[ "${AGD_RUN_CONTAINERD_ROOT_PREEXISTED}" == false ]] && purge_data "${AGD_RUN_CONTAINERD_ROOT}"
		# If Docker was there before this run (upgrade/reconfigure), bring it back up.
		if command -v dockerd >/dev/null 2>&1; then
			agd_run systemctl daemon-reload
			agd_run systemctl enable --now containerd.service docker.service >/dev/null 2>&1 ||
				log_warn "Docker is still installed but did not restart; check journalctl -u docker"
		fi
		[[ "${AGD_DRY_RUN}" == 1 ]] || printf 'AGD_STATE_LAST_RUN=%s\nAGD_STATE_STATUS=rolled-back\nAGD_STATE_DATA_ROOT=%s\n' \
			"${ROLLBACK_RUN}" "${data_root}" >"${AGD_STATE_DIR}/install.state"
		((rc == 0)) || die "Rollback incomplete: core packages could not be removed" "${EXIT_ROLLBACK}"
		log_info "Rollback of ${ROLLBACK_RUN} complete"
		return 0
	fi

	log_info "Will purge: ${pkgs[*]:-(nothing)}"
	log_info "Will restore configuration from ${AGD_STATE_DIR}/original"
	((PURGE_DATA)) && log_warn "Will DELETE ${data_root} and ${AGD_CONTAINERD_ROOT} (images, containers, volumes)"
	confirm "Proceed with uninstall?"

	stop_services
	local rc=0
	purge_packages "${pkgs[@]}" || rc=1
	restore_tree "${AGD_STATE_DIR}/original"
	((PURGE_DATA)) && purge_data "${data_root}" "${AGD_CONTAINERD_ROOT}"

	if ((rc == 0)) && [[ "${AGD_DRY_RUN}" != 1 ]]; then
		rm -rf "${AGD_STATE_DIR}" "${AGD_STATE_DIR}.lock"
	fi
	((rc == 0)) || die "Uninstall incomplete: some core packages are still installed (state kept in ${AGD_STATE_DIR})" "${EXIT_ROLLBACK}"
	log_info "Uninstall complete$( ((PURGE_DATA)) || echo "; data kept in ${data_root} (use --purge-data to delete)")"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
