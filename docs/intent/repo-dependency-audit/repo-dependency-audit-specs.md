# EARS Specs: Repo Dependency Audit

> Testable claims for Paid's own JavaScript dependency audit (Yarn audit
> inside `bin/audit`) and for the failure contract shared by the audit
> components. Status markers: `[x]` implemented · `[ ]` active gap
> · `[D]` deferred. Each ID is a grep target across specs, tests, and
> code (`grep -r REPO-DEPENDENCY-AUDIT-001`).

## Failure Policy

- [x] **REPO-DEPENDENCY-AUDIT-001** — When `bin/audit` runs `yarn audit`
  and Yarn reports one or more vulnerability findings that are not covered
  by an unexpired entry in `config/security/yarn-audit-allowlist.yml`, the
  wrapper SHALL exit non-zero and SHALL print the unmatched findings
  (advisory ID, severity, module, vulnerable path, recommendation) so the
  run is not silently green.
  *Tests:* `spec/scripts/audit_spec.rb`, `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/audit`, `bin/yarn-audit-check`.

- [x] **REPO-DEPENDENCY-AUDIT-002** — When `bin/audit` runs `yarn audit`
  and Yarn itself fails to complete (registry error, network error, or any
  other non-zero exit that is not a clean advisory report), the wrapper
  SHALL report the failure as an incomplete scan that is distinct from a
  vulnerability finding, and the phase runner SHALL retry that phase with
  bounded attempts and bounded delays before the run fails. Scanner output
  that cannot be interpreted SHALL fail visibly as an unclassified failure
  instead of being retried. A scanner failure SHALL NOT be reported as
  "All security checks passed."
  *Tests:* `spec/scripts/audit_spec.rb`, `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/audit`, `bin/yarn-audit-check`.

## Allowlist

- [x] **REPO-DEPENDENCY-AUDIT-003** — When `bin/audit` reads
  `config/security/yarn-audit-allowlist.yml`, the wrapper SHALL reject
  entries missing any of `id`, `module`, `reason`, `owner`,
  `expires_on`, or `tracking_issue`; SHALL reject entries whose
  `expires_on` is in the past at run time; SHALL reject entries whose
  `id` is duplicated; and SHALL reject entries whose `id` does not match
  the GitHub advisory ID format (`^GHSA-[0-9a-z-]+$`). A malformed or
  expired allowlist SHALL fail the run before findings are evaluated.
  *Tests:* `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/yarn-audit-check`.

- [x] **REPO-DEPENDENCY-AUDIT-004** — When a Yarn audit finding's GitHub
  advisory ID and affected module match an unexpired allowlist entry, the wrapper SHALL
  report the finding as accepted (advisory ID, severity, module, expiry
  date, owner, tracking issue) in the run output and SHALL NOT fail the
  run for that finding. Accepted findings SHALL be visible in the CI
  summary so they are not silently waived.
  *Tests:* `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/yarn-audit-check`.

- [x] **REPO-DEPENDENCY-AUDIT-005** — `config/security/yarn-audit-allowlist.yml`
  is the only file consulted for Yarn audit exceptions; no blanket
  suppression for transitive or development dependencies is permitted.
  Entries MUST each cover a single advisory ID and MUST each cite a
  tracking issue or PR.
  *Tests:* `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/yarn-audit-check`, `config/security/yarn-audit-allowlist.yml`.

- [x] **REPO-DEPENDENCY-AUDIT-016** — When `bin/bundler-audit` reads
  `config/bundler-audit.yml` and the ignore list is not a list of advisory
  ID strings, the wrapper SHALL report the run as a configuration error
  and SHALL NOT report the audit as passed.
  *Tests:* `spec/scripts/bundler_audit_spec.rb`.
  *Code:* `bin/bundler-audit`.

- [x] **REPO-DEPENDENCY-AUDIT-017** — Every advisory ID in
  `config/bundler-audit.yml` SHALL carry a comment above it that states why
  the finding is not reachable and names the tracking issue that follows the
  resolution, so an exception without a tracked resolution cannot keep the
  run green.
  *Tests:* `spec/scripts/bundler_audit_spec.rb`.
  *Code:* `bin/bundler-audit`, `config/bundler-audit.yml`.

## CI Integration

- [x] **REPO-DEPENDENCY-AUDIT-006** — When the Security workflow runs
  `bin/audit`, the workflow SHALL fail on a non-zero exit from
  `bin/audit` (including a Yarn audit failure or scanner error) exactly
  as it already fails on a non-zero exit from `bin/brakeman` or
  `bin/bundler-audit`.
  *Code:* `.github/workflows/security.yml`.

