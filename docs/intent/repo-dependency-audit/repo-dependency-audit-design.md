---
parent: PAID
prefix: REPO-DEPENDENCY-AUDIT
---

# Low-Level Design: Repo Dependency Audit

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers JavaScript dependency auditing in Paid's own repository
> workflow, specifically the Yarn audit invocation that ships with
> `bin/audit` and runs in CI.

## Purpose

Paid's own repository must catch published npm advisories that are reachable
from the application's dependency tree. The repository already gates on
secret-content scans (`bin/secret-scan`), static Rails analysis
(`bin/brakeman`), and Bundler audit (`bin/bundler-audit`). The JavaScript
side of that gate was a `yarn audit || echo ...` invocation that swallowed
both vulnerability findings and scanner failures, so CI exited cleanly even
when Yarn audit reported dozens of advisories (run 37539231274 on
2026-10-06 is the cited evidence: 22 reported occurrences while CI was
"green").

This segment brings the JavaScript audit into the same shape as the rest of
`bin/audit`: real findings fail the run, scanner errors are reported as
distinct from findings, and the only way to keep a known finding green is a
specific, reviewed exception.

## Severity: `bin/audit` Failure Policy

`bin/audit` is the single mechanical suite for sensitive findings during local
runs and CI. It invokes four audit components:

- `bin/secret-scan --repo` — secret-content scanner (gitleaks)
- `bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error` — Rails
  static analysis
- `bin/bundler-audit` — Ruby gem advisory database
- `bin/yarn-audit-check` — npm advisory database (the focus of this segment)

Each component returns a non-zero exit code when it finds an unsuppressed
issue, which fails `bin/audit` and the surrounding CI job. Yarn audit
previously did not: the legacy `yarn audit || echo ...` ignored the exit
code, so an empty advisory report and a registry outage both resulted in
"All security checks passed."

The policy is symmetric:

- **Scanner failure (registry, network, parse).** The scanner did not
  complete its job. Report the failure separately from findings, do not
  count it as "passed," and fail the run. A scanner failure that we mask
  with a "passed" badge lets a real outage silently disable the audit.
- **Vulnerability findings without an exception.** Report each finding
  (advisory ID, severity, module, vulnerable path, recommendation), then
  exit non-zero. A green badge that hides open advisories is a misleading
  security control.
- **Findings covered by an exception.** Report the finding, list the
  exception that covers it, and exit zero. Exceptions are scoped to one
  advisory ID, require a rationale, owner, and expiry, and are checked for
  expiry and shape on every run.

## Component Failure Contract

A non-zero exit code alone cannot tell a completed finding apart from a
temporary outage, so every audit component reports the same contract. The
contract is expressed in the component's exit status, never in the prose it
prints: no component decides "clean" or "retry" by matching sentences.

| Exit status | Meaning | Retryable |
| --- | --- | --- |
| `0` | The scan completed and found nothing blocking. | n/a |
| `1` | The scan completed and found blocking findings. | no |
| `2` | The scan did not complete (transient infrastructure failure). | yes |
| `3` | A deterministic configuration or policy error (missing tool, malformed or expired allowlist, unusable scan configuration). | no |
| `4` | The component failed in a way the contract does not classify. | no |

`bin/audit` exits with the status of the phase that stopped the run, so a
caller can tell a finding (`1`) from a transient outage (`2`), a policy
error (`3`), and an unclassified failure (`4`) without reading the log.

Each component classifies its own outcome from structural evidence, never
from scanner prose:

- **Secret scan.** Gitleaks writes a JSON report next to the scan. A report
  with findings is a completed scan with findings (`1`); an empty report
  with a non-zero scanner status is a scan that did not complete (`2`); a
  missing or unreadable report is an unclassified failure (`4`); a missing
  scanner binary is a configuration error (`3`). The report is written with
  `--redact`, and only the rule, file, and line of each finding are printed,
  so redacted secrets never reach the log.
- **Brakeman.** Brakeman's own exit statuses are the classification:
  warnings or analysis errors are findings (`1`); a missing application, an
  outdated Brakeman, missing checks, and ignore-file policy failures are
  configuration errors (`3`); anything else is unclassified (`4`).
- **Bundler audit.** The audit report is written to a file, so a completed
  scan is distinguishable from a scan that never produced a report. A
  completed report with vulnerable gems is a finding (`1`); a missing
  report — for example an advisory database that could not be fetched — is
  an incomplete scan (`2`); a missing `Gemfile.lock` or an unusable
  ignore-file configuration is a configuration error (`3`).
- **Yarn audit.** A completed advisory report is a finding (`1`) or a pass
  (`0`); an explicit scanner error event and a non-zero exit without an
  advisory report are incomplete scans (`2`); a malformed or expired
  allowlist and a scanner that cannot be started are configuration errors
  (`3`); output that cannot be interpreted is an unclassified failure
  (`4`).

## Phase Runner and Retry Policy

