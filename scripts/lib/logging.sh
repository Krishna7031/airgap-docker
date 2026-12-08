# shellcheck shell=bash
#
# logging.sh - leveled, timestamped logging shared by every docker-offline-kit script.
#
# Levels (lowest to highest): DEBUG, INFO, WARN, ERROR.
# Messages below DOK_LOG_LEVEL are suppressed. All output goes to stderr so that
# stdout stays clean for machine-readable output (e.g. `verify.sh --quiet`).
# When DOK_LOG_FILE is set, every emitted line is also appended to that file
# (without colour codes).
#
# Timestamps are UTC, ISO-8601, produced with POSIX `date -u`.

# Guard against double-sourcing.
if [[ -n "${_DOK_LOGGING_SH:-}" ]]; then
	return 0
fi
_DOK_LOGGING_SH=1

: "${DOK_LOG_LEVEL:=INFO}"
: "${DOK_LOG_FILE:=}"
: "${DOK_LOG_COLOR:=auto}"

_dok_level_num() {
	case "$1" in
	DEBUG) echo 10 ;;
	INFO) echo 20 ;;
	WARN) echo 30 ;;
	ERROR) echo 40 ;;
	*) echo 20 ;;
	esac
}

_dok_use_color() {
	case "${DOK_LOG_COLOR}" in
	always) return 0 ;;
	never) return 1 ;;
	*) [[ -t 2 && -z "${NO_COLOR:-}" ]] ;;
	esac
}

_dok_log() {
	local level=$1
	shift
	local want have
	want=$(_dok_level_num "${DOK_LOG_LEVEL}")
	have=$(_dok_level_num "${level}")
	((have >= want)) || return 0

	local ts line color reset=""
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	line=$(printf '%s [%-5s] %s' "${ts}" "${level}" "$*")

	if _dok_use_color; then
		case "${level}" in
		DEBUG) color=$'\033[2m' ;;
		INFO) color=$'\033[36m' ;;
		WARN) color=$'\033[33m' ;;
		ERROR) color=$'\033[31m' ;;
		esac
		reset=$'\033[0m'
		printf '%s%s%s\n' "${color}" "${line}" "${reset}" >&2
	else
		printf '%s\n' "${line}" >&2
	fi

	if [[ -n "${DOK_LOG_FILE}" ]]; then
		printf '%s\n' "${line}" >>"${DOK_LOG_FILE}" 2>/dev/null || true
	fi
}

log_debug() { _dok_log DEBUG "$@"; }
log_info() { _dok_log INFO "$@"; }
log_warn() { _dok_log WARN "$@"; }
log_error() { _dok_log ERROR "$@"; }

# log_step <n> <total> <message> - a visually distinct INFO line for major phases.
log_step() {
	local n=$1 total=$2
	shift 2
	_dok_log INFO "==> [${n}/${total}] $*"
}

# log_lines <LEVEL> <prefix> <multi-line text> - log each line of a command's output.
log_lines() {
	local level=$1 prefix=$2 line
	while IFS= read -r line; do
		[[ -n "${line}" ]] && _dok_log "${level}" "${prefix}: ${line}"
	done <<<"$3"
	return 0
}

# die <message> [exit-code] - log an error and exit (default exit code 1).
die() {
	log_error "$1"
	exit "${2:-1}"
}

# log_init_file <path> - start mirroring log output to a file (creates parent dir).
log_init_file() {
	local path=$1
	mkdir -p "$(dirname "${path}")" 2>/dev/null || return 1
	: >>"${path}" 2>/dev/null || return 1
	chmod 0640 "${path}" 2>/dev/null || true
	DOK_LOG_FILE=${path}
	log_debug "Logging to ${path}"
}
