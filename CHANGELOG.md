# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Bundle names carry both versions: `airgap-docker-<kit>-docker<engine>-<target>-<arch>`.

## [Unreleased]

### Added
- `scripts/build-bundle.sh`: resolves the full dependency closure of `docker-ce`,
  `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin` (plus
  `AGD_EXTRA_PACKAGES`) inside a clean `ubuntu:24.04` container, against the image's pristine
  dpkg state; pins Docker's apt key fingerprint; selects a Docker version by stream (`29`,
  `29.4`) or exact release; emits a reproducible `.tar.gz` with `SHA256SUMS`, `manifest.json`,
  `bundle.env`, a local apt repository index and optional GPG signatures.
- `install.sh` for Ubuntu 24.04 amd64: preflight checks, bundle verification, isolated
  offline apt install (or `--installer dpkg`), daemon health check with package defaults,
  validated `daemon.json` (systemd cgroup driver, overlay2, log rotation, BuildKit,
  live-restore) and containerd `config.toml` (SystemdCgroup, CRI disabled, migrated to the
  installed containerd's native schema), `--dry-run`, `--config`, `--no-config`,
  `--verbose`, `--require-signature`, `--fingerprint`, `--key`.
- Per-run state with automatic rollback on failure; `uninstall.sh` for full uninstall or
  `--rollback <run-id>`, restoring config and removing only what the kit added.
- `verify.sh`: SHA256 verification that also rejects unlisted files; GPG verification in an
  isolated keyring with fingerprint pinning; tarball and directory modes.
- Shared `lib/logging.sh`, `lib/common.sh`, `lib/preflight.sh`; documented exit codes.
- Bats unit tests, `--network none` offline-install integration test, and CI workflows:
  `test.yml`, weekly `build-bundle.yml`, signed and attested `release.yml`.
- Documentation: usage, configuration, architecture, troubleshooting, security model.

### Fixed
- `verify.sh` no longer requires `gpg` to check signatures: it falls back to `gpgv`
  (always present on Ubuntu/Debian, as apt depends on it) using a binary keyring that
  `build-bundle.sh` now ships as `keys/release-signing-key.gpg`. Found by the
  `--network none` install test in the first release run.
- Dependabot no longer proposes moving the test image off Ubuntu 24.04.

[Unreleased]: https://github.com/Krishna7031/airgap-docker/commits/main
