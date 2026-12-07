# Security policy

KATANA runs with `sudo` on printer hosts, installs services, nginx sites and
polkit rules, and downloads software. Security reports are taken seriously.

## Supported versions

Only the current `main` branch receives fixes.

## Reporting a vulnerability

Please **do not** open a public issue for a vulnerability. Contact the
maintainer privately through the contact details at
[https://3d-windt.de](https://3d-windt.de) and include:

- the affected file or command and the commit you tested,
- steps to reproduce, and what an attacker gains,
- whether the issue is already public.

You will receive an acknowledgement, and a fix or an assessment will be
coordinated with you before details are published.

## In scope

- Download and verification of artifacts (checksums, archive extraction,
  mirror handling).
- Privilege boundaries: `sudo` use, generated systemd units and polkit rules,
  the update service.
- File handling that could overwrite or remove data outside KATANA's own
  files, including symlink and path traversal issues.
- Consent bypass: a destructive step running without the required confirmation
  or `KATANA_ALLOW_DESTRUCTIVE` class.

## Known boundaries

These are documented design limits, not vulnerabilities:

- On hosts where the KATANA user has passwordless `sudo` (the Raspberry Pi OS
  default), an update run started through the update service can reach root.
  See [Security boundary](docs/UPDATE_SERVICE.md#security-boundary).
- `config-check` is a structural check of configuration files, not an
  authentication or security audit of Moonraker or Klipper.
- Third-party components installed by KATANA (Klipper, Moonraker, web
  interfaces, extensions) have their own maintainers. Report issues in those
  components to their projects.
