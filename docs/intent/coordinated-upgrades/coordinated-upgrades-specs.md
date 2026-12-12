# EARS Specs: Coordinated Upgrades

> Proposed, unimplemented review claims for RDR-087. No claim is shipped or
> accepted. Mode: Full. Version: 1.3.0.
> Design: [coordinated upgrades](coordinated-upgrades-design.md).
> Tests: acceptance contracts to be implemented after design finalization.

## Consent and authority

- [ ] **UPGRADE-001** — Paid SHALL manage its own enrolled environment and
  enrolled managed projects through the same upgrade lifecycle without implicit
  self-repository privilege or enrollment.
- [ ] **UPGRADE-002** — Recurring discovery and each upgrade mutation SHALL
  require explicit scope opt-in and current tenant/project/resource authority;
  enabling the account rollout flag alone SHALL NOT enroll any target.
- [ ] **UPGRADE-003** — Routine and security policies SHALL independently select
  off, report, prepare-PR, merge or adopt endpoints and SHALL default to off.
- [ ] **UPGRADE-004** — Before enabling automatic security merge/adoption, Paid
  SHALL present and record the required scoped settings/delegation changes;
  existing merge-off policy SHALL NOT be silently bypassed or changed to all.
- [ ] **UPGRADE-005** — Upgrade execution SHALL enforce the selected endpoint,
  applicable phase policy, repository protections and explicit human-only holds
  even when a broader ordinary auto-merge policy would permit proceeding.
- [ ] **UPGRADE-006** — Policy revocation or tightening SHALL prevent further
  unstarted mutations while allowing only already authorized safe-checkpoint
  and containment/recovery actions for an in-flight operation.
- [ ] **UPGRADE-007** — Paid control-plane adoption SHALL require independently
  authorized platform-target execution; repository/account ownership alone
  SHALL NOT grant it or expose cross-account inventory/actions.

## Inventory and coordination

- [ ] **UPGRADE-010** — Inventory SHALL distinguish dependency identity,
  source occurrences, declared versions, resolved artifacts and observed runtime
  versions, including database-configured services and host runtimes.
- [ ] **UPGRADE-011** — Unsupported managers, unavailable registries/advisories,
  incomplete inventory and unknown adoption capability SHALL remain visible
  coverage gaps rather than clean or current results.
- [ ] **UPGRADE-012** — Paid SHALL build plans over explicit compatibility
  groups and affected consumers, preserving custom configuration and owning
  upstream contract/source-ref constraints rather than updating equal-looking
  version strings independently.
- [ ] **UPGRADE-013** — Paid SHALL select one producer for overlapping manifest
  scope and deduplicate matching findings/plans/PRs, preserving the selected
  endpoint and existing authorized work instead of creating competing updates.
- [ ] **UPGRADE-014** — Repository configuration and external metadata SHALL NOT
  grant authority, opt in other resources, enlarge budgets or widen source trust.
- [ ] **UPGRADE-015** — Changed source/configuration, policy, consumer bindings,
  advisory applicability or target artifact identity SHALL invalidate affected
  plan authority and verification before the next mutation.

## Execution and operating adoption

- [ ] **UPGRADE-020** — Each mutating upgrade step SHALL revalidate its pinned
  plan and authority, use fenced idempotent execution and retain an attributable
  receipt, including reconciliation of actual state before crash recovery.
- [ ] **UPGRADE-021** — Paid SHALL expose source integration and operating
  adoption separately, requiring every in-scope target's runtime/artifact and
  application-health evidence before claiming the upgrade complete.
- [ ] **UPGRADE-022** — Configuration-only upgrades SHALL retain an exact
  approved/delegated configuration diff and adoption receipts without requiring
  a fabricated source change or pull request.
- [ ] **UPGRADE-023** — A project-configured shared-service mutation SHALL require service-owner
  authority and effective consent for all affected consumers; opted-out or
  unknown consumers SHALL prevent shared replacement or require a qualified
  independently isolated migration of only consenting consumers.