`bin/audit` runs the four components in order as phases and owns the retry
policy. The policy is deliberately narrow:

- **A completed finding stops the run immediately.** The finding keeps its
  failing status and its diagnostics, and the later phases are not run.
  Repeating a secret scan, a Brakeman analysis, and two dependency audits
  against unchanged inputs only delays the same red result.
- **A configuration error stops the run immediately.** A malformed or
  expired allowlist, a missing scanner, or an unusable scan configuration
  will fail the same way on every attempt.
- **Only an incomplete scan is retried.** The retry re-runs the failed phase
  alone. Phases that already completed are not repeated, and the reused
  result stays bound to the same execution and to the same relevant inputs:
  the runner compares a working-tree fingerprint before and after each phase,
  before every retry, and before reporting overall success. Passing phases
  retain no authority after inputs change. Nothing is cached
  across runs — a second `bin/audit` invocation re-runs every phase.
- **Retries are bounded.** A phase is attempted at most three times in total
  and the whole run is bounded by a wall-clock budget; both bounds are
  configurable. The delay between attempts grows linearly.
- **The wall-clock bound is enforced while a scanner runs.** The runner
  polls the running scanner instead of waiting on it, so a scanner that
  stalls — a registry request that never returns — cannot keep the run
  alive past its budget. A scanner that reaches the deadline is terminated
  with its process group, so its descendants cannot outlive the run either,
  and the run fails as an incomplete scan without repeating the phase.
- **An unclassified failure is not retried.** It fails visibly with its
  status instead of being assumed transient or clean.
- **Cancellation propagates.** `SIGINT` and `SIGTERM` reach the running
  scanner, and the run exits with the conventional signal status instead of
  reporting a result.

The runner forwards the caller's arguments to the Yarn audit phase, so the
`bin/audit` command line stays compatible.

## Exception Format

The repository ships a single allowlist file at
`config/security/yarn-audit-allowlist.yml`. The format is intentionally
narrow: each entry covers one advisory ID and one module name, with
rationale, owner, expiry, and review metadata. Schema:

```yaml
# Yarn audit advisory exceptions.
#
# Each entry suppresses exactly one GitHub advisory that yarn audit
# continues to report after every other reasonable fix has been applied
# (overrides, dependency upgrade, patch release). The shape is required —
# an entry without rationale, owner, or expiry is rejected at run time and
# fails CI.
#
# Why allow some advisories at all? Some advisories are reported for
# transitive dependencies that we cannot reach through a pin, or for
# packages whose maintainer has not yet shipped a fix. The bar for adding
# an entry is "we have exhausted direct fixes and have accepted the risk
# for a bounded window." The bar for keeping one is "we re-checked during
# this window whether a fix exists."
#
# Format:
#   exceptions:
#     - id: GHSA-...                # GitHub advisory ID (required, unique)
#       module: <npm package name>  # affected module (required)
#       reason: <one-line rationale>  # required
#       owner: <GitHub team or @user>  # required, accountable for renewal
#       expires_on: YYYY-MM-DD        # required, ISO 8601
#       tracking_issue: <#1234>      # required, GitHub issue or PR
exceptions:
  - id: GHSA-vfj7-8cjw-p6xm
    module: braces
    reason: "No fix available upstream (patched_versions: '<0.0.0'); only reachable via @tailwindcss/cli>@parcel/watcher>micromatch>braces, a dev-only dependency. Reassess when @tailwindcss/cli ships a fix."
    owner: "@viamin/paid-frontend-platform"
    expires_on: 2026-12-31
    tracking_issue: "#4148"
```

The file is YAML so it can be parsed by anything that already loads
YAML in the repository, and so reviewers see structured entries rather
than opaque shell comments. The file path is fixed so `bin/audit` does
not have to discover a config.

The Bundler audit component keeps its exceptions in the scanner's own
`ignore` list at `config/bundler-audit.yml`, because that is the file
the scanner already reads. The list holds one advisory ID per entry, and
the comment above an entry records why the finding is not reachable,
which lockfile change would remove it, and the issue that tracks that
change. An entry is deleted as soon as the locked gem can carry the
fix, so the list never carries an advisory the repository could have
resolved.

## Run-Time Enforcement

The wrapper script `bin/yarn-audit-check` runs `yarn audit --json` and
processes the JSON stream itself rather than trusting the exit code alone.
The script:

