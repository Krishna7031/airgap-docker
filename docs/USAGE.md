# Usage

This walkthrough takes Docker CE from a connected workstation onto an air-gapped Ubuntu
24.04 server. Sample output is abbreviated; versions are illustrative.

- [1. Build the bundle (connected machine)](#1-build-the-bundle-connected-machine)
- [2. Verify before transfer](#2-verify-before-transfer)
- [3. Transfer (USB / data diode / cross-domain)](#3-transfer)
- [4. Verify on the air-gapped side](#4-verify-on-the-air-gapped-side)
- [5. Install](#5-install)
- [6. Check the result](#6-check-the-result)
- [7. Upgrade, reconfigure, uninstall](#7-upgrade-reconfigure-uninstall)
- [Command reference](#command-reference)
- [Exit codes](#exit-codes)

## 1. Build the bundle (connected machine)

Requirements: bash ≥ 4.4, `docker` or `podman`, GNU `tar`, `gzip`, `sha256sum`; `gpg` to sign.
The machine's own OS does not matter: packages are resolved inside a clean `ubuntu:24.04` container.

```console
$ make bundle
./scripts/build-bundle.sh --output-dir dist
2026-12-07T10:02:11Z [INFO ] docker-offline-kit 0.1.0: Docker '29' for ubuntu-24.04 (noble) amd64
2026-12-07T10:02:11Z [INFO ] Pulling builder image ubuntu:24.04
2026-12-07T10:02:14Z [INFO ] Resolving packages inside ubuntu:24.04
2026-12-07T10:02:15Z [INFO ] container: snapshotting pristine dpkg status of ubuntu noble
2026-12-07T10:02:27Z [INFO ] container: Docker apt key fingerprint verified (9DC858229FC7DD38854AE2D88D81803C0EBFCD88)
2026-12-07T10:02:31Z [INFO ] container: selected docker-ce 5:29.4.1-1~ubuntu.24.04~noble
2026-12-07T10:02:31Z [INFO ] container: downloading transitive closure of: docker-ce=5:29.4.1-1~ubuntu.24.04~noble docker-ce-cli=... containerd.io docker-buildx-plugin docker-compose-plugin pigz
2026-12-07T10:02:58Z [INFO ] container: done (31 packages)
2026-12-07T10:02:58Z [INFO ] Assembling docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64
2026-12-07T10:03:01Z [INFO ] Bundle ready: /home/me/docker-offline-kit/dist/docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz (118M, 31 packages, Docker 29.4.1)
2026-12-07T10:03:01Z [INFO ] SHA256: 6f1c...e9a2
2026-12-07T10:03:01Z [WARN ] Bundle is NOT signed (set DOK_SIGN_KEY or --sign-key)
```

Useful variations:

```bash
./scripts/build-bundle.sh --docker-version 29.4.1          # exact release
./scripts/build-bundle.sh --docker-version 29.4            # newest 29.4.x
./scripts/build-bundle.sh --sign-key 0xABCDEF0123456789    # sign SHA256SUMS + tarball
./scripts/build-bundle.sh --runtime podman
./scripts/build-bundle.sh --builder-image ubuntu:24.04@sha256:<digest>   # fully pinned build
```

Running the same command twice is safe: the work happens in a temp dir and the finished
tarball replaces the old one atomically. If any package cannot be resolved, the build
**fails** (exit 8) rather than producing a partial bundle.

Output in `dist/`:

```text
docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz
docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz.sha256
docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz.asc   # only when signed
```

## 2. Verify before transfer

Catch a corrupt download before it reaches the secure side:

```console
$ ./scripts/verify.sh --tarball dist/docker-offline-kit-*.tar.gz
[INFO ] SHA256 OK: docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz
[WARN ] No signature (....tar.gz.asc); integrity checked, authenticity NOT checked
[INFO ] Verification passed
```

For a release download, also check the signature with the fingerprint from the README
on GitHub:

```bash
./scripts/verify.sh --tarball docker-offline-kit-*.tar.gz \
  --key release-signing-key.asc --fingerprint <FINGERPRINT> --require-signature
```

## 3. Transfer

Copy the `.tar.gz`, `.sha256` and (if present) `.asc` together. Example with a USB stick
formatted ext4 or exFAT:

```bash
# connected side
lsblk                                   # identify the stick, e.g. /dev/sdb1
sudo mount /dev/sdb1 /mnt/usb
cp dist/docker-offline-kit-*.tar.gz* /mnt/usb/
sync && sudo umount /mnt/usb

# air-gapped side
sudo mount /dev/sdb1 /mnt/usb
mkdir -p ~/dok && cp /mnt/usb/docker-offline-kit-*.tar.gz* ~/dok/
sudo umount /mnt/usb
```

Notes:

- **FAT32** cannot hold files over 4 GiB. Bundles are ~120 MB today, so that's fine, but
  use exFAT/ext4 if you later add image payloads.
- Through a **data diode or cross-domain solution**, send all three files; most CDS scanners
  accept `.tar.gz`. If yours unpacks archives, transfer the *extracted* directory and rely
  on step 4's `SHA256SUMS` check, which is designed for exactly that.
- Write down the SHA256 from step 1 on the transfer form; step 4 must print the same value.

## 4. Verify on the air-gapped side

```console
$ cd ~/dok
$ sha256sum -c docker-offline-kit-*.tar.gz.sha256
docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64.tar.gz: OK
$ tar -xzf docker-offline-kit-*.tar.gz
$ cd docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64
$ sudo ./verify.sh
[INFO ] SHA256SUMS OK: 41 files verified, no unlisted files
[INFO ] GPG signature OK: SHA256SUMS.asc signed by pinned key 0123...CDEF
[INFO ] Verification passed
```

`install.sh` runs the same verification again; doing it by hand first is about knowing
before you change anything.

## 5. Install

Always preview first. `--dry-run` runs preflight and verification for real, asks apt to
*simulate* the transaction, and shows a diff of the configuration it would write:

```console
$ sudo ./install.sh --dry-run
[INFO ] docker-offline-kit install: bundle docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64 (Docker 29.4.1, installer=apt, DRY RUN)
[INFO ] ==> [1/7] Preflight checks
[INFO ] preflight: running as root
[INFO ] preflight: OS ubuntu 24.04 (noble) matches bundle target
[INFO ] preflight: architecture amd64
[INFO ] preflight: systemd is init
[INFO ] preflight: cgroup v2 (unified) detected
[INFO ] preflight: 38211 MiB free on /var
[INFO ] preflight: no conflicting packages
[INFO ] ==> [2/7] Verifying bundle
[INFO ] SHA256SUMS OK: 41 files verified, no unlisted files
[INFO ] ==> [4/7] Installing packages (apt)
[INFO ] [dry-run] apt would perform:
[INFO ]   Inst containerd.io (2.2.1-1~ubuntu.24.04~noble file:debs ./ [amd64])
[INFO ]   Inst docker-ce-cli (5:29.4.1-1~ubuntu.24.04~noble file:debs ./ [amd64])
[INFO ]   Inst docker-ce (5:29.4.1-1~ubuntu.24.04~noble file:debs ./ [amd64])
[INFO ]   ...
[INFO ] ==> [6/7] Applying configuration
[INFO ] /etc/docker/daemon.json: will be created
[INFO ] Dry run complete: no changes were made
```

Then install:

```console
$ sudo ./install.sh
...
[INFO ] ==> [4/7] Installing packages (apt)
[INFO ] Packages added by this run: 14
[INFO ] ==> [5/7] Starting Docker with package defaults
[INFO ] Docker daemon is responding (after 2s)
[INFO ] ==> [6/7] Applying configuration
[INFO ] daemon.json validated by dockerd
[INFO ] containerd config converted to native schema version 3
[INFO ] containerd config.toml validated
[INFO ] Restarting containerd and docker with the new configuration
[INFO ] Docker daemon is responding (after 1s)
[INFO ] ==> [7/7] Enabling services and final checks
[INFO ] Docker 29.4.1: storage=overlay2 cgroup-driver=systemd cgroup=v2
[INFO ] github.com/docker/buildx v0.2x.x ...
[INFO ] Docker Compose version v2.x.x
[INFO ] Docker CE 29.4.1 installed and running. Log: /var/log/docker-offline-kit/install-20261207T101502Z.log
```

Common options:

```bash
sudo ./install.sh --config /root/site.env          # site overrides (see CONFIGURATION.md)
sudo ./install.sh --no-config                      # packages only, keep your own daemon.json
sudo ./install.sh --require-signature --fingerprint <FPR>   # enforce signed bundles
sudo ./install.sh --verbose                        # DEBUG-level log
```

> Don't edit files *inside* the bundle (for example `config/defaults.env`): that breaks
> `SHA256SUMS` on purpose. Put site-specific values in a separate file passed with `--config`.

## 6. Check the result

```bash
docker info --format '{{.ServerVersion}} {{.Driver}} {{.CgroupDriver}} cgroup-v{{.CgroupVersion}}'
cat /etc/docker/daemon.json
systemctl is-enabled docker containerd
docker buildx version && docker compose version
# With an image you brought across (e.g. `docker save` on the connected side):
docker load -i alpine.tar && docker run --rm alpine:3 echo ok
```

Non-root use: `sudo usermod -aG docker <user>` and log in again. Membership of the
`docker` group is equivalent to root on that host; decide deliberately.

## 7. Upgrade, reconfigure, uninstall

- **Upgrade:** build a newer bundle and run its `install.sh`. apt upgrades in place;
  `live-restore` keeps running containers up across the daemon restart. Downgrades are
  refused; see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#installed-docker-is-newer-than-the-bundle).
- **Reconfigure:** re-run `install.sh --config new.env`. Packages already present are left
  alone and only the configuration step changes anything.
- **Uninstall:** `sudo ./uninstall.sh` purges every package the kit added (and nothing the
  host already had) and restores `daemon.json`/`config.toml` to their pre-kit state.
  Images and volumes stay in `/var/lib/docker` unless you add `--purge-data`.
- **Roll back one run:** `sudo ./uninstall.sh --rollback <run-id>`. Run ids are the
  directory names under `/var/lib/docker-offline-kit/runs/`.

## Command reference

| Script | Runs on | Purpose | `--help` |
|---|---|---|---|
| `scripts/build-bundle.sh` | connected | resolve, download, assemble, checksum, sign | yes |
| `install.sh` | target (root) | preflight, verify, install, configure, start | yes |
| `verify.sh` | either | SHA256 + GPG verification of tarball or directory | yes |
| `uninstall.sh` | target (root) | full uninstall or single-run rollback | yes |

Environment knobs are listed in [CONFIGURATION.md](CONFIGURATION.md).

## Exit codes

| Code | Meaning | Changes made? |
|---|---|---|
| 0 | Success | yes (as requested) |
| 1 | Unexpected error (message names the failing command) | possibly; check the log |
| 2 | Usage error: bad flag, bad config key/value, run from git checkout | no |
| 3 | Preflight failed: not root, wrong OS/arch, no systemd, conflicts, low disk, missing tool | no |
| 4 | Bundle verification failed: checksum, unlisted file, signature | no |
| 5 | Package installation failed | rolled back automatically |
| 6 | Configuration invalid, or daemon failed to start with it | rolled back automatically |
| 7 | Rollback/uninstall could not complete | **yes, manual cleanup needed** ([guide](TROUBLESHOOTING.md#rollback-failed)) |
| 8 | Bundle build failed (build-bundle.sh only) | n/a |
