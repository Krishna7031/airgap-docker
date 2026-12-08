# Security model

This document states what docker-offline-kit protects against, what it does not, and
which parts of the trust chain are your responsibility. Report vulnerabilities as described
in [SECURITY.md](../SECURITY.md).

## Assets and trust chain

```text
Docker's apt signing key ─┐                         ┌─ out-of-band fingerprint (README on GitHub,
 (fingerprint pinned in   │                         │   printed handover sheet, phone call)
  config/defaults.env)    ▼                         ▼
download.docker.com ──▶ build-bundle.sh ──▶ SHA256SUMS ──▶ GPG signature ──▶ verify.sh ──▶ install.sh
Ubuntu archive ───────▶ (clean container)   (every file)   (release key)     (target)
 (apt's built-in keys)
```

1. **Upstream packages.** Docker's repository is used only after its key's fingerprint
   (`9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88`) matches the pinned value. apt then
   verifies `InRelease` signatures and per-package hashes for both Docker's and Ubuntu's
   repositories, exactly as on a connected host.
2. **Bundle integrity.** `SHA256SUMS` lists every file in the bundle: debs, the apt index,
   scripts, templates, metadata. `verify.sh` also fails if any file exists that is *not*
   listed, which closes the classic "drop an extra .deb in the folder" gap in `sha256sum -c`.
3. **Bundle authenticity.** When signed, a detached GPG signature covers `SHA256SUMS`
   (inside the bundle) and the tarball itself (alongside it). Verification uses a
   throwaway keyring, so nothing in root's keyring influences the result, and it checks the
   signer against a **pinned fingerprint**.
4. **Provenance.** Releases built by `release.yml` carry a GitHub build-provenance
   attestation (Sigstore) that binds the tarball's digest to the workflow, commit and
   repository: `gh attestation verify <tarball> --repo Krishna7031/docker-offline-kit`.
   Run this on the connected side.

## Threat model

| Threat | Protected? | How / notes |
|---|---|---|
| Corruption in transfer (bad USB, truncated copy) | ✅ | SHA256 of tarball and of every file |
| Accidental edit of the bundle | ✅ | SHA256SUMS mismatch → exit 4, nothing changed |
| File injected into the bundle (extra `.deb`) | ✅ | unlisted files rejected |
| Malicious replacement of the whole bundle, **with** a pinned out-of-band fingerprint | ✅ | attacker can't produce a valid signature from the release key |
| Malicious replacement of the whole bundle, **without** a pinned fingerprint | ❌ | the attacker replaces the key and signature too. `verify.sh` warns loudly; use `--require-signature --fingerprint` |
| Tampered package on Docker's/Ubuntu's mirror path | ✅ | apt signature + hash verification at build time; pinned Docker key |
| Compromised upstream (Docker or Ubuntu signing infrastructure) | ❌ | out of scope; the kit faithfully bundles what upstream signs |
| Compromised build host / CI runner | ⚠️ partial | provenance attestation records *where* it was built, not that the host was clean. Mitigations: ephemeral GitHub runners, protected `release` environment, reproducible archives that third parties can rebuild and compare |
| Theft/misuse of the signing key | ⚠️ | see key management below; rotation procedure documented |
| Downgrade to an old, vulnerable Docker | ✅ partial | installer refuses package downgrades; an attacker with a *validly signed* old bundle can still offer it, so check the version in `manifest.json` against your policy |
| Privilege: `docker` group = root | ❌ | inherent to Docker; the kit adds no users to the group |
| Freshness (missing CVE fixes) | ❌ | an offline bundle is a snapshot. Rebuild and re-transfer on a schedule (the weekly CI build makes this easy to see) |
| Secrets in logs/state | ✅ | the kit handles no secrets on the target; state dir is `0700` |

### What `install.sh` does not do

- It doesn't change firewall policy beyond what Docker itself does (Docker manages its
  own iptables/nftables chains; review against your host firewall policy).
- It doesn't configure rootless mode, user namespaces, AppArmor/SELinux profiles beyond
  package defaults, TLS for the Docker socket, or authorization plugins.
- It doesn't send any network traffic. It touches only the local apt index built in a
  temp dir, `/etc/docker`, `/etc/containerd`, systemd units and its own state/log dirs.

## Verifying a bundle out of band

1. On the **connected** side, get the fingerprint from at least one channel the bundle
   didn't travel through: the README on github.com, the GitHub release notes, or your
   organisation's internal publication. For high assurance, compare two channels.
2. Verify there (`verify.sh --tarball ... --fingerprint <FPR> --require-signature`; optionally
   `gh attestation verify`). Record the tarball SHA256 on the transfer paperwork.
3. On the **air-gapped** side, check the same SHA256 (`sha256sum -c`), then run
   `install.sh --require-signature --fingerprint <FPR>` so verification is enforced again
   at install time.

The `keys/release-signing-key.asc` inside the bundle is a convenience for step 3. It is
**not** a trust anchor on its own.

## Signing key management

**Recommended setup:** an offline primary key that only certifies, with a separate
**signing subkey** that CI uses. Losing the CI secret then means revoking a subkey, not the
identity.

```bash
# On an offline, trusted machine
gpg --quick-gen-key "docker-offline-kit releases <you@example.com>" ed25519 cert 3y
FPR=$(gpg --with-colons --list-keys you@example.com | awk -F: '$1=="fpr"{print $10; exit}')
gpg --quick-add-key "$FPR" ed25519 sign 1y

# Public key + fingerprint into the repo (the published trust anchor)
gpg --armor --export "$FPR" > keys/release-signing-key.asc
sed -i "s/^DOK_SIGNING_KEY_FINGERPRINT=.*/DOK_SIGNING_KEY_FINGERPRINT=$FPR/" config/defaults.env
# ...and put the fingerprint in README.md "Verifying the bundle".

# Secret SUBKEY only (the '!' selects just that subkey) for the CI secret
SUB=$(gpg --with-colons --list-keys "$FPR" | awk -F: '$1=="fpr"{n++} n==2{print $10; exit}')
gpg --armor --export-secret-subkeys "${SUB}!" > ci-subkey.asc
# Add as repo secrets DOK_GPG_PRIVATE_KEY (file contents) and DOK_GPG_PASSPHRASE; then shred ci-subkey.asc
```

`verify.sh` accepts a signature when **either** the signing subkey's or the primary key's
fingerprint matches the pin, so pin the **primary** fingerprint. Subkeys can then rotate
without users changing anything. `release.yml` compares the first fingerprint of the
imported secret key with the pin; with a subkey-only export that is the primary
fingerprint, so the check passes.

**Controls in GitHub:**
- Secrets are scoped to a protected **`release` environment** with required reviewers, so
  a tag push alone can't publish.
- Protect `v*` tags (tag protection rules) and `main` (required reviews, required `test` status).
- Pin third-party actions to commit SHAs (Dependabot updates them).

**Rotation and revocation:**
1. Add a new signing subkey (or new key), update `keys/` and `DOK_SIGNING_KEY_FINGERPRINT`
   if the primary changes, and announce it in release notes and the README, ideally signed
   by the old key.
2. If compromised: revoke the subkey (`gpg --edit-key`, `revkey`), publish the updated
   public key, rotate the CI secret, mark affected releases in the release notes, and file
   an advisory ([SECURITY.md](../SECURITY.md)).
3. Keep the primary key's revocation certificate offline and separate from the key.
