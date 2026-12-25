# Test-impact source-input audit

## Scope

Reviewed source: `88dd35c1c6510185997ff2d0f3c949d1537c664c`, based on profiler
revision `6127fdebd4ff4e4606a7ea81ff39fcc5a5256ade`, plus the mapping and
trusted-measurement policy guards in this change. This review covers eligible
RSpec files, support helpers and indirect readers in `app/` and `lib/`.
System and performance specs retain their separate full execution paths.

The inventory combines lexical searches with Prism call-node inspection for
file reads, source reflection, evaluation, subprocesses, directory enumeration
and file copying. Method names alone are candidates: `source`, `load`, `system`
and `read` frequently denote model fields, relations or caches.

## Findings

| Boundary | Treatment |
| --- | --- |
| Standalone UI-change detector and Apple live-plan subprocess | Explicit always-run specs; child execution is outside the parent trace. |
| Dependency-image historical recipe | Explicit always-run preparation contract; source hashing is not method execution. |
| Trusted-measurement implementation digest | Mapping and trusted-measurement specs always run; hashing the check's source does not invoke its changed implementation. |
| Config, scripts, migrations, policies, libraries and structural specs | Existing always-run groups remain authoritative. |
| Temporary repositories, credentials, manifests, archives, logs, sockets and fixture files | Ordinary traced behavior; changes outside eligible `app/` and `lib/` Ruby inputs require full fallback. |
| `DeploymentSignal` | Hashes repository provenance; its spec uses a temporary repository rather than asserting against Paid source bytes. |
| Mutable trusted-measurement fixture | Evaluates a temporary Ruby file to verify digest invalidation; covered by the mapping always-run group. |
| Knowledge collectors and repository inspection | Read the supplied project or fixture checkout; their methods remain normal traced dependencies. |

The expanded direct inventory contained 233 candidate spec files. Existing
always-run patterns covered 122; review of the remaining 111 distinguished
ordinary dispatch and fixture/runtime I/O from Paid source inspection. The
expanded production inventory contained 198 candidate files, including false
positives such as cache reads, ActiveRecord loading and string iteration.
The production-reader review identified implementation digests as an additional
opaque dependency requiring the guards above.

The guard regression failed with three missing contracts before the policy
change. The complete focused policy suite then passed: 7 examples, 0 failures,
seed 40147, Ruby 3.4.13 in the isolated development test container, without a
database or new native build. This verifies the policy boundary, not selected
suite execution or a trusted baseline.

## Acceptance limits

The policy's audit flag remains false. Before accepting this inventory for
rollout, bind it to the integrated revision, review intervening source/support
changes, and retain full-fallback evidence for unsupported inputs. The separate
shadow evidence, complete trusted main maps, recovery rehearsal and selective
execution gates remain required. Neither an AST search nor passing policy
tests establishes complete TIA acceptance.

When adding a source reader, review the actual input and execution process.
Keep contracts outside the parent trace always-run; retain full fallback when
the dependency cannot be represented. Incidental constants in a reader do not
replace this review.

## Integrated-source review

The [integration receipt](test-impact-source-input-audit-integration-2026-11-30.json)
binds the review delta from `88dd35c1` through the current-main integration
`2dbf7895e`, including the prerequisite-query and recovery-episode repairs. Repeating both Prism
inventories found 236 spec candidates and 199 production candidates. All ten
changed spec candidates and eight changed production candidates were reviewed.

New reads are request bodies, ActiveRecord relations, runtime caches or traced
projection/CI metadata methods. The new SQL `exec` calls use private PG sessions;
they do not execute source or subprocesses. Source-copying and child-process
contracts remain in the always-run Paid/configuration groups. No additional
opaque Paid Ruby input was identified. Support helpers and factories are
included in the receipt's content digest.

The receipt records classifications and the source-input digest, not rollout
acceptance. The audit flag remains false pending final recipe binding and the
conservative fallback/always-run verification; trusted maps, shadow measurements
and recovery acceptance remain separate requirements.

## Published-revision verification

The receipt also binds revision `77d53a0bf` to 3,070 tracked source inputs.
Its five production changes introduce no opaque reader; support helpers and
factories are unchanged from the integrated review. All 236 candidate spec
files retain their inventoried content.

At that revision, the focused policy and collection run passed 11 examples,
with no failures, pending examples or outside errors (seed 40147, Ruby 3.4.13).
It exercised five real fixture shards, an injected context dependency and a
source-inspection regression retained by the effective always-run proposal.
The isolated container used frozen cached dependencies, excluded the Temporal
group and performed no installation or compilation. Engine exit status was 0;
container cleanup was verified.

This verifies those fallback contracts. It does not establish a complete trusted
main baseline, current selected-run savings, native acceptance or rollout
approval. The audit flag remains false.

## Final binding at the trusted baseline revision

The [final audit receipt](tia-source-inspection-audit-final-2026-11-30.json)
binds this audit to the trusted baseline revision `ce3e6640f` and recipe
`1285e164efab18e5aec29df04edfb5aba1a12c3d08aa44269416bcf4df5ff859`
(source-input digest `a8137ae77aa6b42876b8f7f3fc6258cc5ac3d0e5136374abad9323f5e073f62a`
over 3,074 tracked inputs). The prior receipt's `77d53a0bf` digest was
recomputed and matched exactly, so the delta review covers every in-scope
input changed between the audited revision and the published baseline.

All 28 changed in-scope inputs were classified: the new reads are container
credential files, worker readiness/admission state files, Redis and PostgreSQL
I/O, none of them repository-source inspection. The four new spec files since
`77d53a0bf` include two static-input/subprocess contracts
(`spec/config/pr_artifact_workflow_spec.rb` parses a workflow file and runs a
bash subprocess; `spec/lib/paid/rolling_worker_handoff_spec.rb` executes the
`spec/support/rolling_worker_handoff_cases.py` harness through python3 and
require_relative-loads `bin/lib` files). Both are inside the reviewed
always-run groups, and their static inputs are non-eligible changed paths that
retain conservative full fallback. No new opaque repository-source reader was
identified.

The Prism inventory in the final receipt uses an explicitly documented
candidate call set, so its counts (2,469 spec and 809 production candidates)
are not comparable with earlier ad-hoc lexical passes; the durable binding is
the content digest plus the changed-input review. The audit flag remains
false: repository-wide missed-failure evidence is still unknown, the
promotion decision belongs to the owner under #5474, and metaprogrammed
source readers remain unproven by static inventory.

The same receipt now retains the earlier expanded inventory's individual
classifications and content hashes for 450 spec candidates and 389 production
candidates. These counts use a different search pattern set from the broader
inventory above. All candidate hashes were checked against publisher-discovery
fix `bc3e9b8aa`; its changed WebMock spec remains always-run and introduces no
opaque source input. The candidate recipe is
`01cf92483248f039939892bd1a4fb1a5cfa27b44a84a82e359faa9b7e02b72d6`.
The baseline remains bound to `ce3e6640f` and its original recipe; retaining this
review does not make that baseline compatible with the changed consumer.
