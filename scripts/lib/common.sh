# shellcheck shell=bash
#
# common.sh - shared helpers: exit codes, safe config loading, dry-run wrapper,
# template rendering, version matching and small utilities.
#
# Requires bash >= 4.4 (Ubuntu 24.04 ships 5.2). GNU coreutils are assumed on the
# target (sha256sum, mktemp, stat); this is true for every supported target.

if [[ -n "${_AGD_COMMON_SH:-}" ]]; then
	return 0
fi
_AGD_COMMON_SH=1

# ---------------------------------------------------------------------------
# Exit codes (documented in docs/USAGE.md#exit-codes). Keep in sync.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2034  # used by the scripts that source this file
readonly EXIT_OK=0
readonly EXIT_GENERIC=1
readonly EXIT_USAGE=2
readonly EXIT_PREFLIGHT=3
readonly EXIT_VERIFY=4
readonly EXIT_INSTALL=5
readonly EXIT_CONFIG=6
readonly EXIT_ROLLBACK=7
readonly EXIT_BUILD=8

# Core packages every bundle must contain. Additional ones come from AGD_EXTRA_PACKAGES.
# shellcheck disable=SC2034
readonly AGD_CORE_PACKAGES="docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"

: "${AGD_DRY_RUN:=0}"

# ---------------------------------------------------------------------------
# Config loading
# ---------------------------------------------------------------------------

