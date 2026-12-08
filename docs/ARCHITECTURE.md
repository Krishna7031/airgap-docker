# Architecture

## Two-machine flow

```mermaid
flowchart LR
    subgraph C["Connected builder"]
        R["Docker apt repo<br/>download.docker.com"] --> B
        U["Ubuntu archive"] --> B
        B["build-bundle.sh<br/>(clean ubuntu:24.04 container)"] --> T["bundle .tar.gz<br/>+ .sha256 + .asc"]
    end
    T -->|"USB / data diode / CDS"| V
    subgraph A["Air-gapped target (Ubuntu 24.04)"]
        V["verify.sh<br/>SHA256 + GPG"] --> I["install.sh<br/>preflight → install → configure"]
        I --> D["docker.service<br/>containerd.service"]
        I -. "on failure" .-> X["uninstall.sh --rollback"]
    end
```

The same flow in plain text, for terminals and printed runbooks:

```text
  CONNECTED BUILDER                       TRANSFER             AIR-GAPPED TARGET
 ┌───────────────────────────────────┐                      ┌──────────────────────────────────┐
 │ build-bundle.sh                   │                      │ verify.sh                        │
 │  1 docker run ubuntu:24.04        │   .tar.gz            │   sha256sum -c, no unlisted files│
 │  2 snapshot pristine dpkg status  │   .tar.gz.sha256     │   gpg --verify (pinned fpr)      │
 │  3 add Docker repo (pinned key)   │ ──────────────────▶  │ install.sh                       │
 │  4 resolve 29.x, download closure │   .tar.gz.asc        │   preflight → verify → state     │
 │  5 apt-ftparchive index           │   (USB / diode)      │   → apt from local repo          │
 │  6 manifest, SHA256SUMS, sign     │                      │   → start → configure → enable   │
 │  7 reproducible tar.gz            │                      │   ✗ → uninstall.sh --rollback    │
 └───────────────────────────────────┘                      └──────────────────────────────────┘
```

## Bundle contents

```text
docker-offline-kit-0.1.0-docker29.4.1-ubuntu-24.04-amd64/
├── install.sh                 # entry point on the target
├── uninstall.sh               # full uninstall / single-run rollback
├── verify.sh                  # SHA256 + GPG verification
├── lib/                       # logging.sh, common.sh, preflight.sh
├── config/
│   ├── defaults.env
│   ├── docker-daemon.json.tmpl
│   ├── containerd-config.toml.tmpl
│   └── targets/ubuntu-24.04.env
├── keys/release-signing-key.asc   # present when the repo has a published key
├── debs/
│   ├── *.deb                  # full dependency closure (~30 packages)
│   ├── Packages, Packages.gz  # local apt repository index
│   └── Release
├── bundle.env                 # machine-readable metadata (parsed by install.sh)
├── manifest.json              # human/CI-readable: versions, sha256 per package, git commit, builder image digest
├── README.txt
├── VERSION, LICENSE
├── SHA256SUMS                 # every file above
└── SHA256SUMS.asc             # when signed
```

The tarball is **reproducible**: entries are sorted, mtimes are pinned to
`SOURCE_DATE_EPOCH` (the commit time), ownership is `0:0`, and gzip omits its timestamp.
Two builds from the same commit that resolve the same package versions give byte-identical
archives.

## Key design decisions

### Resolve against a pristine image, not the build host

`apt-get install --download-only` only downloads what *isn't already installed*. Run on a
developer laptop, it silently skips every library that laptop already has, and the bundle
then fails on a minimal server. The builder therefore:

1. starts a clean `ubuntu:24.04` container,
2. copies `/var/lib/dpkg/status` **before** installing any build tooling,
3. installs `curl`, `gnupg` and `apt-utils` for itself, then
4. resolves with `-o Dir::State::status=<pristine copy>`, so apt sees the untouched base image.

The minimal container image has fewer packages than any real server install, so the
closure is a superset of what a real target needs. A future "minimal target" mode can
compute against an empty status file to include even `Essential: yes` packages.

### apt vs dpkg installer

The spec suggested `dpkg -i` with dependency ordering. The default is instead **apt against
the bundle as a private local repository**:

| | `apt` (default) | `dpkg` |
|---|---|---|
| Installs | only packages the host is missing | every bundled package not present at ≥ version |
| Newer libraries already on host | kept (apt never downgrades without explicit pins) | kept (version check before install) |
| Dependency ordering | apt's solver | one `dpkg -i` call: dpkg unpacks everything, then configures in dependency order |
| Reaches the network? | no: isolated `sources.list`, lists dir and cache in a temp dir; system apt config untouched | no |
| Failure mode | clean solver error before anything changes | can leave half-configured packages (rolled back) |

The local repo is marked `[trusted=yes]` because apt can't check a GPG-signed `Release`
offline without the kit installing a key into the system keyring. Authenticity is
established one step earlier instead: `SHA256SUMS` covers `Packages`, `Release` and every
`.deb`, and is itself GPG-signed.

### Configuration is validated before it lands

Both rendered files are checked by the binaries that will read them (`dockerd --validate`,
`containerd config dump`) while they're still in a temp dir. Only then are the live files
backed up and replaced. Docker is first started with **package defaults** (step 5) so that
"the packages are broken" and "our config is broken" are separate, distinguishable failures.

### Rollback is per run and conservative

Each install run gets `runs/<timestamp>/` holding the package list before the run, the
version list before the run, a backup of every file it replaces (or an `.absent` marker),
and whether the data directories existed. `uninstall.sh --rollback <run>`:

- purges only packages that run **added**, keeping any that something else now depends on,
- restores files to exactly their pre-run content,
- deletes `/var/lib/docker` / `/var/lib/containerd` only if **that run created them**,
- reports packages the run *upgraded*, because it never downgrades.

Full uninstall uses the `original/` backups, taken the first time the kit touched each file.

### Pure bash, no runtime dependencies on the target

The target needs nothing beyond a stock Ubuntu Server: bash, coreutils, dpkg/apt, systemd.
No `jq`, `envsubst`, Python or Ansible. Templating is about 15 lines of bash with strict
"unset variable is an error" semantics.

## Extending to other targets

A target is data, not code: `config/targets/<name>.env` names the OS id/version/codename,
Docker's repo URL, the builder image and the conflicting packages. Debian-family targets
(Ubuntu 22.04, Debian 12/13) need only a new file and CI matrix entries. RPM targets need
a second resolver/installer backend (`dnf download --resolve`, `createrepo_c`,
`dnf --repofrompath`); the step structure, verification, state and rollback stay the same.
