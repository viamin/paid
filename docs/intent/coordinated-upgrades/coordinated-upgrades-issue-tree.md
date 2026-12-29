# Coordinated upgrades issue tree

RDR-087 is **Accepted**, not Final. [Epic #6282](https://github.com/viamin/paid/issues/6282)
tracks delivery; merging documentation closes neither the epic nor its decision
gates. Mode: Full. Version: 1.3.0.

## Decision and qualification

The owner accepted revision `66f4e39ebb` and authorized disposable qualification
in #6283. Qualification tasks depend on that decision, not on Final, so the
handoff has no circular prerequisite. #6284 requires all four receipts and the
written finalization record before implementation becomes eligible.

## Dependency tree

| Issue | Responsibility | Explicit prerequisites | EARS coverage |
| --- | --- | --- | --- |
| [#6283](https://github.com/viamin/paid/issues/6283) | Accept the exact RDR-087 recommendation and qualification scope | Exact owner decision | UPGRADE-002–007 |
| [#6284](https://github.com/viamin/paid/issues/6284) | Qualify assumptions and finalize RDR-087 LID handoff | #6283, #6285, #6286, #6287, #6288 | UPGRADE-001–039 |
| [#6285](https://github.com/viamin/paid/issues/6285) | Compare and qualify repository updater approaches | #6283 | UPGRADE-010–015,034–035 |
| [#6286](https://github.com/viamin/paid/issues/6286) | Qualify upgrade authority and shared-consumer fencing | #6283 | UPGRADE-002–007,023–025,039 |
| [#6287](https://github.com/viamin/paid/issues/6287) | Qualify durable-service migration and recovery recipes | #6283 | UPGRADE-026–027,038 |
| [#6288](https://github.com/viamin/paid/issues/6288) | Qualify an independent Paid self-adoption executor and journal | #6283 | UPGRADE-024,028 |
| [#6289](https://github.com/viamin/paid/issues/6289) | Inventory dependency declarations and observed upgrade targets | #6284 | UPGRADE-010–015,030,038 |
| [#6290](https://github.com/viamin/paid/issues/6290) | Add scoped upgrade policies and versioned plans | #6284, #6289 | UPGRADE-001–007,015,020–022,036–037 |
| [#6291](https://github.com/viamin/paid/issues/6291) | Prepare coordinated dependency PRs with one producer per scope | #6284, #6289, #6290 | UPGRADE-012–015,020–022,029,035 |
| [#6292](https://github.com/viamin/paid/issues/6292) | Authorize verified security updates through scoped merge | #6284, #6290, #6291 | UPGRADE-004–007,030–034 |
| [#6293](https://github.com/viamin/paid/issues/6293) | Fence configured-service adoption across every consumer | #6284, #6289, #6290 | UPGRADE-007,020,023–025,039 |
| [#6294](https://github.com/viamin/paid/issues/6294) | Execute recoverable durable PostgreSQL adoption | #6284, #6293 | UPGRADE-020–022,026–027,032,038 |
| [#6295](https://github.com/viamin/paid/issues/6295) | Adopt Paid itself through the shared upgrade lifecycle | #6284, #6293, #6294, #5374, #5293, #5326, #5306 | UPGRADE-007,020–024,028,032 |
| [#6296](https://github.com/viamin/paid/issues/6296) | Verify end-to-end autonomous security upgrades and coverage | #6284, #6291, #6292, #6293, #6294, #6295 | UPGRADE-001–039 |

## Qualification receipts

- [#6286](https://github.com/viamin/paid/issues/6286) — [upgrade authority and
  shared-consumer fencing qualification](upgrade-authority-qualification-6286.md):
  the disposable authority/fence model, the retained interleaving and
  authorization receipts for UPGRADE-002–007, 023–025 and 039, and the six
  product gaps it names. The scoped-delegation assumption stays unproven until
  those gaps close, and the qualification activated no runtime policy.

## Release and closeout

- The owner-decision gate is complete and qualification is authorized. Research
  auto-pick stops may be removed from #6285–#6288 for that disposable scope only.
  The Final handoff gate remains open and blocks every implementation slice.
- Delivery issues require Final RDR-087 and the reconciled, merged HLD/LLD/EARS
  handoff in addition to their explicit issue dependencies. Recheck the artifacts;
  issue closure alone is not acceptance evidence.
- #5358 is already closed. Reuse its isolated SDK capability evidence; the open
  RDR-086 adoption chain remains separately owned and must not be duplicated.
- Implementation remains default-off. Account, project, shared-service and
  platform authority remain distinct; source merge does not prove adoption.
- Record tested revision, devcontainer environment, exact supported transitions,
  recovery evidence and missing capabilities. No production deployment exists.
- Keep Redis, Memcached, Elasticsearch, Temporal and other unsupported transitions
  visible as coverage gaps until service-specific qualification and tests exist.
  A qualified PostgreSQL path does not imply every service is automatable.
- Close the epic only after criterion-level implementation closeout. Schedule the
  foundational decision's post-mortem trigger in the Final record.
