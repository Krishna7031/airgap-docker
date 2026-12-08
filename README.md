# docker-offline-kit

> Reproducible, verified, offline installation of Docker CE for air-gapped Linux environments.

[![test](https://github.com/Krishna7031/docker-offline-kit/actions/workflows/test.yml/badge.svg)](https://github.com/Krishna7031/docker-offline-kit/actions/workflows/test.yml)
[![build-bundle](https://github.com/Krishna7031/docker-offline-kit/actions/workflows/build-bundle.yml/badge.svg)](https://github.com/Krishna7031/docker-offline-kit/actions/workflows/build-bundle.yml)
[![release](https://img.shields.io/github/v/release/Krishna7031/docker-offline-kit?sort=semver)](https://github.com/Krishna7031/docker-offline-kit/releases)
[![license](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

docker-offline-kit turns "copy some `.deb` files onto a USB stick and hope" into one
repeatable procedure. On a connected machine, one command resolves the **complete
dependency closure** of Docker CE against a clean image of the target OS, and packs it into a
single checksummed, optionally GPG-signed bundle. On the air-gapped host, one command checks
that the host matches, verifies the bundle, installs with no network access, applies a
production-ready daemon configuration, proves the daemon starts, and **rolls itself back**
if anything fails partway.

*Not affiliated with or endorsed by Docker, Inc. "Docker" is a trademark of Docker, Inc.*

## Why this exists

Installing Docker without internet access is a recurring problem with no good answer:

- **The guidance is scattered.** Docker's docs cover "download the .debs and `dpkg -i` them",
  and forum answers and gists cover the rest. Each one stops at a different point and few are maintained.
- **Manual `dpkg -i` is fragile.** Download `docker-ce` and you are missing `containerd.io`;
  add it and the target lacks `libltdl7` or `iptables`; fix that and the next minor release
  pulls in something else. Worse, blindly running `dpkg -i *.deb` can **downgrade** libraries
  that are newer on the target.
- **Nothing proves what was installed.** A USB stick of loose `.deb` files has no manifest,
  no checksum list and no signature, which is a problem in regulated or classified environments.
- **Configuration is left as an exercise.** Log rotation, cgroup driver, storage driver and
  BuildKit are each a separate wiki page, and getting one wrong causes a bad night later.

This project makes one target excellent rather than many targets mediocre.

## Quick start

**1. On a connected machine** (needs `docker` or `podman`, GNU `tar`):

```bash
git clone https://github.com/Krishna7031/docker-offline-kit.git && cd docker-offline-kit
make bundle            # -> dist/docker-offline-kit-<kit>-docker<ver>-ubuntu-24.04-amd64.tar.gz
```

Or skip building and download a signed bundle from
[Releases](https://github.com/Krishna7031/docker-offline-kit/releases).

**2. On the air-gapped Ubuntu 24.04 host**, after carrying the `.tar.gz` (and `.sha256`/`.asc`) across:

```bash
tar -xzf docker-offline-kit-*.tar.gz && cd docker-offline-kit-*/ && sudo ./install.sh
```

Add `--dry-run` first to see exactly what will happen. The full walkthrough, including USB
transfer and verification, is in [docs/USAGE.md](docs/USAGE.md).

## Compatibility matrix

| Target OS | Codename | Arch | Status |
|---|---|---|---|
| Ubuntu 24.04 LTS | noble | amd64 | ✅ Supported (Phase 1) |
| Ubuntu 24.04 LTS | noble | arm64 | 🗓 Phase 2 |
| Ubuntu 22.04 LTS / Debian 12 | jammy / bookworm | amd64 | 🗓 Phase 2 (add a `config/targets/*.env`) |
| RHEL / Rocky / Alma | — | — | 🗓 Phase 2 (needs an rpm backend) |

The **build** machine can be any Linux or macOS host with docker/podman: resolution happens
inside a clean `ubuntu:24.04` container, so the build host's own OS doesn't matter.

### Supported versions

| Component | Version in bundle | How it's chosen |
|---|---|---|
| Docker CE (`docker-ce`, `docker-ce-cli`) | 29.x (newest at build time) | `DOK_DOCKER_VERSION=29` in [`config/defaults.env`](config/defaults.env); pin `29.1` or `29.1.3`, or override with `--docker-version` |
| containerd (`containerd.io`) | newest in Docker's repo | recorded in `manifest.json` |
| Buildx plugin, Compose plugin | newest in Docker's repo | recorded in `manifest.json` |
| `pigz` | Ubuntu archive | `DOK_EXTRA_PACKAGES` |

Moving to the next major stream is a one-line change to `DOK_DOCKER_VERSION`.

## What `install.sh` does

1. **Preflight:** root, Ubuntu 24.04, amd64, systemd as init, free space, healthy dpkg
   database, no conflicting `docker.io`/`podman-docker`/`containerd`/`runc` packages.
2. **Verify:** every file against `SHA256SUMS` (and rejects files that are *not* listed),
   plus the GPG signature when present.
3. **Record state** for rollback (installed packages, config backups, data dirs).
4. **Install** from the bundle as a private, local apt repository: apt installs only what
   this host lacks and never downgrades. A `--installer dpkg` mode is also available.
5. **Start** containerd + Docker with package defaults and wait for `docker info`.
6. **Configure:** `daemon.json` (systemd cgroups, overlay2, rotated logs, BuildKit, live-restore)
   and containerd `config.toml` (SystemdCgroup), validated by `dockerd --validate` and
   `containerd config dump` *before* they are installed. Then restart and re-check.
7. **Enable** services, confirm the cgroup driver, buildx and compose.

If a step after (3) fails, `uninstall.sh --rollback <run>` runs automatically. Every line is
timestamped in `/var/log/docker-offline-kit/`. Exit codes are documented in
[docs/USAGE.md](docs/USAGE.md#exit-codes).

## Verifying the bundle

Integrity alone (did the file survive the USB stick?):

```bash
sha256sum -c docker-offline-kit-*.tar.gz.sha256
```

Authenticity (did it come from this project?). Get the fingerprint **from this README on
GitHub, not from the bundle**:

```bash
./verify.sh --tarball docker-offline-kit-*.tar.gz \
  --key release-signing-key.asc \
  --fingerprint <FINGERPRINT> --require-signature
```

**Release signing key fingerprint:** *not published yet. The first signed release will list it
here.* See [keys/README.md](keys/README.md) and [docs/SECURITY-MODEL.md](docs/SECURITY-MODEL.md).

Each release also carries a GitHub build-provenance attestation:
`gh attestation verify <bundle>.tar.gz --repo Krishna7031/docker-offline-kit`.

## Documentation

| Doc | Contents |
|---|---|
| [USAGE.md](docs/USAGE.md) | Step-by-step walkthrough with sample output, USB transfer, flags, exit codes |
| [CONFIGURATION.md](docs/CONFIGURATION.md) | Every setting applied, why, and how to override it |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | Two-machine flow, bundle layout, design decisions |
| [TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Concrete failure modes with root cause and fix |
| [SECURITY-MODEL.md](docs/SECURITY-MODEL.md) | Threat model, what is and isn't protected, key management |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Adding a distro, coding standards, tests, DCO |

## Next steps (Phase 2 candidates)

- **More Debian-family targets:** Ubuntu 22.04, Debian 12/13. Mostly a new `config/targets/*.env`
  and CI matrix entries; see [CONTRIBUTING.md](CONTRIBUTING.md#adding-a-new-distro-or-version).
- **ARM64** (`arm64` bundles built under QEMU or on native arm runners).
- **RHEL / Rocky / Alma** via an rpm backend (`dnf download --resolve` + a local `createrepo` repo).
- **Image seeding:** an optional `images/` payload (`docker save` of base images, a `registry:2` image)
  so the first workload can run offline too.
- **Kubernetes bootstrap:** kubeadm/kubelet/kubectl + CRI-enabled containerd, building on the
  `SystemdCgroup` and `DOK_CONTAINERD_ENABLE_CRI` groundwork already here.
- **VM-level end-to-end tests** (full systemd boot, real service start, rollback) in CI.
- **SBOM** (SPDX/CycloneDX) per bundle, alongside the existing provenance attestation.

The Compose plugin is already part of Phase 1 (`docker-compose-plugin`).

## License

[Apache License 2.0](LICENSE). Copyright 2026 Sai Krishna and contributors.
