---
parent: PAID
prefix: REPO-SECRET-SCAN
---

# Low-Level Design: Repo Secret Scan

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers secret-content scanning in Paid's own repository workflow.

## Purpose

Paid's own repository workflow must block newly introduced credentials before
they reach history or merge. The repository already enforces artifact, lint,
and dependency-audit checks, but without a content scanner a developer can
still commit a token-shaped string into tracked files.

## Shared Scanner Contract

Repository secret scanning uses a single pinned Gitleaks CLI installation path
and a shared wrapper script. Local hooks and CI call that wrapper instead of
duplicating Gitleaks command lines in multiple places. This keeps the scanner
version, invocation flags, and failure messaging aligned across environments.

The wrapper exposes two mechanical scan modes:

- staged changes for the host pre-commit hook, so commits fail before the
  secret lands in local history
- repository contents for the security audit path, so every PR and `main`
  push re-runs the scan in CI

## Verified Upstream Imports in the Host Hook

The host's staged-file limit distinguishes authored changes from unchanged
accepted-main imports without weakening the content scan. For an oversized
index with one incoming parent, bounded read-only GitHub CLI queries verify this
GitHub.com repository's canonical default branch or its ancestry. Response fields
cannot redirect verification to another host. Local tracking refs are insufficient.
Indexed content and mode are compared with that verified parent; deletions,
authored resolutions and new paths retain their normal count. Provider failure
or changed merge evidence falls back to the ordinary count. Staged paths are
refreshed after provider I/O, and the entire index still reaches secret scanning
before lint. No hook, limit, publication authority or staged work is changed.

## Failure Classification

The wrapper reports its outcome through the audit failure contract shared by
every audit component: `0` the scan completed with no secrets, `1` the scan
completed and found secrets, `2` the scan did not complete, `3` the scanner
or its configuration is unavailable, and `4` the scanner failed in a way the
contract does not classify.

The classification comes from structural evidence, not from the scanner's
prose. Gitleaks writes a JSON report for every scan it starts:

- a report with findings is a completed scan with findings
- an empty report with a non-zero scanner status is a scan that did not
  complete
- a missing or unreadable report is an unclassified failure
- a scanner binary that cannot be installed or executed is a configuration
  error

The report is requested with `--redact`, and only the rule, file, and line of
each finding are printed, so a detected credential never reaches the build
log. The report file and the scanned copy of the repository live in a
temporary directory that is removed when the scan ends.

## Provisioning

The repository bootstrap path installs the pinned scanner version ahead of
time, but the shared wrapper remains self-sufficient and can install the
scanner when it is missing. The installation target stays under the repo's
ignored temp/tooling area so the binary never becomes a tracked artifact.

The installer owns its temporary download directory for the lifetime of a
subshell. Its exit trap removes that directory on success or failure while
preserving the installed binary and the original failure status.