- [x] **REPO-DEPENDENCY-AUDIT-009** — When the Security workflow's audit
  command fails, the workflow SHALL run the audit command once and SHALL
  NOT repeat the whole suite. A completed finding, a configuration error,
  and an unclassified failure SHALL fail the job on the first attempt; only
  a phase the runner classified as an incomplete scan SHALL be retried, and
  the retry SHALL re-run that phase alone.
  *Tests:* `spec/config/security_workflow_file_spec.rb`, `spec/scripts/audit_spec.rb`.
  *Code:* `.github/workflows/security.yml`, `bin/audit`.

## Output Handling

- [x] **REPO-DEPENDENCY-AUDIT-008** — Regardless of the invoking shell's
  locale (including a runner with no `LANG`/`LC_ALL` set, where Ruby's
  `Encoding.default_external` is `US-ASCII`), the wrapper SHALL correctly
  parse `yarn audit --json` output containing non-ASCII bytes (e.g.
  advisory text with accented author names) without raising an encoding
  error. A locale-dependent crash SHALL NOT be reported as a scanner
  failure that masks the real advisory data.
  *Tests:* `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/yarn-audit-check`.

## Package Manager

- [x] **REPO-DEPENDENCY-AUDIT-007** — Paid SHALL continue to use Yarn
  (`yarn audit`) as its JavaScript package manager and audit tool; this
  segment does not migrate the audit to `npm audit` or any other tool.
  *Code:* `bin/audit`, `package.json`.

## Component Failure Contract

- [x] **REPO-DEPENDENCY-AUDIT-010** — Every audit component invoked by
  `bin/audit` SHALL report its outcome through the same exit-status
  contract: `0` the scan completed with nothing blocking, `1` the scan
  completed with blocking findings, `2` the scan did not complete,
  `3` a deterministic configuration or policy error, and `4` an
  unclassified failure. A component SHALL NOT decide its outcome by
  matching the prose it prints.
  *Tests:* `spec/scripts/audit_spec.rb`, `spec/scripts/secret_scan_spec.rb`,
  `spec/scripts/bundler_audit_spec.rb`, `spec/scripts/yarn_audit_check_spec.rb`.
  *Code:* `bin/audit`, `bin/secret-scan`, `bin/brakeman`,
  `bin/bundler-audit`, `bin/yarn-audit-check`.

- [x] **REPO-DEPENDENCY-AUDIT-011** — When a phase of `bin/audit` reports
  a completed finding or a configuration error, the runner SHALL stop
  immediately, SHALL NOT run the later phases, SHALL NOT retry the phase,
  and SHALL exit with the phase's failing status so the run stays red with
  its diagnostics intact.
  *Tests:* `spec/scripts/audit_spec.rb`.
  *Code:* `bin/audit`.

- [x] **REPO-DEPENDENCY-AUDIT-012** — When a phase of `bin/audit` reports
  that its scan did not complete, the runner SHALL retry that phase alone
  with a bounded number of attempts, a growing delay between attempts, and
  a bounded total run time; the phases that already completed SHALL NOT be
  repeated. The run-time bound SHALL be enforced while a scanner runs: a
  scanner that reaches the deadline SHALL be terminated with its process
  group, and the run SHALL fail as an incomplete scan without repeating
  that phase. When the bounds are exhausted the runner SHALL exit non-zero
  and SHALL NOT report success.
  *Tests:* `spec/scripts/audit_spec.rb`.
  *Code:* `bin/audit`.

- [x] **REPO-DEPENDENCY-AUDIT-013** — When a phase of `bin/audit` fails
  with a status the failure contract does not classify, the runner SHALL
  fail visibly without retrying the phase and SHALL NOT report the run as
  passed.
  *Tests:* `spec/scripts/audit_spec.rb`.
  *Code:* `bin/audit`.

- [x] **REPO-DEPENDENCY-AUDIT-014** — When `bin/audit` reuses the result
  of a phase that already completed, the reuse SHALL be bound to the same
  execution and to unchanged relevant inputs: the runner SHALL compare a
  working-tree fingerprint before and after each phase and before reporting
  overall success, including passing phases, and SHALL NOT reuse a result
  when the inputs changed. The runner SHALL NOT carry a security result
  across runs, so a later invocation re-runs every phase.
  *Tests:* `spec/scripts/audit_spec.rb`.
  *Code:* `bin/audit`.

- [x] **REPO-DEPENDENCY-AUDIT-015** — When `bin/audit` is cancelled with
  `SIGINT` or `SIGTERM`, the runner SHALL forward the signal to the
  running scanner, SHALL exit with the conventional signal status, and
  SHALL NOT report the audit as passed.
  *Tests:* `spec/scripts/audit_spec.rb`.
  *Code:* `bin/audit`.
