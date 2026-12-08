<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo.svg" alt="airgap-docker" width="620">
  </picture>
</p>

<p align="center">
  <strong>Install Docker CE on air-gapped Linux with one verified bundle and one command.</strong><br>
  The full dependency closure, checksums on every file, GPG signatures, a production-ready daemon config, and automatic rollback.
</p>

<p align="center">
  <a href="https://github.com/Krishna7031/airgap-docker/actions/workflows/test.yml"><img alt="tests" src="https://github.com/Krishna7031/airgap-docker/actions/workflows/test.yml/badge.svg"></a>
  <a href="https://github.com/Krishna7031/airgap-docker/actions/workflows/build-bundle.yml"><img alt="weekly bundle build" src="https://github.com/Krishna7031/airgap-docker/actions/workflows/build-bundle.yml/badge.svg"></a>
  <a href="https://github.com/Krishna7031/airgap-docker/releases"><img alt="latest release" src="https://img.shields.io/github/v/release/Krishna7031/airgap-docker?sort=semver&label=release"></a>
  <img alt="Ubuntu 24.04" src="https://img.shields.io/badge/Ubuntu-24.04_LTS-E95420?logo=ubuntu&logoColor=white">
  <img alt="Docker CE 29.x" src="https://img.shields.io/badge/Docker_CE-29.x-2496ED">
  <a href="LICENSE"><img alt="Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
</p>

<p align="center">
  <a href="#-quick-start">Quick start</a> ·
  <a href="#-why-airgap-docker">Why</a> ·
  <a href="#-how-it-works">How it works</a> ·
  <a href="#-verify-before-you-trust">Verification</a> ·
  <a href="docs/USAGE.md">Docs</a> ·
  <a href="#-roadmap">Roadmap</a>
</p>

---

```bash
# On a machine with internet
make bundle

# On the air-gapped server
tar -xzf airgap-docker-*.tar.gz && cd airgap-docker-*/ && sudo ./install.sh
```

That's the whole workflow. Everything else in this README explains why you can trust those two commands.

## ✨ Highlights

| | |
|---|---|
| 📦 **Complete** | Resolves the *full* transitive dependency closure inside a clean Ubuntu 24.04 container, so the result doesn't depend on what your build machine happens to have installed. |
| 🔐 **Verified** | `SHA256SUMS` covers every file, and files that *aren't* listed are rejected. Signatures are GPG-checked against a pinned fingerprint, and releases carry GitHub build-provenance attestations. |
| 🛡️ **Safe** | Preflight checks before anything changes. apt installs only what's missing and **never downgrades**. On any failure after packages start changing, an **automatic rollback** runs. `--dry-run` shows exactly what would happen. |
| ⚙️ **Configured** | systemd cgroup driver, rotated logs, BuildKit on, overlay2 (or the containerd image store), live-restore. Each file is validated by `dockerd`/`containerd` *before* it is written. |
| 🔁 **Reproducible** | The Docker version is one variable (`29`, `29.4`, `29.4.1`). Archives are byte-for-byte reproducible, and `manifest.json` records every package, version, hash and the source commit. |
| 🪶 **Zero target dependencies** | Pure bash on a stock Ubuntu Server. No Python, Ansible, `jq` or agents, and no network calls on the target, ever. |

## 🤔 Why airgap-docker?

Getting Docker onto a server with no internet access is a problem every platform team meets
eventually, and the usual answers are a gist, a forum thread, and an afternoon:

- **"Just download the .debs."** Then `containerd.io` is missing. Then `iptables`. Then a library that only a fresh server lacks. Each Docker release changes the list again.
- **`dpkg -i *.deb`** can silently **downgrade** libraries that are newer on the target, and leaves half-configured packages behind when it fails.
- **Loose files on a USB stick** have no manifest, no checksum list and no signature, which is a hard sell in regulated or classified environments.
- **The config is an afterthought.** Without log rotation, one chatty container fills `/var`, and cgroup driver mismatches surface months later.

| | Manual `.deb` copy | Local apt mirror | **airgap-docker** |
|---|:---:|:---:|:---:|
| Complete dependency closure | ⚠️ trial and error | ✅ (whole repo, GBs) | ✅ (only what Docker needs, ~120 MB) |
| No downgrades of host libraries | ❌ | ✅ | ✅ |
| Checksums + signature of everything shipped | ❌ | ⚠️ repo-level only | ✅ per file, plus unlisted-file detection |
| Production daemon config | ❌ | ❌ | ✅ validated before install |
| Preflight, health check, rollback | ❌ | ❌ | ✅ |
| Dry run with config diff | ❌ | ❌ | ✅ |
| Setup effort on the secure side | high | high (mirror infra) | one command |

