#!/usr/bin/env bash
#
# offline-resolve.sh - prove a built bundle installs with NO network access.
#
# Extracts the bundle and, inside a fresh container started with
# `--network none`, runs the real install.sh code paths for both installer
# modes (apt local repo, plain dpkg), then validates the rendered daemon.json
# with the bundled dockerd. Services are not started (no systemd in a
# container); full service tests belong on a VM (see README "Next steps").
#
# Usage: tests/integration/offline-resolve.sh <bundle.tar.gz> [image]

set -euo pipefail

tarball=${1:?usage: $0 <bundle.tar.gz> [image]}
image=${2:-ubuntu:24.04}
runtime=${AGD_CONTAINER_RUNTIME:-docker}

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
tar -C "${work}" -xzf "${tarball}"
name=$(basename "${tarball}" .tar.gz)
[[ -d "${work}/${name}" ]] || {
	echo "Unexpected bundle layout in ${tarball}" >&2
	exit 1
}

for mode in apt dpkg; do
	echo "== offline install, installer=${mode}, image=${image} =="
	# shellcheck disable=SC2016  # the -c script expands inside the container, not here
	"${runtime}" run --rm --network none \
		-v "${work}/${name}:/bundle:ro" \
		-e AGD_INSTALLER="${mode}" \
		-e AGD_LOG_COLOR=never \
		"${image}" bash -euo pipefail -c '
			cd /bundle
			./verify.sh
			# Load install.sh functions without running main().
			source ./install.sh
			load_config
			"install_packages_${AGD_INSTALLER}"
			dpkg --audit | tee /dev/stderr | { ! grep -q .; }
			dockerd --version
			docker --version
			containerd --version
			docker buildx version
			docker compose version
			out=$(mktemp -d)
			render_configs "${out}"
			cat "${out}/daemon.json"
			containerd --config "${out}/config.toml" config dump >/dev/null
			echo "rendered configs validated"
		'
done
echo "offline resolution OK for ${name}"
