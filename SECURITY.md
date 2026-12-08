# Security Policy

docker-offline-kit is used to move software into isolated, often high-assurance
environments, so security reports are taken seriously and handled privately.

## Supported versions

| Version | Supported |
|---|---|
| Latest minor release (0.1.x) | ✅ |
| Older releases | ❌ (please upgrade) |

The **bundled Docker components** are maintained upstream by Docker, Inc. Vulnerabilities
in Docker Engine, containerd, runc, Buildx or Compose themselves should be reported to
Docker, Inc. through their own security disclosure process (security@docker.com). Rebuild your
bundle once a fixed upstream version is out.

## Reporting a vulnerability

**Do not open a public issue.** Use GitHub's private reporting:
**[Report a vulnerability](https://github.com/Krishna7031/docker-offline-kit/security/advisories/new)**
(Security tab → *Report a vulnerability*).

Please include:
- affected version / commit and script,
- a description and the impact you believe it has,
- steps or a proof of concept to reproduce,
- whether you'd like to be credited.

In scope, for example: verification bypasses (accepting a tampered or unlisted file, signature
or fingerprint confusion), installer actions outside what's documented, unsafe handling of
paths or config input (injection through `--config`, templates or state files), rollback
deleting data it didn't create, secrets exposure in CI, and supply-chain weaknesses in
the build or release workflows.

## What to expect

| Step | Target time |
|---|---|
| Acknowledgement | within 3 business days |
| Initial assessment and severity | within 10 business days |
| Fix or mitigation for high/critical issues | as fast as practical, normally within 30 days |
| Public advisory (GitHub Security Advisory, CVE when appropriate) | when a fix is released, coordinated with you |

This is a volunteer-maintained project; these are good-faith targets, not an SLA.

## Safe harbour

Good-faith research that follows this policy, avoids privacy violations and service
disruption, and gives reasonable time for a fix will not be pursued or reported by the
maintainers.

## Verifying releases

See [docs/SECURITY-MODEL.md](docs/SECURITY-MODEL.md) for how to verify a bundle out of
band, the threat model, and signing-key management, including what happens if the key is
compromised.
