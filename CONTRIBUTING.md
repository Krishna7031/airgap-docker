# Contributing

Thanks for helping make offline Docker installs boring. This project's value is that
people in high-assurance environments can trust it, so changes favour **correctness,
reviewability and conservative defaults** over features.

## Ground rules

- Open an issue before large changes (new targets, new config knobs, behaviour changes),
  so scope can be agreed before you write code.
- Every behaviour change comes with tests and docs in the same PR.
- Every commit is signed off ([DCO](#developer-certificate-of-origin-dco)).
- Security issues go through [SECURITY.md](SECURITY.md), not public issues.

## Development setup

```bash
git clone https://github.com/Krishna7031/docker-offline-kit.git
cd docker-offline-kit
make help          # list targets
make test-docker   # lint + unit tests in the CI container (needs only docker)
```

Or with local tools (`shellcheck` ≥ 0.9, `shfmt` ≥ 3.7, `bats-core` ≥ 1.5, `jq`, `gpg`):

```bash
make test          # shellcheck + shfmt -d + bats
make fmt           # apply shfmt formatting
```

End-to-end, which needs network access and docker:

```bash
make bundle                  # build a real bundle into dist/
make verify                  # verify it
make integration             # install it in a --network none container (apt and dpkg modes)
```

Full service-level testing (systemd, daemon start, rollback) needs a VM. A throwaway
Ubuntu 24.04 VM with networking disabled is the best way to check `install.sh` changes:

```bash
# e.g. with multipass, LXD VMs, or your hypervisor of choice
scp dist/*.tar.gz vm: && ssh vm 'tar xzf *.tar.gz && cd docker-offline-kit-*/ && sudo ./install.sh'
```

## Coding standards

**Shell**
- Bash ≥ 4.4 (Ubuntu 24.04 ships 5.2). POSIX `sh` was considered and rejected: arrays,
  `[[ ]]`, `mapfile` and `local` make the safety-critical parts (argument handling,
  rollback lists) much less error-prone. Document any new bash-only feature you rely on.
- Every script starts with `set -Eeuo pipefail`, sources `lib/logging.sh` and `lib/common.sh`,
  installs `trap dok_on_err ERR` in `main`, and ends with
  `if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi` so tests can source it.
- `shellcheck -x` clean with no blanket disables; scope each `# shellcheck disable=` to one line with a reason.
- `shfmt`-formatted. Settings come from `.editorconfig`: tabs, no switch-case indent.
- Always `"${braced}"` and quoted variables.
- Log through `log_debug/info/warn/error`; never bare `echo` to the user (stdout is
  reserved for machine-readable output). Fatal errors use `die "<message>" "${EXIT_*}"`.
- Anything that changes the system goes through `dok_run` so `--dry-run` covers it, or is
  explicitly guarded by `DOK_DRY_RUN`.
- **Target-side code may only use what a stock Ubuntu Server has**: bash, coreutils,
  dpkg/apt, systemd, util-linux, awk, sed, grep, find, tar, gzip. No `jq`, Python or
  `envsubst`. GNU-specific flags are fine on the target (all targets are GNU) but must be
  noted in a comment; the build host may need GNU `tar` (documented).
- Every script has `--help`, and the exit-code table in `docs/USAGE.md` is the contract.
  Add new codes there first.

**Config**
- New knobs are `DOK_*`, get a commented default in `config/defaults.env`, a row in
  `docs/CONFIGURATION.md` explaining *why*, validation in `compute_render_vars` (or
  equivalent), and a bats test.
- Never change a default silently: note it under **Changed** in `CHANGELOG.md`.

**Commits and PRs**
- Conventional, imperative subjects: `install: refuse downgrades with a clear message`.
- Keep PRs focused. CI (`test.yml`) must be green.

## Tests

| Layer | Where | Runs in |
|---|---|---|
| Lint | `shellcheck`, `shfmt -d` via `tests/run-tests.sh --lint-only` | every PR |
| Unit | `tests/bats/*.bats` (no root, no network, no systemd; system calls are PATH mocks) | every PR |
| Offline install | `tests/integration/offline-resolve.sh` (real bundle, `--network none`) | weekly + release |
| Service-level | VM (manual today; automated VM tests are a Phase 2 item) | before release |

Unit-test helpers live in `tests/bats/test_helper.bash` (`mock`, `make_fake_bundle`,
`write_os_release`, `gen_test_key`, …). Preflight paths are overridable
(`DOK_OS_RELEASE_FILE`, `DOK_SYSTEMD_RUN_DIR`, `DOK_EUID`) for exactly this purpose.

## Adding a new distro or version

Debian-family targets (Ubuntu 22.04, Debian 12/13) are mostly data:

1. **Target file.** Copy `config/targets/ubuntu-24.04.env` to `config/targets/<id>-<version>.env`
   and set `DOK_OS_ID`, `DOK_OS_VERSION_ID`, `DOK_OS_CODENAME`, `DOK_DOCKER_APT_URL`
   (`.../linux/debian` for Debian), `DOK_BUILDER_IMAGE` and `DOK_CONFLICTING_PACKAGES`
   (check Docker's install page for that OS).
2. **Build it:** `./scripts/build-bundle.sh --target debian-12`.
3. **Offline test:** `tests/integration/offline-resolve.sh dist/<bundle>.tar.gz debian:12`.
4. **Unit tests:** add preflight cases for the new `os-release`.
5. **CI:** turn the single job in `build-bundle.yml` / `release.yml` into a matrix over targets.
6. **Docs:** compatibility matrix in `README.md`, `CHANGELOG.md`.
7. **VM test** of a real install and uninstall; mention it in the PR.

New Docker major version: change `DOK_DOCKER_VERSION` in `config/defaults.env`, read the
upstream release notes for daemon.json changes, run the full test ladder, and update
README tables and the changelog.

Non-Debian targets (RHEL family) need a resolver/installer backend; please open a design
issue first.

## Developer Certificate of Origin (DCO)

All commits must be signed off, certifying the [DCO 1.1](https://developercertificate.org/):
you wrote the change or have the right to submit it under this project's license.

```bash
git commit -s -m "install: explain cgroup driver mismatch"
# adds: Signed-off-by: Your Name <you@example.com>
```

Forgot? `git commit --amend -s` for the last commit, or
`git rebase --signoff main` for a branch. PRs with unsigned commits can't be merged.

## Releasing (maintainers)

1. Update `CHANGELOG.md` (move items from *Unreleased*), bump `VERSION`.
2. Merge to `main`, then `git tag -s vX.Y.Z && git push origin vX.Y.Z`.
3. Approve the `release` environment deployment; `release.yml` builds, signs, verifies,
   runs the offline install test, attests and publishes.
4. Check the release page shows the expected fingerprint.