## 🚀 Quick start

### 1. Get a bundle (connected machine)

**Download** a signed bundle from [Releases](https://github.com/Krishna7031/airgap-docker/releases), or **build** your own (needs `docker` or `podman` and GNU `tar`):

```bash
git clone https://github.com/Krishna7031/airgap-docker.git && cd airgap-docker
make bundle                          # newest Docker 29.x
make bundle DOCKER_VERSION=29.4.1    # or pin an exact release
```

```text
dist/
├── airgap-docker-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz
├── airgap-docker-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz.sha256
└── airgap-docker-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz.asc     # when signed
```

### 2. Carry it across

USB stick, data diode, cross-domain solution: anything that moves files. Take all three files.

### 3. Install (air-gapped Ubuntu 24.04)

```bash
sha256sum -c airgap-docker-*.tar.gz.sha256
tar -xzf airgap-docker-*.tar.gz && cd airgap-docker-*/
sudo ./install.sh --dry-run     # preview: preflight, verification, apt plan, config diff
sudo ./install.sh               # do it
```

<details>
<summary><b>What a successful install looks like</b> (abbreviated)</summary>

```text
[INFO ] ==> [1/7] Preflight checks
[INFO ] preflight: OS ubuntu 24.04 (noble) matches bundle target
[INFO ] preflight: systemd is init
[INFO ] preflight: cgroup v2 (unified) detected
[INFO ] preflight: no conflicting packages
[INFO ] ==> [2/7] Verifying bundle
[INFO ] SHA256SUMS OK: 41 files verified, no unlisted files
[INFO ] GPG signature OK: SHA256SUMS.asc signed by pinned key 0123…CDEF
[INFO ] ==> [3/7] Recording pre-install state
[INFO ] ==> [4/7] Installing packages (apt)
[INFO ] Packages added by this run: 14
[INFO ] ==> [5/7] Starting Docker with package defaults
[INFO ] Docker daemon is responding (after 2s)
[INFO ] ==> [6/7] Applying configuration
[INFO ] daemon.json validated by dockerd
[INFO ] containerd config.toml validated
[INFO ] ==> [7/7] Enabling services and final checks
[INFO ] Docker 29.4.1: storage=overlay2 cgroup-driver=systemd cgroup=v2
[INFO ] Docker CE 29.4.1 installed and running.
```
</details>

Changed your mind? `sudo ./uninstall.sh` removes exactly what was added and restores your previous config. Your images stay unless you ask otherwise.

## 🧭 How it works

```mermaid
flowchart LR
    subgraph C["🌐 Connected builder"]
        R["Docker apt repo<br/>(pinned key)"] --> B
        U["Ubuntu archive"] --> B
        B["build-bundle.sh<br/>clean ubuntu:24.04 container"] --> T["bundle.tar.gz<br/>+ .sha256 + .asc"]
    end
    T -->|"USB · diode · CDS"| V
    subgraph A["🔒 Air-gapped Ubuntu 24.04"]
        V["verify.sh<br/>SHA256 + GPG"] --> I["install.sh<br/>preflight → install → configure"]
        I --> D["docker.service ✅"]
        I -. "any failure" .-> X["automatic rollback"]
    end
```

**On the builder,** dependencies are resolved against the container's *pristine* package state, so nothing the target needs is skipped. Docker's repository key is checked against a pinned fingerprint. The result is a local apt repository plus a manifest, checksums and an optional signature, packed into a reproducible tarball.

**On the target,** apt uses *only* the bundle (isolated sources, lists and cache, with system apt config untouched). It installs what's missing, refuses downgrades, then proves Docker starts before and after configuration. Every run records its own state, so a rollback undoes that run and nothing else.

Deep dive: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## ⚙️ What gets configured

```json
{
  "exec-opts": ["native.cgroupdriver=systemd"],
  "storage-driver": "overlay2",
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "live-restore": true,
  "features": { "buildkit": true, "containerd-snapshotter": false }
}
```

Plus containerd with `SystemdCgroup = true` and its unused CRI plugin disabled, converted to your containerd's native config schema. Every value is a knob; put yours in a file **outside** the bundle so checksums stay valid:

```bash
cat > /root/site.env <<'EOF'
AGD_DATA_ROOT=/srv/docker
AGD_LOG_MAX_SIZE=50m
AGD_STORAGE_DRIVER=containerd     # Docker 29's own default image store
EOF
sudo ./install.sh --config /root/site.env --dry-run
```

Prefer your own `daemon.json`? `sudo ./install.sh --no-config`. Every setting and the reason for it: [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## 🔐 Verify before you trust

```bash
./verify.sh --tarball airgap-docker-*.tar.gz \
  --key release-signing-key.asc \
  --fingerprint <FINGERPRINT> --require-signature

gh attestation verify airgap-docker-*.tar.gz --repo Krishna7031/airgap-docker
```

> **Release signing key fingerprint:** *to be published with the first signed release.*
>
> Take the fingerprint from this page on GitHub, **never from inside the bundle**: a key that travels with the files can be swapped with them. The threat model, what is and isn't protected, and key management are in [docs/SECURITY-MODEL.md](docs/SECURITY-MODEL.md).

## 🧩 Compatibility

| Target | Arch | Docker | Status |
|---|---|---|---|
| Ubuntu 24.04 LTS (noble) | amd64 | 29.x | ✅ supported |
| Ubuntu 24.04 LTS (noble) | arm64 | 29.x | 🗓 planned |
| Ubuntu 22.04 · Debian 12/13 | amd64 | 29.x | 🗓 planned |
| RHEL · Rocky · Alma | amd64 | 29.x | 🗓 planned |

Bundled: `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin`, `pigz`, and all their dependencies.
The **build machine** can be any Linux or macOS host with docker or podman.

## 📚 Documentation

| | |
|---|---|
| [Usage](docs/USAGE.md) | Full walkthrough, USB transfer, every flag, exit codes |
| [Configuration](docs/CONFIGURATION.md) | Every setting applied, why, and how to override it |
| [Architecture](docs/ARCHITECTURE.md) | Two-machine flow, bundle layout, design decisions |
| [Troubleshooting](docs/TROUBLESHOOTING.md) | 14 real failure modes with root cause and fix |
| [Security model](docs/SECURITY-MODEL.md) | Threat model, out-of-band verification, key management |

## ❓ FAQ

<details>
<summary><b>Does the air-gapped server need any network access at all?</b></summary>

No. `install.sh` makes no network connections. apt is pointed only at the bundle's local repository, in a temporary directory, with your system's apt sources untouched.
</details>

<details>
<summary><b>What if Docker is already installed?</b></summary>

If the bundle is newer, it upgrades in place (`live-restore` keeps containers running). If the installed Docker is newer than the bundle, it refuses to downgrade and tells you why. Ubuntu's own `docker.io` package conflicts with Docker CE; preflight detects it and tells you how to remove it.
</details>

<details>
<summary><b>Why not just run a local apt mirror?</b></summary>

If you already run one, use it. airgap-docker is for the far more common case where standing up mirror infrastructure on the secure side isn't an option, and you need one auditable artifact that a reviewer can sign off on.
</details>

<details>
<summary><b>Can I edit the config inside the bundle?</b></summary>

Don't. Any change breaks `SHA256SUMS`, and that's deliberate. Put overrides in a separate file and pass it with `--config`.
</details>

<details>
<summary><b>Is this an official Docker project?</b></summary>

No. It's an independent community project that installs the official, unmodified Docker CE packages from Docker's own repository.
</details>

## 🗺 Roadmap

- [x] Ubuntu 24.04 · amd64 · Docker CE 29.x
- [x] Signed bundles, provenance attestations, offline install test in CI
- [ ] Ubuntu 22.04 and Debian 12/13 targets
- [ ] arm64 bundles
- [ ] RHEL / Rocky / Alma (rpm backend)
- [ ] Optional image payload (`docker save` of base images, a local registry)
- [ ] Kubernetes bootstrap (kubeadm + CRI-enabled containerd)
- [ ] Full-VM end-to-end tests in CI · SBOM per bundle

Want something higher on the list? [Open an issue](https://github.com/Krishna7031/airgap-docker/issues) and say what your environment needs.

## 🤝 Contributing

Bug reports, new targets and docs fixes are all welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md); `make test-docker` runs the whole lint and test suite with nothing but Docker installed. Security issues go to [private reporting](SECURITY.md), please.

If airgap-docker saves you an afternoon, a ⭐ helps the next person find it.

## 📄 License

[Apache License 2.0](LICENSE) © 2026 Sai Krishna and contributors.

<sub>airgap-docker is not affiliated with or endorsed by Docker, Inc. Docker and the Docker logo are trademarks of Docker, Inc.</sub>
