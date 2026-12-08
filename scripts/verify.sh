#!/usr/bin/env bash
#
# verify.sh - verify a airgap-docker bundle: SHA256 checksums and, when a
# detached .asc signature is present, its GPG signature.
#
# Two modes:
#   --tarball FILE     verify FILE against FILE.sha256 (+ FILE.asc) BEFORE extracting
#   --bundle-dir DIR   verify an extracted bundle against DIR/SHA256SUMS (+ .asc);
#                      also rejects any file that is NOT listed in SHA256SUMS
# With no mode flag, the directory containing this script is verified as a bundle.
#
# Requires: bash >= 4.4, sha256sum (GNU coreutils). Signatures: gpg, or gpgv
# (always present on Ubuntu/Debian) with the bundle's binary keyring.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB_DIR="${SCRIPT_DIR}/lib" # scripts/lib in the repo, lib/ at the bundle root
# shellcheck source=scripts/lib/logging.sh
source "${LIB_DIR}/logging.sh"
# shellcheck source=scripts/lib/common.sh
source "${LIB_DIR}/common.sh"

usage() {
	cat <<'EOF'
Usage: verify.sh [OPTIONS]

Verify the integrity (SHA256) and authenticity (GPG, optional) of a bundle.

Options:
      --tarball FILE        Verify a bundle tarball using FILE.sha256 and FILE.asc
      --bundle-dir DIR      Verify an extracted bundle directory (default: this script's dir)
      --key FILE            Armoured public key to verify signatures with
                            (default: <bundle>/keys/release-signing-key.asc, or release-signing-key.asc
                            next to the tarball; without gpg, the matching .gpg keyring is used via gpgv)
      --fingerprint FPR     Required signer fingerprint (40 hex chars). Get it OUT OF BAND.
      --require-signature   Fail if there is no signature or no pinned fingerprint
  -q, --quiet               Only print errors
  -v, --verbose             Debug logging
  -h, --help                Show this help

Examples:
  ./verify.sh --tarball airgap-docker-0.1.0-docker29.1.3-ubuntu-24.04-amd64.tar.gz \
      --key release-signing-key.asc --fingerprint 0123...CDEF --require-signature
  sudo ./verify.sh                      # inside an extracted bundle

Exit codes: 0 verified, 2 usage, 3 missing tool, 4 verification failed.
EOF
}

MODE=""
TARGET=""
KEY_FILE=""
FINGERPRINT=""
REQUIRE_SIG=0
GPG_TMP_DIRS=()
# gpg binary; overridable so tests can exercise the gpgv fallback.
: "${AGD_GPG:=gpg}"

cleanup_gpg() {
	local d
	for d in "${GPG_TMP_DIRS[@]}"; do rm -rf "${d}"; done
}

parse_args() {
	while (($#)); do
		case "$1" in
		--tarball)
			MODE=tarball
			TARGET=${2:?$1 needs a value}
			shift
			;;
		--bundle-dir)
			MODE=dir
			TARGET=${2:?$1 needs a value}
			shift
			;;
		--key)
			KEY_FILE=${2:?$1 needs a value}
			shift
			;;
		--fingerprint)
			FINGERPRINT=${2:?$1 needs a value}
			shift
			;;
		--require-signature) REQUIRE_SIG=1 ;;
		-q | --quiet) AGD_LOG_LEVEL=ERROR ;;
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
	if [[ -z "${MODE}" ]]; then
		MODE=dir
		TARGET=${SCRIPT_DIR}
	fi
	FINGERPRINT=${FINGERPRINT//[[:space:]]/}
	FINGERPRINT=${FINGERPRINT#0x}
	FINGERPRINT=${FINGERPRINT^^}
	if [[ -n "${FINGERPRINT}" && ! "${FINGERPRINT}" =~ ^[0-9A-F]{40}$ ]]; then
		die "--fingerprint must be a full 40-hex-digit fingerprint" "${EXIT_USAGE}"
	fi
}

# gpg_verify <signature> <data> <default-key-file>
#
# Uses gpg when installed. Otherwise falls back to gpgv, which every Ubuntu/Debian
# system has (apt depends on it), with the binary keyring (<key>.gpg) that
# build-bundle.sh ships next to the armoured key.
gpg_verify() {
	local sig=$1 data=$2 default_key=$3
	local key=${KEY_FILE:-${default_key}}
	local status signer primary

	if command -v "${AGD_GPG}" >/dev/null 2>&1; then
		[[ -r "${key}" ]] || die "Signature present but no public key found (looked for ${key}); pass --key" "${EXIT_VERIFY}"
		local gnupghome
		# Isolated keyring: nothing from the user's keyring can influence the result,
		# and it is removed on exit (see main).
		gnupghome=$(mktemp -d "${TMPDIR:-/tmp}/agd-gpg.XXXXXX")
		GPG_TMP_DIRS+=("${gnupghome}")
		chmod 700 "${gnupghome}"
		GNUPGHOME=${gnupghome} "${AGD_GPG}" --batch --quiet --import "${key}" 2>/dev/null ||
			die "Could not import public key ${key}" "${EXIT_VERIFY}"
		if ! status=$(GNUPGHOME=${gnupghome} "${AGD_GPG}" --batch --status-fd 1 --verify "${sig}" "${data}" 2>/dev/null); then
			die "GPG signature INVALID: $(basename "${sig}")" "${EXIT_VERIFY}"
		fi
	elif command -v gpgv >/dev/null 2>&1; then
		local keyring=${key}
		[[ "${keyring}" == *.gpg ]] || keyring="${key%.asc}.gpg"
		[[ -r "${keyring}" ]] ||
			die "gpg is not installed and gpgv needs a binary keyring, but ${keyring} was not found (install gnupg, or pass --key <file>.gpg)" "${EXIT_VERIFY}"
		# gpgv treats a bare file name as relative to ~/.gnupg; always pass an absolute path.
		keyring="$(cd "$(dirname "${keyring}")" && pwd)/$(basename "${keyring}")"
		log_debug "gpg not installed; verifying with gpgv and ${keyring}"
		if ! status=$(gpgv --status-fd 1 --keyring "${keyring}" "${sig}" "${data}" 2>/dev/null); then
			die "GPG signature INVALID: $(basename "${sig}")" "${EXIT_VERIFY}"
		fi
	else
		if ((REQUIRE_SIG)); then
			die "Signature present but neither gpg nor gpgv is installed (--require-signature)" "${EXIT_VERIFY}"
		fi
		log_warn "Signature present but neither gpg nor gpgv is installed: authenticity NOT checked"
		return 0
	fi

	signer=$(awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $3 }' <<<"${status}")
	primary=$(awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $NF }' <<<"${status}")
	[[ -n "${signer}" ]] || die "GPG did not report a valid signature for $(basename "${sig}")" "${EXIT_VERIFY}"

	local pinned=${FINGERPRINT:-${AGD_SIGNING_KEY_FINGERPRINT:-}}
	pinned=${pinned^^}
	if [[ -n "${pinned}" ]]; then
		if [[ "${pinned}" != "${signer}" && "${pinned}" != "${primary}" ]]; then
			die "Signature is valid but made by ${primary}, not the pinned key ${pinned}" "${EXIT_VERIFY}"
		fi
		log_info "GPG signature OK: $(basename "${sig}") signed by pinned key ${primary}"
	else
		if ((REQUIRE_SIG)); then
			die "No signer fingerprint pinned (use --fingerprint); refusing under --require-signature" "${EXIT_VERIFY}"
		fi
		log_warn "GPG signature valid, signed by ${primary}"
		log_warn "No fingerprint pinned: compare ${primary} with the fingerprint published out of band"
	fi
}

verify_tarball() {
	local tarball=$1 dir base
	[[ -f "${tarball}" ]] || die "No such file: ${tarball}" "${EXIT_USAGE}"
	dir=$(cd "$(dirname "${tarball}")" && pwd)
	base=$(basename "${tarball}")
	[[ -f "${dir}/${base}.sha256" ]] || die "Missing ${base}.sha256 next to the tarball" "${EXIT_VERIFY}"

	if ! (cd "${dir}" && sha256sum --check --strict --quiet "${base}.sha256" >/dev/null 2>&1); then
		die "SHA256 mismatch for ${base}" "${EXIT_VERIFY}"
	fi
	log_info "SHA256 OK: ${base}"

	if [[ -f "${dir}/${base}.asc" ]]; then
		gpg_verify "${dir}/${base}.asc" "${dir}/${base}" "${dir}/release-signing-key.asc"
	elif ((REQUIRE_SIG)); then
		die "No signature ${base}.asc found (--require-signature)" "${EXIT_VERIFY}"
	else
		log_warn "No signature (${base}.asc); integrity checked, authenticity NOT checked"
	fi
}

verify_bundle_dir() {
	local dir=$1
	[[ -d "${dir}" ]] || die "No such directory: ${dir}" "${EXIT_USAGE}"
	dir=$(cd "${dir}" && pwd)
	[[ -f "${dir}/SHA256SUMS" ]] || die "Missing ${dir}/SHA256SUMS (is this an extracted bundle?)" "${EXIT_VERIFY}"

	# Load the bundle's pinned fingerprint, if any (out-of-band --fingerprint wins).
	if [[ -r "${dir}/config/defaults.env" ]]; then
		agd_load_env "${dir}/config/defaults.env"
	fi

	local failures
	if ! failures=$(cd "${dir}" && sha256sum --check --strict --quiet SHA256SUMS 2>&1); then
		log_error "${failures}"
		die "SHA256SUMS verification FAILED in ${dir}" "${EXIT_VERIFY}"
	fi

	# Every file must be covered: sha256sum -c ignores files it was not told about,
	# so an injected extra .deb would otherwise slip through.
	local listed unlisted=()
	listed=$(awk '{ $1 = ""; sub(/^ +\*?/, ""); print }' "${dir}/SHA256SUMS")
	local f
	while IFS= read -r -d '' f; do
		if ! grep -qxF -- "${f}" <<<"${listed}"; then
			unlisted+=("${f}")
		fi
	done < <(cd "${dir}" && find . -type f ! -name SHA256SUMS ! -name SHA256SUMS.asc -print0)
	if ((${#unlisted[@]})); then
		log_error "Files not covered by SHA256SUMS: ${unlisted[*]}"
		die "Bundle contains unlisted files; refusing" "${EXIT_VERIFY}"
	fi
	log_info "SHA256SUMS OK: $(wc -l <"${dir}/SHA256SUMS") files verified, no unlisted files"

	if [[ -f "${dir}/SHA256SUMS.asc" ]]; then
		gpg_verify "${dir}/SHA256SUMS.asc" "${dir}/SHA256SUMS" "${dir}/keys/release-signing-key.asc"
	elif ((REQUIRE_SIG)); then
		die "No SHA256SUMS.asc found (--require-signature)" "${EXIT_VERIFY}"
	else
		log_warn "No SHA256SUMS.asc; integrity checked, authenticity NOT checked"
	fi
}

main() {
	parse_args "$@"
	trap cleanup_gpg EXIT
	require_cmd sha256sum find awk
	case "${MODE}" in
	tarball) verify_tarball "${TARGET}" ;;
	dir) verify_bundle_dir "${TARGET}" ;;
	esac
	log_info "Verification passed"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
