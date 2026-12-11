# Central Execution Admission

## References

- [HLD](../high-level-design.md)
- [Final RDR-084](../rdrs/RDR-084-central-execution-admission.md)
- [LLD](../intent/execution-admission/execution-admission-design.md)
- [EARS](../intent/execution-admission/execution-admission-specs.md)
- [Producer inventory](../intent/execution-admission/producer-inventory.md)

## Spec Coverage

Status: **MAPPED**, reconciled at `35e5ff67bc793f8a7da8414164b3a161fc777cbe`
on 2026-12-10 and re-checked on 2026-12-11. EXECUTION-ADMISSION-001 through
EXECUTION-ADMISSION-011 remain unchecked. The preflight verifies inventory
drift and unregistered producers, and keeps strict activation unavailable; it
does not certify operating acceptance.

| Claims | Delivery evidence still required |
| --- | --- |
| 001–004 | Durable ownership, shared fairness/accounting and fenced provisioning across supported adapters |
| 005–006 | Child/shared-resource ownership, bounded lifecycle recovery and verified cleanup |
| 007–008 | Served control-plane capacity and tenant-consistent UI/tool operations |
| 009 | Approved image admission, finite single-attempt execution and queued-to-cleaned operating receipt |
| 010–011 | Complete producer conformance and protected interactive headroom/worker slots under pressure |

## Key Findings

The owner accepted RDR-084's exact revision; architecture acceptance does not
check delivery claims. Closed [#6152](https://github.com/viamin/paid/issues/6152)
owns the delivered first image adapter; open
[#6155](https://github.com/viamin/paid/issues/6155) retains review-image waiting;
open [#5520](https://github.com/viamin/paid/issues/5520) retains pending
acceptance and maintenance. [#6274](https://github.com/viamin/paid/issues/6274)
owns the remaining full-inventory migration and conformance. The producer
inventory exposes unavailable families before strict activation, and
`bin/rails execution_admission:producer_conformance` surfaces the drift and
unregistered-producer result in CI and in `bin/ci`; rollback preserves running
ownership and cleanup.
