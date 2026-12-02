# Test impact shadow rollout decision, 2026-11-30

## Decision

Remain in shadow mode. Do not enable selective PR execution. Full PR tests and
the 80% full-suite coverage gate remain authoritative on every pull request.
`PAID_TIA_SHADOW_ENABLED` and `PAID_TIA_SELECTIVE_ENABLED` stay unset, and the
`source_inspection_audit_complete` policy flag stays false.

This decision records the state of #5472's shadow-mode evidence at the exact
trusted baseline revision `ce3e6640f7c42191e51e52e71b965eca26626fe2` (recipe
`1285e164efab18e5aec29df04edfb5aba1a12c3d08aa44269416bcf4df5ff859`). Selective
promotion belongs to #5474 and additionally requires #5473's enabled and
rehearsed main-CI recovery path.

## Verified evidence

| Evidence | Receipt |
| --- | --- |
| Trusted full-main baseline archive independently verified (recipe, five map digests, disjoint 2,447-file inventory, per-shard 487/490/490/490/490 files and 6,445/6,279/6,855/6,313/6,410 passed examples, no vendored edges) | `tia-trusted-baseline-verification-2026-11-30.json` |
| Final source-inspection audit binding to `ce3e6640f` and recipe `1285e164...` (scope digest `a8137ae7...`, 28 changed inputs since `77d53a0bf` reviewed, new subprocess/static-input specs covered by always-run groups) | `tia-source-inspection-audit-final-2026-11-30.json` |
| Historical selection plans and partial injected-regression diagnostics against the live trusted baseline | `tia-shadow-historical-selection-2026-11-30.json` |
| Paired collector acceptance and trusted baseline publication | CI runs 46502638842:2, 46502638809, publisher 46512014211, artifact `15422293256` |

## Measurements

- **Fallback frequency on representative historical changes: 10 of 11 fell
  back to full verification.** The dominant cause is `docs/` LID artifact
  edits that accompany nearly every real merged change: passive document
  inputs retain full scope by the reviewed conservative policy. The single
  selected historical case (a spec-only change) selected 448 of 2,447 files
  (18.3%), always-run inventory included.
- **Injected service regression: detected in a partial diagnostic.** An injected `eligible?`
  regression in `app/services/issues/enqueue_eligible.rb` was selected through
  real map dependency edges (455 of 2,447 files, 18.6%); executing the
  subset at seed 40147 produced 11 observed injection-only failures in a
  predicted spec. Only seven predicted specs ran; one native-dependent spec was
  excluded, and the control had 169 failures. This establishes detection of the
  demonstrated regression, not zero misses across the full selection or suite.
- **Shared-setup injection: full scope retained.** A regression injected into
  `spec/support/hotspot_projects.rb` kept the complete 2,447-file scope: the
  raw proposal is retained for measurement while the effective plan stays
  full, so shared-setup regressions cannot hide behind a narrowed selection.
- **Planning cost:** 9.3–13.1s per live plan (median 10.5s across the 11
  historical cases), including one trusted baseline artifact download of
  521,767 bytes in about 1.1s. The publisher job measured 59s. One transient
  `github_unavailable` fallback was observed and behaved conservatively.
- **Runtime savings remain unmeasured:** the selected cases retain about 18%
  of spec files, including always-run files. Files have unequal costs, and a
  selected-file fraction does not establish a speedup or runtime bound. No
  executed whole-CI savings are claimed from these local measurements.

## Rollout blockers retained

1. Historical missed-failure evidence is unknown: a repository-wide campaign
   over representative real failures has not been run, and this decision's
   injected-regression evidence covers one service regression and one
   shared-setup retention case.
2. The conservative policy currently makes selection ineffective on typical
   Paid pull requests because LID docs edits force full scope. Making
   document-only edits eligible (or splitting docs-only deltas) is an owner
   policy decision that must not be made implicitly by rollout.
3. Main-CI recovery (#5473) enablement and rehearsal are not complete, and
   selective execution additionally requires the completed source-input audit
   with an owner go decision under #5474.
4. Whole-CI cost measurement (download, planning, selected execution and
   publisher) has only been observed in parts, never end-to-end on a PR.

## Defect found and fixed during measurement

`Paid::RspecImpact::Github#publishers` filtered publisher runs server-side by
`status=success`. GitHub's conclusion filter omitted the freshly completed
trusted publisher run 46512014211, so consumers could not discover the trusted
baseline and fell back with `baseline_unavailable` right after publication.
Discovery now uses the unfiltered `workflow_run` listing with client-side
completed/success selection, guarded by a red-first regression
(`spec/paid/rspec_impact/github_spec.rb`, TEST-SUITE-032).

Because `scripts/lib/rspec_impact/github.rb` is a recipe input, this consumer
fix changes the recipe at the fixing revision (the fixed tree's recipe is
`01cf92483248f039939892bd1a4fb1a5cfa27b44a84a82e359faa9b7e02b72d6`). The
published `ce3e6640f` baseline therefore becomes consumer-incompatible once
the fix merges, exactly as the recipe contract intends for consumer changes:
restoring usable shadow predictions afterwards requires a fresh exact-main
bootstrap and collection at a revision containing the fix. Repository TIA
variables remain unset, so no PR currently consumes a baseline and no
verification path changes.

## Rollback path

Shadow mode is diagnostic only: full tests, coverage and merge gates never
depended on it. The kill switches (`PAID_TIA_DISABLED`,
`RSPEC_IMPACT_DISABLED`) disable prediction and collection without changing
any required verification. Published baselines remain ordinary GitHub Actions
artifacts with bounded retention.
