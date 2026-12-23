# Security Policy

## Supported versions

The project is pre-release. The repository signing keys and the distribution tooling are used
from `main`; there are no backported branches yet. Once a versioned line ships this table gets
filled in.

## Reporting a vulnerability

**Do not open a public issue.** Report it privately, either on GitHub (the Security tab, then
[Report a vulnerability](https://github.com/SovereignTechnology/nutflix-dist/security/advisories/new))
or by email to <git@sovtech.pro>, with:

- a description of the issue and its impact
- steps to reproduce, or a proof of concept
- affected commit or version
- any suggested remediation

You should get an acknowledgement within 7 days. Please allow a reasonable window for a fix before disclosing
publicly. Reporters are credited in the release notes unless they ask not to be.

## Scope

In scope: the repository builders and signers (`repo/build-apt`, `repo/build-rpm`, `repo/sign-hook`,
`repo/signers/*`, `repo/make-bundle`, `repo/lib/repotool.py`, `edge/sign-edge.sh` and the key pins under
`keys/`); the puller/verifier (`alpha/pkg-pull`, its systemd units and config example); the release
driver and channel scripts (`distribute.sh`, `channels/*.sh`); the test helpers in `tests/`.

A signing-key or trust-pin issue is the most severe class here: report it privately and mark the subject
`nutflix-dist key`.

Out of scope: the apt/dnf/Homebrew/AUR/Nix/snap/Flathub/GHCR registries and mirrors themselves, the
hosting infrastructure, and issues that require an already-compromised machine or physical access.

## CI

`.github/workflows/security.yml` runs shellcheck + `bash -n`, Python byte-compilation, gitleaks,
CodeQL (python) and zizmor on every push and pull request. `tests/run.sh` (real apt/dnf/pkg-pull package
install against throwaway keys) stays a Kata guest run.
