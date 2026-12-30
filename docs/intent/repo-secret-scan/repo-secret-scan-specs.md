# EARS Specs: Repo Secret Scan

> Testable claims for Paid's own repository secret-content scan. Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r REPO-SECRET-SCAN-001`).

## Local Commit Guard

- [x] **REPO-SECRET-SCAN-001** — When a developer runs the host pre-commit
  hook with staged changes, the hook SHALL run the shared secret-scan wrapper
  in staged mode before linting and SHALL block the commit when the scan
  reports a finding.
  *Tests:* `spec/scripts/pre_commit_hook_spec.rb`,
  `spec/scripts/secret_scan_spec.rb`.
  *Code:* `.githooks/pre-commit`, `bin/secret-scan`.

- [x] **REPO-SECRET-SCAN-005** — When the host hook stages more paths than its
  existing limit during a merge, it SHALL exclude only nondeleted paths whose
  indexed content and mode equal one incoming parent verified against the
  GitHub.com's canonical default branch or provider-confirmed ancestry. Local
  tracking refs SHALL NOT supply that authority. Missing, ambiguous, changed,
  malformed, stalled or unavailable evidence SHALL retain the ordinary count.
  The hook SHALL refresh staged paths after provider I/O, count authored conflict
  resolutions and mode changes, and keep secret scanning of the full index
  before linting. It SHALL NOT raise the limit, skip hooks or alter staged work.
  *Tests:* `spec/scripts/pre_commit_merge_guard_spec.rb`,
  `spec/scripts/pre_commit_hook_spec.rb`.
  *Code:* `.githooks/pre-commit`, `bin/staged-file-count`.

## CI Audit Guard

- [x] **REPO-SECRET-SCAN-002** — When the repository runs its security audit
  path locally or in CI, the shared secret-scan wrapper SHALL scan repository
  contents with the pinned Gitleaks CLI so PR and branch audits evaluate the
  same rule set.
  *Tests:* `spec/scripts/secret_scan_spec.rb`.
  *Code:* `bin/secret-scan`, `bin/audit`.

## Bootstrap Provisioning

- [x] **REPO-SECRET-SCAN-003** — When a developer runs `bin/setup`, the setup
  script SHALL install the pinned Gitleaks CLI into the repository's ignored
  tooling area before the hook is likely to need it. The installer SHALL remove
  its temporary download directory on success and failure, preserve failure exit
  statuses, and reuse an already installed matching version.
  *Tests:* `spec/lib/setup_script_spec.rb`, `spec/scripts/install_gitleaks_spec.rb`.
  *Code:* `bin/setup`, `bin/install-gitleaks`.

## Failure Classification

- [x] **REPO-SECRET-SCAN-004** — When the shared secret-scan wrapper runs
  the pinned Gitleaks CLI, the wrapper SHALL report its outcome through the
  audit failure contract: a completed scan with findings SHALL exit with the
  findings status, a scan that did not complete SHALL exit with the
  incomplete-scan status, an unavailable scanner SHALL exit with the
  configuration status, and any other failure SHALL exit with the
  unclassified status. The wrapper SHALL NOT infer the outcome from the
  scanner's prose, and SHALL NOT print a detected credential.
  *Tests:* `spec/scripts/secret_scan_spec.rb`.
  *Code:* `bin/secret-scan`.