- [ ] **UPGRADE-024** — Service drain SHALL fence new claims, provisioning and
  bindings before validating active references; bounded waiting SHALL NOT
  silently cancel consumers or admit a new consumer behind the drain fence,
  and legacy/unobservable actors SHALL block adoption until fence enforcement
  is established on the running participants.
- [ ] **UPGRADE-025** — Automatic service image adoption SHALL enforce existing
  image restrictions or an explicitly delegated exact service-scoped artifact
  approval; it SHALL NOT widen unrelated allowlists or bypass validation.
- [ ] **UPGRADE-026** — Resources without explicit disposable classification
  SHALL be treated as durable; durable adoption SHALL require a qualified
  migration/recovery recipe, verified restore and explicit availability/write-loss
  limits, with zero accepted write loss by default.
- [ ] **UPGRADE-027** — Recovery after new-format writes SHALL preserve the
  delegated write-loss bound and SHALL NOT treat restarting an old image on the
  changed volume, or blindly restoring an old snapshot, as a valid rollback.
- [ ] **UPGRADE-028** — Paid control-plane upgrades SHALL require a recovery
  executor/journal that survives loss of the affected DB, Temporal or worker,
  together with the qualified legacy-trigger/bootstrap and drain boundary.
- [ ] **UPGRADE-029** — Multi-repository upgrades SHALL use verified compatible
  intermediate states or a qualified coordinated rollout, and SHALL expose
  partial integration instead of claiming atomic cross-repository merge.

## Security, performance and user experience

- [ ] **UPGRADE-030** — A security plan SHALL bind trusted advisory provenance,
  affected-version evidence and a fixed target to the actual scoped dependency
  or installed artifact, keeping unknown and no-fix states distinct.
- [ ] **UPGRADE-031** — Under a fully delegated qualified security policy, Paid
  SHALL prepare, verify, merge, adopt, observe and recover the fix without a
  routine per-update approval, including authorized major migrations when their
  service/runtime transition is qualified.
- [ ] **UPGRADE-032** — Security completion SHALL require post-adoption evidence
  that the identified exposure is removed; a green build or merged PR alone
  SHALL NOT clear an operating exposure.
- [ ] **UPGRADE-033** — Security exceptions to routine batching, release age or
  schedules SHALL require explicit delegation and SHALL retain provenance,
  isolation, verification, data guarantees and bounded capacity/cost controls.
- [ ] **UPGRADE-034** — Registry/advisory/repository content SHALL be validated
  and bounded at its boundary, credential/host scope SHALL remain constrained,
  and dependency scripts/tests SHALL execute only in isolated environments.
- [ ] **UPGRADE-035** — Discovery SHALL use bounded, cached, deduplicated
  scheduling and dependency-artifact reuse without treating reuse as executed
  verification or rebuilding dependency preparation when its inputs are unchanged;
  cache absence SHALL NOT become an independent acceptance gate where a qualified
  ordinary build path is available.
- [ ] **UPGRADE-036** — Authorized UI, API and agent surfaces SHALL expose the
  same effective policies, coverage, plan milestones, blocked conditions and
  supported actions; project authority alone SHALL NOT grant shared-service
  mutation authority.
- [ ] **UPGRADE-037** — Technical waits and failures SHALL retain responsible
  work and actionable release conditions; missing owner decisions SHALL appear
  in the Inbox, and repeated scans SHALL NOT create duplicate issues/PRs.
- [ ] **UPGRADE-038** — An automatic-upgrade capability claim SHALL name its
  qualified target/transition coverage and SHALL NOT imply full adoption support
  for services whose discovery, migration or recovery capability is missing.
- [ ] **UPGRADE-039** — Existing cleanup/reconciliation actors SHALL honor
  upgrade resource leases and require journal reconciliation before expired-lease
  cleanup; zero agent references alone SHALL NOT authorize stopping/removing an
  upgrade resource, and replacements/recovery storage SHALL consume admitted capacity.
