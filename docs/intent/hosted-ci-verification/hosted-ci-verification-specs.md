---
parent: hosted-ci-verification
prefix: HOSTED-CI-EVIDENCE
---

# Hosted CI verification requirements

- [ ] **HOSTED-CI-EVIDENCE-001** — A hosted collector SHALL require a current
  reviewed staged-closeout mapping binding the account, project, source issue,
  exact criterion/intent identity, expected source/merge revisions and reviewed
  workflow/proof contract. Unauthorized or changed scope SHALL NOT collect
  passing acceptance evidence.
- [ ] **HOSTED-CI-EVIDENCE-002** — Admission and execution SHALL reuse existing
  closeout queue, concurrency, phase/pause/budget and finite-attempt authority.
  Duplicate delivery SHALL converge; terminal identities SHALL NOT execute
  again. Capacity SHALL be reserved on the control-plane host that performs
  collection; mismatched dispatches SHALL release their reservation without
  collecting. Reconciliation with no available reviewed generation SHALL NOT
  resolve a hosted provider target; an available generation SHALL still require
  fresh target validation. No operation SHALL reset an attempt or repair allowance.
- [ ] **HOSTED-CI-EVIDENCE-003** — Provider-authenticated run, attempt, workflow,
  repository and job identities SHALL match the admitted request. Missing or
  truncated provider results and stale or wrong identities SHALL remain
  distinguishable from executed success.
- [ ] **HOSTED-CI-EVIDENCE-004** — Artifact reads SHALL verify provider identity
  and SHA256 within bounded bytes, entries and a shared deadline. Unsafe paths,
  duplicate entries, unsupported redirects and oversized/corrupt artifacts
  SHALL be rejected without execution or credential/signed-URL disclosure. A
  rejected redirect SHALL remain distinguishable from a provider outage, and
  artifact downloads SHALL admit only GitHub-owned download hosts.
- [ ] **HOSTED-CI-EVIDENCE-005** — A full RSpec claim SHALL verify all required
  shards, provider-backed candidate inventory/parents, full execution scope,
  matching run/attempt/context, receipt/report digests and example/file coverage
  through the existing receipt protocol. Green aggregates, counts, skipped,
  empty or setup-only work alone SHALL NOT establish completeness.
  Recursive inventory lookup SHALL use the tree-object SHA resolved from the
  exact candidate commit and reject a mismatched response identity.
- [ ] **HOSTED-CI-EVIDENCE-006** — Failed, cancelled, unavailable, missing,
  partial, stale and wrong-identity observations SHALL retain their provenance
  and original failures. Approved zero-example files and pending tests SHALL
  remain explicit and SHALL NOT be called passing executed examples.
- [ ] **HOSTED-CI-EVIDENCE-007** — Completion and projection SHALL revalidate
  current mapping, intent, target and freshness. Hosted records SHALL identify
  GitHub Actions and SHALL NOT establish worker adoption or deployment.
- [ ] **HOSTED-CI-EVIDENCE-008** — Normal semantic acceptance input SHALL retain
  exact linked criterion identities and bounded hosted observations, with
  missing/truncated coverage explicit. Collection SHALL NOT set unrelated
  criteria, write accepted assessments or close an issue.
- [ ] **HOSTED-CI-EVIDENCE-009** — A changed current observation MAY request one
  normally eligible report-only audit. Identical evidence or duplicate wrapper
  deliveries SHALL NOT mint a new evidence revision or unlimited audit loop.
- [ ] **HOSTED-CI-EVIDENCE-010** — HTML and scoped API mapping/result operations
  SHALL retain equivalent authorization, reviewed inputs and actionable waiting
  or failure reasons. A recorded current pass SHALL require executed coverage,
  rather than a submitted claim or unverified URL.
- [ ] **HOSTED-CI-EVIDENCE-011** — Provider and artifact I/O SHALL run outside
  database row locks. Claim and completion SHALL atomically recheck local
  authority against a bounded, internally obtained target observation;
  expired observations or caller-supplied metadata SHALL NOT replace current
  provider verification.
