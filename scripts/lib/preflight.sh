# shellcheck shell=bash
#
# preflight.sh - checks run on the air-gapped target before anything is changed.
#
# Every check logs what it found. Hard failures call `die` with EXIT_PREFLIGHT;
# soft findings log a WARN and continue. Paths are overridable (DOK_OS_RELEASE_FILE,
# DOK_SYSTEMD_RUN_DIR, DOK_CGROUP_ROOT, DOK_EUID) so the checks can be unit tested
# without root, systemd or a real Ubuntu host.

if [[ -n "${_DOK_PREFLIGHT_SH:-}" ]]; then
	return 0
fi
_DOK_PREFLIGHT_SH=1

: "${DOK_OS_RELEASE_FILE:=/etc/os-release}"
: "${DOK_SYSTEMD_RUN_DIR:=/run/systemd/system}"
: "${DOK_CGROUP_ROOT:=/sys/fs/cgroup}"
: "${DOK_MIN_FREE_MB:=2048}"
: "${DOK_ALLOW_UNSUPPORTED_OS:=0}"

preflight_root() {
	local euid=${DOK_EUID:-${EUID}}
	if [[ "${euid}" -ne 0 ]]; then
		die "This script must run as root (try: sudo $0 ...)" "${EXIT_PREFLIGHT}"
	fi
	log_info "preflight: running as root"
}

# _os_release_get <KEY> - read a key from os-release without sourcing it.
_os_release_get() {
	local key=$1 line value
	while IFS= read -r line; do
		if [[ "${line}" == "${key}="* ]]; then
			value=${line#*=}
			value=${value#\"}
			value=${value%\"}
			printf '%s\n' "${value}"
			return 0
		fi
	done <"${DOK_OS_RELEASE_FILE}"
	return 1
}

preflight_os() {
	[[ -r "${DOK_OS_RELEASE_FILE}" ]] || die "Cannot read ${DOK_OS_RELEASE_FILE}" "${EXIT_PREFLIGHT}"
	local id version codename
	id=$(_os_release_get ID || true)
	version=$(_os_release_get VERSION_ID || true)
	codename=$(_os_release_get VERSION_CODENAME || true)

	if [[ "${id}" == "${DOK_OS_ID}" && "${version}" == "${DOK_OS_VERSION_ID}" ]]; then
		log_info "preflight: OS ${id} ${version} (${codename}) matches bundle target"
		return 0
	fi

	local msg="OS is '${id} ${version}' but this bundle targets '${DOK_OS_ID} ${DOK_OS_VERSION_ID}'"
	if is_true "${DOK_ALLOW_UNSUPPORTED_OS}"; then
		log_warn "preflight: ${msg} (continuing: DOK_ALLOW_UNSUPPORTED_OS=1)"
		return 0
	fi
	die "preflight: ${msg}. Build a bundle for this OS instead." "${EXIT_PREFLIGHT}"
}

preflight_arch() {
	local arch
	arch=$(dpkg --print-architecture 2>/dev/null || true)
	if [[ "${arch}" != "${DOK_ARCH}" ]]; then
		die "preflight: architecture is '${arch:-unknown}' but bundle is '${DOK_ARCH}'" "${EXIT_PREFLIGHT}"
	fi
	log_info "preflight: architecture ${arch}"
}

preflight_systemd() {
	# Same test as sd_booted(3): systemd is PID 1 iff this directory exists.
	if [[ ! -d "${DOK_SYSTEMD_RUN_DIR}" ]]; then
		die "preflight: systemd is not running as init (no ${DOK_SYSTEMD_RUN_DIR}); containers/WSL1 are not supported targets" "${EXIT_PREFLIGHT}"
	fi
	log_info "preflight: systemd is init"
}

preflight_commands() {
	require_cmd dpkg dpkg-deb dpkg-query apt-get systemctl sha256sum tar mktemp
	log_info "preflight: required commands present"
}

preflight_cgroup() {
	if [[ -f "${DOK_CGROUP_ROOT}/cgroup.controllers" ]]; then
		log_info "preflight: cgroup v2 (unified) detected"
	else
		log_warn "preflight: cgroup v1 or hybrid hierarchy detected; the systemd cgroup driver still works, but cgroup v2 is recommended"
	fi
}

preflight_kernel() {
	if grep -qw overlay /proc/filesystems 2>/dev/null || modprobe -n overlay >/dev/null 2>&1; then
		log_info "preflight: overlay filesystem available"
	else
		log_warn "preflight: overlay filesystem not detected; overlay2/overlayfs storage will fail to start"
	fi
}

preflight_disk() {
	local path=${1:-/var} avail_kb
	avail_kb=$(df -Pk "${path}" 2>/dev/null | awk 'NR==2 {print $4}')
	if [[ -z "${avail_kb}" ]]; then
		log_warn "preflight: could not determine free space on ${path}"
		return 0
	fi
	if ((avail_kb / 1024 < DOK_MIN_FREE_MB)); then
		die "preflight: only $((avail_kb / 1024)) MiB free on ${path}; need ${DOK_MIN_FREE_MB} MiB (DOK_MIN_FREE_MB)" "${EXIT_PREFLIGHT}"
	fi
	log_info "preflight: $((avail_kb / 1024)) MiB free on ${path}"
}

# preflight_conflicts - distro packages that conflict with docker-ce must be removed first.
preflight_conflicts() {
	local pkg status found=()
	for pkg in ${DOK_CONFLICTING_PACKAGES}; do
		status=$(dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null || true)
		if [[ "${status}" == "install ok installed" ]]; then
			found+=("${pkg}")
		fi
	done
	if ((${#found[@]})); then
		die "preflight: conflicting packages installed: ${found[*]}. Remove them first: apt-get remove ${found[*]}" "${EXIT_PREFLIGHT}"
	fi
	log_info "preflight: no conflicting packages"
}

# preflight_dpkg_health - refuse to start on a half-configured dpkg database.
preflight_dpkg_health() {
	local audit
	audit=$(dpkg --audit 2>/dev/null || true)
	if [[ -n "${audit}" ]]; then
		log_error "dpkg --audit reports problems:"
		log_error "${audit}"
		die "preflight: fix the dpkg database first (dpkg --configure -a)" "${EXIT_PREFLIGHT}"
	fi
	log_info "preflight: dpkg database healthy"
}

# preflight_all - run every check in a sensible order.
preflight_all() {
	preflight_root
	preflight_commands
	preflight_os
	preflight_arch
	preflight_systemd
	preflight_cgroup
	preflight_kernel
	preflight_disk /var
	preflight_dpkg_health
	preflight_conflicts
}
