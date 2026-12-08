# Configuration

Every setting airgap-docker applies is listed here, with why it is set and how to
change it. Defaults live in [`config/defaults.env`](../config/defaults.env); the two
templates are [`config/docker-daemon.json.tmpl`](../config/docker-daemon.json.tmpl) and
[`config/containerd-config.toml.tmpl`](../config/containerd-config.toml.tmpl).

## How overrides work

All knobs are `AGD_*` variables. Precedence, highest first:

1. Command-line flags (`--installer`, `--docker-version`, …)
2. The file passed with `--config <file>`
3. Environment variables (`sudo AGD_LOG_MAX_FILE=5 ./install.sh`)
4. `config/defaults.env` (plus `config/targets/<target>.env` and the bundle's `bundle.env`)

Config files are **parsed, never sourced**: only `KEY=VALUE` lines with `AGD_*` keys are
accepted, a typo in a key name is an error (exit 2), and `$(...)` is taken literally.

A site override file, kept *outside* the bundle so checksums stay valid:

```bash
# /root/site.env
AGD_DATA_ROOT=/data/docker
AGD_LOG_MAX_SIZE=50m
AGD_LOG_MAX_FILE=5
AGD_STORAGE_DRIVER=containerd
```

```bash
sudo ./install.sh --config /root/site.env --dry-run   # review the diff
sudo ./install.sh --config /root/site.env
```

To manage `daemon.json` entirely yourself, use `--no-config`: packages are installed and
started with Docker's defaults, and your files are left untouched.

## dockerd: `/etc/docker/daemon.json`

Rendered output with the defaults:

```json
{
  "exec-opts": ["native.cgroupdriver=systemd"],
  "storage-driver": "overlay2",
  "data-root": "/var/lib/docker",
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "live-restore": true,
  "features": {
    "buildkit": true,
    "containerd-snapshotter": false
  }
}
```

Before installing, the file is checked with `dockerd --validate`. An existing file is
backed up and a unified diff is logged.

| Setting | Knob (default) | Why |
|---|---|---|
| `exec-opts: native.cgroupdriver` | `AGD_CGROUP_DRIVER` (`systemd`) | On systemd hosts, and especially with cgroup v2 (Ubuntu 24.04's default), having one cgroup manager avoids two views of resource accounting. It also matches what kubelet expects if the node ever joins Kubernetes. `cgroupfs` is accepted for legacy setups. |
| `storage-driver` | `AGD_STORAGE_DRIVER` (`overlay2`) | See [Storage: overlay2 vs the containerd image store](#storage-overlay2-vs-the-containerd-image-store). The key is omitted when `containerd` is selected. |
| `data-root` | `AGD_DATA_ROOT` (`/var/lib/docker`) | Often moved to a dedicated volume in air-gapped estates. Must be an absolute path on a filesystem that supports overlay (ext4, xfs with `ftype=1`). |
| `log-driver` | `AGD_LOG_DRIVER` (`json-file`) | `json-file` keeps `docker logs` working and is what most log shippers tail. `local` is a more compact alternative and accepts the same rotation options. |
| `log-opts.max-size` | `AGD_LOG_MAX_SIZE` (`10m`) | Without rotation, one chatty container can fill `/var` and take down the host. This is the most common unforced outage on fresh Docker installs. |
| `log-opts.max-file` | `AGD_LOG_MAX_FILE` (`3`) | Up to 30 MB per container with the defaults. |
| `live-restore` | `AGD_LIVE_RESTORE` (`true`) | Containers keep running while dockerd restarts or is upgraded, which matters when the next maintenance window is weeks away. **Not compatible with Swarm mode**: set `false` on Swarm nodes. |
| `features.buildkit` | always `true` | BuildKit has been the default builder since Docker 23. Setting it explicitly protects against environment overrides (`DOCKER_BUILDKIT=0`) and documents intent. |
| `features.containerd-snapshotter` | derived from `AGD_STORAGE_DRIVER` | `false` with `overlay2`, `true` with `containerd`. Set explicitly so behaviour does not depend on whether this is a "fresh install" in Docker's eyes. |

### Storage: overlay2 vs the containerd image store

Docker Engine 29 makes the **containerd image store** (overlayfs *snapshotter*) the
default for fresh installs. The kit defaults to the classic **overlay2 graph driver** instead:

| | `overlay2` (kit default) | `containerd` (Docker 29 default) |
|---|---|---|
| Maturity / runbook coverage | Very high; most existing docs, monitoring and disk-usage tooling assume it | Newer; some tooling and habits (`du /var/lib/docker/overlay2`) don't apply |
| Image data location | `/var/lib/docker/overlay2` | `/var/lib/containerd` |
| Multi-platform images, attestations, `docker save` of multi-arch | Limited | Native |
| Disk usage | One copy of layers | Compressed blobs plus unpacked snapshots, so usage can be noticeably higher |

The conservative choice suits estates where upgrades are rare and operators rely on
existing runbooks. Choose `AGD_STORAGE_DRIVER=containerd` if you need multi-platform
images or want to follow Docker's direction. **Switching on a host with existing images
hides them** (it does not delete them); the installer warns when it detects this.

## containerd: `/etc/containerd/config.toml`

Rendered from the template (schema v3), then converted with `containerd config migrate`
to the installed containerd's own schema (for example v4 on containerd 2.4), which makes
every default explicit. It is validated with `containerd config dump` before installing.

| Setting | Knob (default) | Why |
|---|---|---|
| `disabled_plugins = ["io.containerd.grpc.v1.cri"]` | `AGD_CONTAINERD_ENABLE_CRI` (`false`) | Docker does not use containerd's CRI plugin; Docker's own `containerd.io` package disables it too. Keeping it off removes an unused API from the attack surface. Set `true` only if kubelet will talk to this containerd directly. |
| `[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc.options] SystemdCgroup` | `AGD_CONTAINERD_SYSTEMD_CGROUP` (`true`) | Read only by the CRI runtime. Setting it now means that enabling CRI for Kubernetes later can't produce the classic "kubelet uses systemd, containerd uses cgroupfs" mismatch. |

> **What "containerd uses the systemd cgroup driver" means for Docker.** Containers started
> by `docker run` get their cgroup driver from dockerd (`exec-opts` above), which passes it
> to containerd/runc for each container. The `SystemdCgroup` key only affects containers
> created through containerd's CRI API. The kit sets both, so the answer is "systemd"
> whichever way a container is created.

On containerd 1.x (not shipped with Docker 29), the containerd file is left untouched
with a warning, because the template's schema doesn't apply.

## Package / build knobs

| Knob | Default | Meaning |
|---|---|---|
| `AGD_DOCKER_VERSION` | `29` | Stream or exact version to bundle: `29`, `29.4`, `29.4.1`. |
| `AGD_TARGET` | `ubuntu-24.04` | Selects `config/targets/<name>.env`. |
| `AGD_ARCH` | `amd64` | Phase 1 supports amd64 only. |
| `AGD_EXTRA_PACKAGES` | `pigz` | Space-separated extras resolved into the bundle and installed. |
| `AGD_DOCKER_GPG_FINGERPRINT` | `9DC8…CD88` | Pinned fingerprint of Docker's apt repository key; the build aborts on mismatch. |
| `AGD_CONTAINER_RUNTIME` | `docker` | `docker` or `podman` on the build host. |
| `AGD_OUTPUT_DIR` | `dist` | Where bundles are written. |
| `AGD_SIGN_KEY` | *(empty)* | GPG key id/fingerprint to sign with. |
| `AGD_SIGNING_KEY_FINGERPRINT` | *(empty)* | Signer fingerprint `verify.sh` pins when `--fingerprint` isn't given. |

Target files (`config/targets/ubuntu-24.04.env`) define `AGD_OS_ID`, `AGD_OS_VERSION_ID`,
`AGD_OS_CODENAME`, `AGD_DOCKER_APT_URL`, `AGD_DOCKER_APT_CHANNEL`, `AGD_BUILDER_IMAGE`
and `AGD_CONFLICTING_PACKAGES`.

## Install-time knobs

| Knob | Default | Meaning |
|---|---|---|
| `AGD_INSTALLER` | `apt` | `apt`: local apt repo, installs only what's missing, never downgrades. `dpkg`: `dpkg -i` of every bundled package not already present at ≥ version. See [ARCHITECTURE.md](ARCHITECTURE.md#apt-vs-dpkg-installer). |
| `AGD_MIN_FREE_MB` | `2048` | Minimum free MiB on `/var`. |
| `AGD_DAEMON_TIMEOUT` | `60` | Seconds to wait for `docker info` after a (re)start. |
| `AGD_ROLLBACK_ON_FAILURE` | `true` | Run `uninstall.sh --rollback` automatically on failure (same as omitting `--no-rollback`). |
| `AGD_STATE_DIR` | `/var/lib/airgap-docker` | Rollback state and config backups (mode 0700). |
| `AGD_LOG_DIR` | `/var/log/airgap-docker` | Install/uninstall logs. |
| `AGD_CONTAINERD_ROOT` | `/var/lib/containerd` | Used only to decide what uninstall/rollback may delete. |
| `AGD_ALLOW_UNSUPPORTED_OS` | `0` | Downgrade the OS-version preflight to a warning. For lab use only. |
| `AGD_LOG_LEVEL` | `INFO` | `DEBUG`, `INFO`, `WARN`, `ERROR` (`--verbose` = `DEBUG`). |
| `AGD_LOG_COLOR` | `auto` | `auto`, `always`, `never`; `NO_COLOR` is honoured. |

## Recipes

**Docker data on a separate volume**

```bash
AGD_DATA_ROOT=/srv/docker
```

**Swarm node** (live-restore must be off)

```bash
AGD_LIVE_RESTORE=false
```

**Future Kubernetes node using this containerd**

```bash
AGD_CONTAINERD_ENABLE_CRI=true
AGD_CONTAINERD_SYSTEMD_CGROUP=true
```

**Keep your existing hand-tuned daemon.json**

```bash
sudo ./install.sh --no-config
```

**Settings the kit does not template** (registry mirrors, `insecure-registries`, `bip`,
`default-address-pools`, proxies): use `--no-config` and manage `daemon.json` with your
configuration tool, or extend the template. Adding a knob is a small PR; see
[CONTRIBUTING.md](../CONTRIBUTING.md).
