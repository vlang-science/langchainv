# Maintainers & Maintenance Model

This document defines the ownership, triage/review SLA, release cadence, and CI cost model for
`vlang-science/langchainv`.

## Ownership & Governance

- **Organization:** [Vlang Science](https://github.com/vlang-science)
- **Primary Module:** `langchainv` (Composable LLM & AI Engineering Framework for V)
- **Original Author & Maintainer:** `@ulises-jeremias`
- **Maintainer Team:** `@vlang-science/maintainers`

## Triage & Review SLA

| Activity | Target SLA | Notes |
|---|---|---|
| Security, prompt-injection, or SSRF/path-traversal reports | 72 hours initial acknowledgment | Private advisory workflow (`SECURITY.md`) |
| Bug reports & regression issues | 5 business days | Must include minimal offline V reproduction |
| Pull request first review | 7 business days | PRs must link a discussed issue (`Closes`/`Refs #n`) |
| Dependabot / V toolchain bumps | 14 days | Verified against sequential `bin/test` and CI matrix |

## Release Cadence

- **Versioning:** Independent Semantic Versioning (`v0.2.0`, `v0.3.0`, ...).
- **Decoupling:** `langchainv` keeps `dependencies: []` in `v.mod` so core packages build
  without external libraries or live API keys.
- **Cadence:** Minor/patch releases on demand when scoped AI engineering milestones land and
  pass all CI, DangerJS, doc-audit, formatting, and example checks.

## CI Runner & Cost Model

- **Runners:** Standard GitHub-hosted `ubuntu-latest` / `ubuntu-24.04` runners only. No paid
  LLM API calls in CI.
- **Test Execution:** Sequential single-package `v -no-parallel -cc gcc test` via `bin/test`
  locally (under `systemd-run` 2 GiB cap) and bounded matrix groups in GitHub Actions
  (`scripts/check_ci_coverage.vsh`).
- **Gates:**
  - `Danger PR checks`: linked issue policy + fork-safe PR hygiene (`dangerfile.test.mjs`).
  - `V Lint Gate`: `scripts/audit_public_docs.vsh --summary` (`missing_public_docs=0`),
    `v fmt -verify`, `v check-md -hide-warnings`, `bash -n bin/test`.
  - `CI Gate`: package test matrix, `scripts/check_ci_coverage.vsh`, and standalone offline
    examples.
