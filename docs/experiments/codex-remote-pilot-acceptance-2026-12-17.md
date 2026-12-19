# Codex remote subscription pilot — December 17, 2026

## Accepted smoke path

Codex subscription authentication succeeded on DigitalOcean at 21:48:08 UTC
through Paid's existing `Runners::TestAgent` diagnostic service. A separate
Rails process used the supported multi-backend configuration with DigitalOcean
as its process-local default. Persistent defaults and the busy workers were not
changed by that test.

The normal authenticated project, runner preflight, project budget and host
capacity checks passed. The test service chose its normal active project
(project 14); this was an authentication smoke test, not a Paid repository task.
Runner 6 used managed credential 1. No host credential directory was copied,
and the subscription runtime unsets API-key authentication variables.

| Evidence | Result |
| --- | --- |
| Backend | `digitalocean-trial`, remote Docker without host-path support |
| Ephemeral smoke run | 36507 (removed by the existing test-service lifecycle) |
| Response | Exact `CODEX_REMOTE_AUTH_OK` |
| Command elapsed time | 12,008 ms |
| Harness reported token total | 24,161; not an invoice or API charge |
| Managed auth telemetry | Eligibility, lease and native-file materialization passed |
| Harvest | Attempted; skipped as `no_rotated_credential` |
| Credential after test | Active |
| Physical cleanup | Test container removed; no new container or volume remained |
| Source/dependency hashes | Unchanged across the test |

The model identifier was not retained in this smoke receipt. It must be captured
by the subsequent normal task. No live expiry crossing or credential rotation
was observed; synthetic rotation and recovery tests are separate evidence.

## Implementation and local verification

Source `29b13fc54f0b2bca6be5b7f9d14c9a33a89aa752` enables managed Codex
remote eligibility and rejects writeback with missing/changed subscription
identity or an API-key billing substitution. Host-forwarded Codex remains
host-path-bound. OpenCode/OMP subscription gates remain unchanged.

Failing-first validation ran 134 examples with 11 expected failures; all 123
controls passed. The completed seven-file scope passed 194 examples, including
managed materialization/harvest, recovery, concurrency and stale/revoked state.
Three additional runner binding, resolver and backend-scheduler files passed
40 examples. The composed operating workspace passed 204 examples. Normal lint and commit
hooks passed. These checks used a separately created, previously absent test
database; no operating schema load or reset occurred.

Nine files were composed onto the local workspace by a clean three-way merge,
preserving 93 outside changed files, HEAD and index. The operating checkout was
`fbc322b8f88f5d9138e5db625ca6867b47c5208f` plus local changes. The only
operating environment is the development devcontainer; no deployed production
environment is claimed.

## Hetzner admission

The same public smoke path was requested for Hetzner after normal preflight and
budget checks. Its normal capacity guard returned `host_hard_ceiling`: the
configured one-run slot was occupied. The check stopped before creating a
container or making a provider call. This is a capacity deferral, not a Codex
authentication failure or a Hetzner success. The existing run was preserved.

## Operating gates still open

The normal both-role worker drain deferred after its unchanged 120-second
budget because work was still active. Both original worker PIDs remained and
the owned request files were removed. No restart, forced cancellation or live
worker adoption is claimed.

Runner fallback is already enabled in the owner's settings. Read-only preflight
returned Claude, Codex and MiniMax as available; disabled DeepSeek and the
rate-limited GLM runner were excluded. This is eligibility evidence, not an
observed cross-provider failover. Cross-host fallback remains disabled.

Complete these gates before closing [#6418](https://github.com/viamin/paid/issues/6418):

1. Adopt the qualified workspace through the supported worker protocol after
   active work permits it, with fresh source/dependency and readiness evidence.
2. Run one explicitly selected Codex subscription task on Hetzner through normal
   queue admission, recording host, runner/model, result and physical cleanup.
3. Verify normal fallback behavior against the adopted code, preserving strict
   selected-only runs, disabled runners, rate limits and existing budgets.
4. Keep unobserved live refresh/rotation acceptance explicit; do not manufacture
   expiry, change credential identity or reset counters to obtain a pass.

Private receipts are under `.git/codex-remote-pilot-20261217/`, including
`remote-smoke.json`, `green-result.json`, `root-result.json`,
`mirror-receipt.json` and `restart-deferred.json`. No secrets or raw auth files
are included in this record.
