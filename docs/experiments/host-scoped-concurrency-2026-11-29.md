# Host-scoped concurrency acceptance — 2026-11-29

The development container is Paid's only operating environment. This record does
not establish a production deployment or successful remote provider execution.

## Scope

[RDR-083](../rdrs/RDR-083-host-scoped-hardware-concurrency.md) records the owner's
accepted scope. User concurrency and project parallelism protect each execution
host independently. Tenant owner quotas, account create-PR limits, deployment
limits, requested-resource budgets, spend controls, and rate controls retain their
existing scopes. Fairness continues to use cross-host workload counts.

The isolated implementation branch is `fix/host-scoped-concurrency`, based on
`53534c7cf75fb13991c031c32b60c725184fb688`. Tests use the private database
`paid_test_host_concurrency_20261129`; operating data was not reset or loaded.

## Verified behavior

- A full local project or user hardware budget does not consume remote slots.
- Planned-host reservations count before provisioning. Legacy unassigned work
  remains local. Declared aliases count the same reservation once.
- Cross-host tenant owner and account create-PR quotas still deny work.
- A host-local user, project, or memory denial permits healthy-host fallback.
- Bounded queue scans skip a saturated backlog without excluding eligible remote
  work for the same owner or project. Fallback backlogs receive a scope-wide
  exclusion only after every configured host returns the same denial.
- Manual creation checks the selected host when reporting immediate capacity.
- Settings expose project parallelism and identify both hardware fields as
  per-host limits.

Failing-first tests reproduced the cross-host blockage, fallback stopping at a
host-local denial, legacy placement misattribution, and a misleading manual-run
notice. Focused fixes passed 12 fallback/placement examples, 11 admission/queue
examples, and 58 model/settings/capacity examples. The complete admission and scheduler batch passed 192 examples with zero
failures (seed 27766, 9 minutes 25 seconds plus boot). These counts overlap.

`bin/lint -a --changed` passed. Coherence reported the existing five reverse
orphans and 115 uncovered gap claims. These unrelated gaps remain open. The
simplicity pass retained the existing admission lock, host alias interface, and
queue selection payload; it added no service or configuration dependency.

## Adoption gates

The operating workspace also contains unpublished dependency-build work that is
absent from this branch's base. Its integration must retain receipt-specific
resource reservations, nullable actor accounting, rate permits, and physical
headroom checks. A source-reviewed integration preview preserves those paths and
uses declared aliases consistently. Four integration examples passed through the
normal focused invocation using a real queued 3 GiB receipt: local slot denial,
remote hardware and memory isolation, retained cross-host policy totals, and alias
accounting exactly once. The original snapshot reproduced 8 GiB instead of the
correct 5 GiB remaining memory. The alias correction passed. This probe exercises
the combined operating-source preview, not this branch's standalone base.

The seven named runtime paths were applied to the operating workspace without
changing the dependency-build model or dependency pins. A fresh eager-load check
passed with harness 0.46.3, Temporal 1.12.0, JSON 2.21.2, 122 activities, and 13
workflows. Running workers have not yet established adoption of these changes.
The companion dependency-build changes in #5914 require merge reconciliation;
standalone branch tests do not establish that integration.

No scheduler adoption is established by unit tests. Record the adopted source,
actual worker health, a normal admission result, and any remaining native-build
integration gaps before closing #5913.

Remote Claude trial 32757 failed before model execution because its credential
directory was root-owned. Its separate provisioning fix is in draft #5912;
managed remote execution remains a separate acceptance gate. The original issue
closed while this work was being validated, so any new trial must select another
eligible queued item rather than repeat completed work.
