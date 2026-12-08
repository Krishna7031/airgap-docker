# Release signing key

This directory holds the **public** half of the release signing key as
`release-signing-key.asc`. It is the trust anchor for every signed bundle:

- `build-bundle.sh` copies it into each bundle (`keys/release-signing-key.asc`).
- `verify.sh` uses it by default to check `SHA256SUMS.asc` and `<bundle>.tar.gz.asc`.
- `release.yml` refuses to publish unless this file, the `DOK_SIGNING_KEY_FINGERPRINT`
  value in `config/defaults.env` and the CI secret key all have the same fingerprint.

> A key file that travels inside the bundle proves nothing on its own: an attacker
> who can replace the bundle can replace the key too. Trust comes from comparing
> the fingerprint against a copy obtained **out of band** (this repository's README
> on GitHub, a printed handover sheet, a phone call). See
> [docs/SECURITY-MODEL.md](../docs/SECURITY-MODEL.md).

No key is committed yet. To create one, follow
[docs/SECURITY-MODEL.md#signing-key-management](../docs/SECURITY-MODEL.md#signing-key-management).

**Never commit private key material here.** `.gitignore` blocks the common file names,
but review every change to this directory.
