## Linked Issue
<!--
Required by Danger.js: a closing/reference keyword followed by the issue, on its own line.
Accepted: Closes|Fixes|Resolves|Refs|Part of + #123, owner/repo#123, or a full issue URL.
A bare #123 or a PR number in the title does not count. Text in HTML comments is ignored.
-->
Closes #

## What changed

<!-- One or two sentences. Name the behavior, not the files. -->

## Why

<!-- The gap, bug, or AI engineering item this closes. -->

## Verification Checklist
- [ ] `v fmt -verify` passes on changed `.v` files
- [ ] `v run scripts/audit_public_docs.vsh --summary` reports `missing_public_docs=0`
- [ ] `v run scripts/check_ci_coverage.vsh` and `v run scripts/check_provider_catalog.vsh` pass
- [ ] Scoped / sequential package tests (`./bin/test`) pass locally with offline fixtures
- [ ] `v check-md -hide-warnings` passes on modified Markdown files
- [ ] `node --test .github/danger/dangerfile.test.mjs` passes
