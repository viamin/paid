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