1. Captures the JSON output, ignoring progress noise, and reads every
   `auditAdvisory` event into an in-memory list of findings. Captured
   stdout/stderr are retagged as UTF-8 (Yarn's actual output encoding)
   before parsing, since `Open3.capture3` otherwise tags them with
   `Encoding.default_external`, which is US-ASCII on a runner with no
   `LANG` set — non-ASCII advisory text (author names, descriptions)
   would then raise `Encoding::CompatibilityError` instead of being
   parsed (REPO-DEPENDENCY-AUDIT-008).
2. Validates the allowlist: each entry has `id`, `module`, `reason`,
   `owner`, `expires_on`, `tracking_issue`; each `expires_on` is a parseable
   ISO 8601 date and is not in the past; each `id` is unique; each `id`
   matches `^GHSA-[0-9a-z-]+$`. Any malformed or expired entry fails the
   run before findings are evaluated, so a stale exception cannot quietly
   keep a run green.
3. Classifies the run: an error event and a non-zero exit that produced no
   advisory report are scanner failures, because the scan did not complete.
   Output that cannot be interpreted is neither: it fails visibly as an
   unclassified failure instead of being retried. A non-zero exit with
   advisory events is a normal report, not a scanner failure — yarn exits 1
   whenever it reports advisories.
   Advisory findings are accepted only when both their advisory ID and
   affected module match an unexpired allowlist entry; everything else fails
   the run. The wrapper performs a single attempt and reports the outcome
   through the component failure contract; the phase runner in `bin/audit`
   owns the retry.
4. Prints a structured summary (counts, accepted findings with expiry,
   blocking findings) so the CI log and the local run show the same
   surface area, and (when `YARN_AUDIT_ACCEPTED_REPORT` is set) writes
   the accepted rows as JSON for the CI step summary.

## CI Integration

`.github/workflows/security.yml` runs `bin/audit` on pull requests from
trusted authors, on pushes to `main`, and on the daily schedule. The job
fails on a non-zero exit from `bin/audit` exactly as it already fails on
a non-zero exit from `bin/brakeman` or `bin/bundler-audit`. The workflow
runs the audit command once: the retry decision belongs to the phase runner
inside `bin/audit`, which retries only a phase it classified as an
incomplete scan. A completed finding, a configuration error, and an
unclassified failure each fail the job on the first attempt
(REPO-DEPENDENCY-AUDIT-009). The audit step exports the accepted
(allowlisted) advisories to a JSON report via the
`YARN_AUDIT_ACCEPTED_REPORT` environment variable, and the summary step
renders those rows — advisory ID, package, severity, expiry, owner,
tracking issue — as a table in `$GITHUB_STEP_SUMMARY` so accepted
findings are visible without digging through the job log
(REPO-DEPENDENCY-AUDIT-004). The summary also reports the audit exit
status, so a reader can tell a finding from a transient outage without
parsing the log. Full finding detail (titles, vulnerable paths,
recommendations) stays in the job log under `== Yarn audit ==`.

## Decisions & Alternatives

| Decision | Chosen | Alternatives Considered | Rationale |
| --- | --- | --- | --- |
| Expressing the failure contract | Exit statuses shared by every audit component | A per-component status vocabulary; prose markers in the log | One vocabulary keeps the phase runner's mapping small and lets each component keep its own exit status semantics. Prose markers would make the runner parse sentences, which the contract explicitly forbids. |
| Deciding what to retry | Retry only a phase classified as an incomplete scan | Retry every non-zero exit; never retry | A completed finding and a configuration error are deterministic, so repeating them only delays the same red result. An incomplete scan is the only outcome that a later attempt can change. |
| Where the retry lives | In the phase runner inside `bin/audit` | In the workflow; inside each component wrapper | The runner can retry the failed phase alone without repeating the phases that already completed. A workflow-level loop repeats the whole suite. Per-wrapper retries multiply with a runner-level retry. |
| Reuse of completed phases | Reuse inside one execution, guarded by a working-tree fingerprint | Reuse across runs through a cache; no guard | A security cache that survives the run can report a stale clean result. The fingerprint check refuses to reuse a result when the inputs changed during the run. |
| Enforcing the wall-clock bound | Poll the running scanner and terminate its process group at the deadline | Check the budget only between attempts | A scanner that stalls would otherwise run past its documented bound and past the technical-prerequisite timeout, which kills the run without a classified result. Terminating the process group also stops the scanner's descendants. |
| Unclassified failures | Fail visibly without a retry | Treat every non-zero as transient | An unclassified failure has no evidence of transience, so retrying it only spends the runner's budget on a failure that will repeat. |
| Brakeman and Bundler audit wrappers | Keep the scanners' own exit statuses as the classification | Parse the scanners' output | Brakeman and Bundler audit already distinguish findings, configuration errors, and crashes by exit status. Parsing their prose would be brittle and would risk mistaking a message for a result. |

## What This Segment is Not

- **Not a second policy for the other audit components.** The secret scan
  owns its own segment; this segment only fixes the failure contract the
  components inside `bin/audit` must satisfy. The workflow scan job is not
  part of `bin/audit` and keeps its own contract.
- **Not a general-purpose dependency audit policy.** The format and
  contract are written for `yarn audit`'s event stream. A future Ruby or
  Go audit can adopt the same shape, but is out of scope here.
- **Not a substitute for upstream fixes.** Every entry in the allowlist
  must reference a tracking issue and an expiry date. Adding an entry
  is a stop-gap while a real fix is being pursued, not a permanent
  suppression.
