# Security Policy

## Supported Versions

| Version | Supported |
|---|---|
| `2.x` (`master`) | ✅ Supported |
| `1.x` | ❌ End of life (upgrade to `2.x`) |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities, credential handling flaws, or privilege-escalation bugs.

Instead, report vulnerabilities privately via:
- **GitHub Security Advisories**: Open a private vulnerability report under the repository's **Security -> Advisories** tab.
- **Maintainer Email**: Contact the primary maintainer (`zhuxt2015`, see GitHub commit/profile contact) with reproduction details, affected scripts, and impact.

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.

## Operational Security Best Practices

- **Keep secrets out of Git**: Set `STARROCKS_CONFIG_DIR` to a private directory outside the repository with `chmod 700` permissions (and `0600` on `hosts.properties` / `config.properties`).
- **Prefer existing SSH keys**: Set `reuse_existing_ssh=true` in `config.properties` to reuse pre-provisioned SSH key pairs and sudo rules instead of storing passwords in `hosts.properties`.
- **Verify packages**: Pin `STARROCKS_DOWNGRADE_PACKAGE_SHA256` when performing offline/controlled downgrades, and avoid executing unverified tarballs.
- **Keep AuditLoader credentials strong**: Always replace placeholder passwords (`CHANGE_ME_STRONG_PASSWORD`) and restrict MySQL/HTTP endpoints to trusted networks.
