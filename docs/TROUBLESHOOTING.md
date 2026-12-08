# Troubleshooting

Start with the log: every run writes `/var/log/docker-offline-kit/install-<timestamp>.log`.
Re-run with `--verbose` for DEBUG detail, and use `--dry-run` to reproduce preflight,
verification and apt resolution without changing anything. The exit code tells you which
phase failed ([table](USAGE.md#exit-codes)).

| # | Symptom | Exit |
|---|---|---|
| 1 | [apt/dpkg reports unmet dependencies](#unmet-dependencies) | 5 |
| 2 | [Installed Docker is newer than the bundle](#installed-docker-is-newer-than-the-bundle) | 5 |
| 3 | [docker.service fails: cgroup driver / duplicate directive](#cgroup-driver) | 6 |
| 4 | [docker.service fails: overlay2 not supported](#overlay2-not-supported) | 6 |
| 5 | [Conflicting packages installed](#conflicting-packages) | 3 |
| 6 | [SHA256SUMS verification failed / unlisted files](#checksum-failed) | 4 |
| 7 | [Signature present but no key / fingerprint mismatch](#signature-problems) | 4 |
| 8 | [systemd is not running as init](#no-systemd) | 3 |
| 9 | [Images "disappeared" after install](#images-disappeared) | 0 |
| 10 | [dpkg lock held by another process](#dpkg-lock) | 1/5 |
| 11 | [live-restore incompatible with swarm mode](#swarm-live-restore) | 6 |
| 12 | [Rollback failed](#rollback-failed) | 7 |
| 13 | [Rolled back, but Docker is still the new version](#rollback-after-upgrade) | 5/6 |
| 14 | [Harmless messages you can ignore](#harmless-messages) | — |

---

<a id="unmet-dependencies"></a>
## 1. apt/dpkg reports unmet dependencies

```text
[ERROR] apt: docker-ce : Depends: libxyz1 (>= 2.0) but 1.8 is to be installed
[ERROR] The bundle does not satisfy a dependency on this host
```

**Root cause.** The closure was resolved against a clean `ubuntu:24.04` image. Your host
differs in a way that matters: usually it is **older** than the point release the bundle was
built against (it hasn't had updates for months), or it has packages pinned or held
(`apt-mark showhold`). With `--installer dpkg`, a library being older than a bundled
package's minimum also shows up here.

**Fix.**
- Use the default `--installer apt`. It reports the exact package and version it can't satisfy.
- If the host is behind on updates, the cleanest fix is to bring the OS up to date through
  your normal offline patch channel, then install.
- Or build a bundle that carries the newer library: add it to `DOK_EXTRA_PACKAGES`
  (e.g. `DOK_EXTRA_PACKAGES="pigz libxyz1"`) and rebuild.
- Check holds: `apt-mark showhold`, and `/etc/apt/preferences.d/` for pins.

<a id="installed-docker-is-newer-than-the-bundle"></a>
## 2. Installed Docker is newer than the bundle

```text
[ERROR] apt: The following packages will be DOWNGRADED: docker-ce docker-ce-cli
[ERROR] The installed Docker packages are NEWER than this bundle. Downgrades are refused on purpose
```

**Root cause.** The installer never downgrades. Daemon downgrades can leave
`/var/lib/docker` in a format the older daemon cannot read.

**Fix.** Use a bundle at least as new as what's installed (`docker version`). If you really
need the older release: `sudo ./uninstall.sh` (data is kept unless `--purge-data`), then
install the older bundle, and test that your containers start.

<a id="cgroup-driver"></a>
## 3. docker.service fails to start: cgroup driver mismatch or duplicate directive

```text
unable to configure the Docker daemon with file /etc/docker/daemon.json:
the following directives are specified both as a flag and in the configuration file:
exec-opts: (from flag: [native.cgroupdriver=cgroupfs], from file: [native.cgroupdriver=systemd])
```

**Root cause.** A systemd drop-in (`/etc/systemd/system/docker.service.d/*.conf`) or an edited
unit passes `--exec-opt` (or `-H`, `--storage-driver`, …) on the command line, and the kit's
`daemon.json` sets the same key. dockerd refuses any key set both ways. The other classic
case is a node where kubelet was configured for `cgroupfs` while Docker/containerd use
`systemd`, which shows up as pods failing with cgroup errors.

**Fix.**
```bash
systemctl cat docker.service           # look for ExecStart overrides
sudo grep -r exec-opt /etc/systemd/system/docker.service.d/
```
Remove the flag from the drop-in (preferred: one source of truth in `daemon.json`), or set
`DOK_CGROUP_DRIVER=cgroupfs` in your `--config` file to match, or install with `--no-config`.
Then `sudo systemctl daemon-reload && sudo systemctl restart docker`. For Kubernetes,
set kubelet's `cgroupDriver: systemd`.

<a id="overlay2-not-supported"></a>
## 4. docker.service fails: overlay2 / overlayfs not supported

```text
failed to start daemon: error initializing graphdriver: driver not supported: overlay2
```

**Root cause.** The data root is on a filesystem overlayfs can't use as its upper layer: XFS
formatted with `ftype=0`, NFS, some ZFS/btrfs setups, or tmpfs with restrictions. Less often,
a hardened kernel has the `overlay` module blacklisted (preflight warns about this).

**Fix.**
```bash
df -T /var/lib/docker                  # filesystem type
xfs_info /var/lib/docker | grep ftype  # must be ftype=1
lsmod | grep overlay || sudo modprobe overlay
grep -r overlay /etc/modprobe.d/       # blacklist entries
```
Move the data root to ext4 or XFS with `ftype=1` (`DOK_DATA_ROOT=/srv/docker`), or remove the
module blacklist. Re-run the install; the failed attempt was rolled back.

<a id="conflicting-packages"></a>
## 5. Conflicting packages installed

```text
preflight: conflicting packages installed: docker.io containerd runc
```

**Root cause.** Ubuntu's own `docker.io`, `containerd` and `runc` packages conflict with
Docker's `docker-ce`, `containerd.io` (which bundles runc) and friends.

**Fix.** Back up anything you need from `/var/lib/docker`, then remove them with
`sudo apt-get remove docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc`.
Removal needs no network. Data in `/var/lib/docker` is kept by `remove` (not `purge`).

<a id="checksum-failed"></a>
## 6. SHA256SUMS verification failed, or "files not covered by SHA256SUMS"

**Root cause.**
- **Corruption in transfer:** a USB stick pulled without `sync`, or a truncated download.
  Compare `sha256sum` of the tarball on both sides.
- **The bundle was edited**, often `config/defaults.env` "just to change one value". This is
  intended to fail: put changes in a separate file passed with `--config`.
- **Extra files appeared:** a CDS or AV scanner added sidecar files, or you copied a `.deb`
  into `debs/`. Unlisted files are rejected so nothing can be injected unnoticed.
- **Line-ending conversion** by a Windows-based transfer step (scripts become CRLF).

**Fix.** Re-extract from a tarball whose `.sha256` checks out. Never "fix" `SHA256SUMS` by
regenerating it on the target, because that defeats the check.

<a id="signature-problems"></a>
## 7. "Signature present but no public key found" / "made by X, not the pinned key Y"

**Root cause.** A signed bundle was built but the public key wasn't shipped or passed, or the
fingerprint you pinned doesn't match the signer. The latter is either a typo, a key rotation
you haven't picked up, or a bundle that did not come from who you think.

**Fix.** Pass the key explicitly: `--key release-signing-key.asc`. Compare the signer
fingerprint printed by `verify.sh` with the one in the project README **on GitHub** (or your
organisation's published copy). If they differ and there's no announced rotation, stop and
report it ([SECURITY.md](../SECURITY.md)).

<a id="no-systemd"></a>
## 8. "systemd is not running as init"

**Root cause.** You're inside a container, a chroot, WSL1, or an image build. The installer
manages `docker.service` through systemd and won't pretend otherwise.

**Fix.** Run on the real host or VM. For image builds (Packer, etc.), install inside a booted
VM. CI uses `tests/integration/offline-resolve.sh` to test the package layer without systemd.

<a id="images-disappeared"></a>
## 9. Images "disappeared" after install or reconfigure

**Root cause.** The storage backend changed between `overlay2` (images in
`/var/lib/docker/overlay2`) and the containerd image store (images in
`/var/lib/containerd`). Docker 29 uses the containerd store on fresh installs, so a host that
had Docker 29 before the kit, now set to `overlay2`, shows an empty `docker images`. Nothing
is deleted; it's in the other store.

**Fix.** Pick one and stay with it: set `DOK_STORAGE_DRIVER` to what the host used before and
re-run `install.sh --config ...`. To migrate, `docker save` the images under the old setting
and `docker load` them under the new one.

<a id="dpkg-lock"></a>
## 10. dpkg lock held by another process

```text
E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1234 (unattended-upgr)
```

**Root cause.** `unattended-upgrades` or `apt-daily` timers still run on air-gapped hosts. They
find nothing to download, but they take the lock. Or a second `install.sh` is running; the
kit's own lock (`/var/lib/docker-offline-kit.lock`) reports that case explicitly.

**Fix.** Wait for it to finish (`systemctl status unattended-upgrades apt-daily.service`), then
re-run. On permanently offline hosts consider `systemctl disable --now apt-daily.timer
apt-daily-upgrade.timer`, under your own patching policy.

<a id="swarm-live-restore"></a>
## 11. "live-restore daemon configuration is incompatible with swarm mode"

**Root cause.** The node is a Swarm manager or worker, and `live-restore` (on by default here) can't
be combined with Swarm.

**Fix.** `DOK_LIVE_RESTORE=false` in your `--config` file, then re-run `install.sh`.

<a id="rollback-failed"></a>
## 12. Rollback failed (exit 7)

**Root cause.** Automatic rollback couldn't purge a core package, usually because something
installed in the meantime depends on it, or dpkg itself is in a broken state.

**Fix.**
```bash
sudo dpkg --audit                              # what's half-installed?
sudo dpkg --configure -a                       # finish interrupted configuration
ls /var/lib/docker-offline-kit/runs/           # find the run id
sudo ./uninstall.sh --rollback <run-id> --verbose
```
Config backups are plain files under `/var/lib/docker-offline-kit/runs/<run-id>/backup/`
(paths mirror `/`). An `.absent` file means "this file did not exist before". You can restore
by hand if needed. State is kept until a rollback or uninstall completes.

<a id="rollback-after-upgrade"></a>
## 13. Rolled back, but Docker is still the new version

**Root cause.** By design: rollback removes packages the run **added** and restores config,
but never downgrades packages the run **upgraded** (see #2 for why). The rollback log lists
them: `Upgraded by this run and NOT downgraded by rollback: docker-ce (… -> …)`.

**Fix.** Usually the new version with the previous config is fine. To get the old version
back: `sudo ./uninstall.sh`, then `install.sh` from the older bundle.

<a id="harmless-messages"></a>
## 14. Harmless messages you can ignore

- `N: Download is performed unsandboxed as root ...`: apt reading the bundle's local repo.
- `debconf: delaying package configuration, since apt-utils is not installed`: minimal hosts.
- `W: ... does not have a Release file` / `Data from such a repository can't be authenticated`:
  the local repo is `[trusted=yes]` by design; authenticity comes from `SHA256SUMS` + GPG
  ([why](ARCHITECTURE.md#apt-vs-dpkg-installer)).
- `preflight: cgroup v1 or hybrid hierarchy detected`: works, but plan a move to cgroup v2.
- containerd log `Configuration migrated from version 3`: you're running a config not
  written by the kit (the kit converts to the native schema). Re-run `install.sh` to rewrite it.