# agd_load_env <file> [override]
#
# Parse a KEY=VALUE file WITHOUT executing it (no `source`, no eval). Only keys
# matching ^AGD_[A-Z0-9_]+$ are accepted; anything else is rejected loudly so a
# typo never silently does nothing. Values may be wrapped in single or double
# quotes; inline comments are not supported (a `#` inside a value is literal).
#
# Without "override", keys that are already set in the environment win, which
# gives the precedence: CLI flags > --config file > environment > defaults.env.
agd_load_env() {
	local file=$1 mode=${2:-}
	local line key value lineno=0
	[[ -r "${file}" ]] || die "Config file not readable: ${file}" "${EXIT_USAGE}"

	while IFS= read -r line || [[ -n "${line}" ]]; do
		lineno=$((lineno + 1))
		# strip leading/trailing whitespace
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		[[ -z "${line}" || "${line}" == \#* ]] && continue
		line="${line#export }"

		if [[ ! "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
			die "${file}:${lineno}: not a KEY=VALUE line: ${line}" "${EXIT_USAGE}"
		fi
		key=${BASH_REMATCH[1]}
		value=${BASH_REMATCH[2]}
		if [[ ! "${key}" =~ ^AGD_[A-Z0-9_]+$ ]]; then
			die "${file}:${lineno}: unknown key '${key}' (only AGD_* keys are allowed)" "${EXIT_USAGE}"
		fi
		if [[ "${value}" =~ ^\"(.*)\"$ ]] || [[ "${value}" =~ ^\'(.*)\'$ ]]; then
			value=${BASH_REMATCH[1]}
		fi

		if [[ "${mode}" == "override" || -z "${!key+x}" ]]; then
			printf -v "${key}" '%s' "${value}"
			# shellcheck disable=SC2163  # exporting the variable named by $key
			export "${key}"
		fi
	done <"${file}"
}

# agd_load_target <config-dir> - load config/targets/${AGD_TARGET}.env.
agd_load_target() {
	local config_dir=$1
	local target_file="${config_dir}/targets/${AGD_TARGET:?AGD_TARGET is not set}.env"
	[[ -r "${target_file}" ]] || die "Unsupported target '${AGD_TARGET}' (no ${target_file})" "${EXIT_USAGE}"
	agd_load_env "${target_file}"
}

# ---------------------------------------------------------------------------
# Execution helpers
# ---------------------------------------------------------------------------

# agd_run <cmd...> - execute, or only log when AGD_DRY_RUN=1.
agd_run() {
	if [[ "${AGD_DRY_RUN}" == 1 ]]; then
		log_info "[dry-run] $*"
		return 0
	fi
	log_debug "exec: $*"
	"$@"
}

# agd_on_err - ERR trap: name the failing command instead of exiting silently.
# Commands run in conditionals and `die` (which uses exit) do not trigger it.
agd_on_err() {
	local rc=$?
	log_error "Unexpected failure (exit ${rc}) in ${FUNCNAME[1]:-main}() at line ${BASH_LINENO[0]}: ${BASH_COMMAND}"
}

# require_cmd <cmd...> - fail with EXIT_PREFLIGHT if any command is missing.
require_cmd() {
	local missing=() c
	for c in "$@"; do
		command -v "${c}" >/dev/null 2>&1 || missing+=("${c}")
	done
	if ((${#missing[@]})); then
		die "Required command(s) not found: ${missing[*]}" "${EXIT_PREFLIGHT}"
	fi
}

# is_true <value> - accepts 1/true/yes/on (case-insensitive).
is_true() {
	case "${1,,}" in
	1 | true | yes | on) return 0 ;;
	*) return 1 ;;
	esac
}

# ---------------------------------------------------------------------------
# Templates
# ---------------------------------------------------------------------------

# render_template <template> <output>
#
# Replace every ${VAR} in the template with the value of that shell variable.
# Pure bash: no envsubst/gettext dependency on the air-gapped target. Fails if
# the template references a variable that is not set, so a missing knob can
# never produce a half-rendered config.
render_template() {
	local tmpl=$1 out=$2 content var
	[[ -r "${tmpl}" ]] || die "Template not readable: ${tmpl}" "${EXIT_CONFIG}"
	content=$(<"${tmpl}")
	while [[ "${content}" =~ \$\{([A-Za-z_][A-Za-z0-9_]*)\} ]]; do
		var=${BASH_REMATCH[1]}
		if [[ -z "${!var+x}" ]]; then
			die "Template ${tmpl} references unset variable \${${var}}" "${EXIT_CONFIG}"
		fi
		# Quoted pattern and replacement: literal match, and '&' is not special
		# (bash 5.2 patsub_replacement).
		content=${content//"\${${var}}"/"${!var}"}
	done
	printf '%s\n' "${content}" >"${out}"
}

# ---------------------------------------------------------------------------
# Versions
# ---------------------------------------------------------------------------

# agd_match_docker_version <requested> - read candidate Debian versions on stdin
# (e.g. the 3rd column of `apt-cache madison docker-ce`), print the first that
# matches the requested stream. Input is expected newest-first (madison order).
#
#   requested "29"      matches 5:29.1.3-1~ubuntu.24.04~noble
#   requested "29.1"    matches 5:29.1.3-1~ubuntu.24.04~noble
#   requested "29.1.3"  matches 5:29.1.3-1~ubuntu.24.04~noble, not 5:29.1.30-...
agd_match_docker_version() {
	local requested=$1 cand upstream
	[[ "${requested}" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] ||
		die "Invalid Docker version '${requested}' (expected MAJOR, MAJOR.MINOR or MAJOR.MINOR.PATCH)" "${EXIT_USAGE}"
	while IFS= read -r cand; do
		[[ -z "${cand}" ]] && continue
		upstream=${cand#*:}         # drop epoch
		upstream=${upstream%%-*}    # drop debian revision
		if [[ "${upstream}" == "${requested}" || "${upstream}" == "${requested}."* ]]; then
			printf '%s\n' "${cand}"
			return 0
		fi
	done
	return 1
}

# agd_upstream_version <debian-version> - 5:29.1.3-1~ubuntu.24.04~noble -> 29.1.3
agd_upstream_version() {
	local v=${1#*:}
	printf '%s\n' "${v%%-*}"
}

# ---------------------------------------------------------------------------
# Misc
# ---------------------------------------------------------------------------

# json_escape <string> - escape for embedding in a JSON string literal.
json_escape() {
	local s=$1
	s=${s//\\/\\\\}
	s=${s//\"/\\\"}
	s=${s//$'\n'/\\n}
	s=${s//$'\r'/\\r}
	s=${s//$'\t'/\\t}
	printf '%s' "${s}"
}

# agd_timestamp - UTC timestamp safe for file names.
agd_timestamp() {
	date -u +%Y%m%dT%H%M%SZ
}

# agd_kit_version <repo-or-bundle-root> - contents of VERSION.
agd_kit_version() {
	local root=$1
	if [[ -r "${root}/VERSION" ]]; then
		tr -d '[:space:]' <"${root}/VERSION"
	else
		echo "0.0.0-unknown"
	fi
}
