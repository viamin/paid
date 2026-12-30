# Managed-only runner authentication acceptance

Tracking: [#6443](https://github.com/viamin/paid/issues/6443).
Mode: Full. LID version: 1.3.0.

Tested environment: Paid's local devcontainer, 2026-12-19 UTC; no production
deployment exists. Base revision: `9cffab453620401ff277d3e86bf585737a95d2e3` plus local changes.
Provision source SHA-256: `8ec7a717c2753f731f4f4aca799e1f6cd3203c6c19e0898384d0513052c31da7`.

New subscription runs require account-scoped managed credentials. Removed host
credential discovery, staging mounts, file copying, host refresh/writeback,
Copilot token discovery, and the retired rollout flag. Missing subscription auth
cannot substitute API billing. Historical telemetry and explicit API-key runners
retain their contracts. Gemini/Copilot do not yet have registered interactive
login flows; their unused host paths are removed too.

Review restored the managed Claude provisioning path that was missing from the
checkout despite its existing tests: shared refresh/execution leases, native
materialization, provenance, generation checks, and harvest. Optional Claude
renewal does not delay another runner's provisioning. An unavailable optional
Codex fallback likewise does not stop a different primary runner.

## Initial implementation validation

Completed focused checks: 359 examples passed across the following groups.

| Scope | Result |
| --- | --- |
| Codex materialization/rotation, Test Agent, shell subscription guard | 125 passed |
| Routing, auth notifications, quota recording, feature flags, expiry parsing | 97 passed |
| Claude provisioning, selected-only credentials, model config | 23 passed |
| Activity command construction | 30 passed |
| Subscription quota runtime isolation | 3 passed |
| Managed auth, health, leases, telemetry, mounts, login-flow requests | 81 passed |

The initial three regression tests failed before implementation. The subsequent
mixed managed-auth run exposed one obsolete host-fallback expectation; it was
replaced with missing-login and optional-fallback regressions, and the complete
Codex file passed in the 125-example run above.

Ruby lint passed for 102 tracked changed files. Both new regression files also passed
separate scoped lint. Changed Markdown, the runner view, Compose configuration,
and instruction-link checks passed. Repository-wide `bin/lint --changed` reaches existing
Markdown failures in `docs/auto-pick-unblock-queue-2026-11-14.md`; that unrelated
report was not changed. Coherence checking reports valid arrow references and
five existing reverse-orphan IDs for create-feature planning.

Ponytail review: inspected the final credential-source call paths and the diff
against the pre-task workspace at the base revision above. Removed unused host
routing and configuration helpers; retained required managed leases, isolation,
provenance and billing checks. No new abstraction or dependency was introduced.

## Code review, 2026-12-19

Reviewed HEAD: `9cffab453620401ff277d3e86bf585737a95d2e3` plus local auth changes.
Final Provision source SHA-256: `a830680235adc02a407ca45161f8797fb67a87d74ca83b8582328441fee01b81`.
Review-only patch SHA-256: `d1ff96c8f745a14b769a7471495eb696452f07ea4c82077ab811a942797e3901`.

Fixed findings:

- **P1 — Admission rejected separate auth contracts.** Limited managed-auth
  requirements to registered providers; Cursor retains its existing contract.
- **P1 — Selection drift blocked recoverable Codex connections.** Shared source
  resolution now handles refreshable expiry and prefers fresh usable credentials
  over newer revoked connections in host selection and provisioning.
- **P1 — A missing primary login could block every backend.** Admission allows
  an authorized fallback with usable auth; selected-only runs remain restricted.
- **P1 — Credentials escaped their configured execution scope.** API-key entries
  no longer inherit subscription credentials for the same CLI. Disabled fallback
  chains no longer expose unrelated Claude credentials to the container.
- **P1 — Claude could replace a recorded generation before execution.** Check
  provenance before refresh or native writes; changed credentials require
  reprovisioning.
- **P2 — Secondary failures could mask execution errors.** Shared Claude lease
  cleanup and diagnostic failures retain the original exception and its cause.
- **P2 — Notifications reported healthy connections as blocked.** Select the
  usable connection and ignore refresh failures from earlier login generations.
- **P2 — Unused Codex auth preparation delayed unrelated runs.** Skip native
  preparation and proxy config when Codex is absent from the execution chain.

Validation in the devcontainer: **160 examples passed** — 124 auth, lease,
rotation, telemetry, notification and materialization checks; 23 Claude
provisioning checks; and 13 host-picker/request checks. Regression tests failed
before their fixes. The existing lazy-Claude-fallback fixture now explicitly
permits that fallback, matching the behavior it verifies.

Scoped Ruby lint passed for all ten changed review files. Changed Markdown and
whitespace checks passed. Full workspace lint still encounters the existing
unblock-report Markdown errors noted above. Coherence checking completed with
valid arrow references and the same five pre-existing reverse-orphan IDs.

Ponytail pass: consolidated duplicated credential-source selection, reused one
eligibility snapshot for validation and telemetry, and removed dead credential
lookup/provenance helpers. Required tenant, generation, billing and lease checks
remain. No new dependency or framework was introduced.

No live provider execution, worker adoption, or workflow-history replay was
performed during this review. No workflow commands or payload contracts changed.
The operating-adoption limitation below remains separate from local test evidence.

## Operating evidence and remaining adoption

Five earlier completed Codex runs (36740, 36738, 36734, 36728, 36726) recorded
managed credential #1 and nonzero Codex token usage. This establishes that the
Runner Logins path works independently of host credentials; it does not prove
a live run with this patch. No active host-forwarded materialization was observed.
A fresh Claude execution after its login refresh has not been verified.

Automatic local snapshot adoption is enabled and its watcher is running, but
adoption is deferred: the initial workflow/schema/dependency baseline is absent.
Existing workers were not interrupted or force-restarted. A drained restart and
baseline adoption are still required before claiming live worker use of this
patch. No migration or image rebuild is required by these source changes.
