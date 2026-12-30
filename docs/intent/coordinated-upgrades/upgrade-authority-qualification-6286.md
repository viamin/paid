# Qualification record: upgrade authority and shared-consumer fencing

> Qualification artifact for RDR-087, task [#6286](https://github.com/viamin/paid/issues/6286).
> RDR-087 is **Accepted, not Final**: this record exercises a disposable model
> and activates no runtime policy. Mode: Full. Version: 1.3.0.
> Decision: [RDR-087](../../rdrs/RDR-087-coordinated-dependency-and-service-upgrades.md).
> Claims: [proposed EARS](coordinated-upgrades-specs.md) — UPGRADE-002–007, 023–025, 039.
> Tests: `spec/services/upgrade_qualification/rdr087_upgrade_qualification_spec.rb`
> (model: `spec/support/rdr_087_upgrade_qualification.rb`).

## Scope and limits

The task qualified the authority and fence semantics the coordinated-upgrades
design requires, against a disposable model:

- merge-off versus an explicit `policy_scoped` grant;
- forged security labels;
- tenant authority versus platform-target authority;
- revocation and policy tightening;
- the shared-service consent veto;
- the provision, claim, bind, janitor and reconciliation races;
- upgrade resource leases against cleanup actors.

The qualification is a feasibility exercise, not an implementation. It changed
no product setting, added no feature flag, created no migration, mutated no
operating database or service, restarted no worker and touched no operating
resource. The model is loaded by the test suite alone; no application source
references it (asserted in the retained spec).

The receipts below are **model receipts**: they prove that the required
semantics are expressible and self-consistent, not that the product enforces
them today. The findings table records where the product does not yet express
them. Every claim below is exercised by the retained spec, and the spec is the
inspectable evidence for this record.

## The disposable model

`Rdr087UpgradeQualification::Engine` models the lifecycle the design
describes, with no database, network or container dependency:

| Element | Modelled rule |
| --- | --- |
| Plan | Versioned target with a track, an enrollment state and the provenance of its security classification. |
| Grant | A scoped delegation pinned to one plan version and one scope set; revocable. |
| Policy | Independent routine and security endpoint selection, both off by default. |
| Fence | A shared-service drain fence; fence-aware and legacy actors are distinguished. |
| Consumer | One shared-service consumer with an effective consent state (`opted_in`, `opted_out`, `unknown`). |
| Lease / journal | An upgrade resource lease and the journal entries that permit an expired-lease cleanup. |
| Receipt | The attributable result of one decision: actor, action, target, plan version, outcome and reason. |

Every decision appends exactly one receipt, so a scenario retains both the
authorization outcome and the interleaving order.

## Exercised scenarios and receipts

| Claim | Scenario | Outcome | Reason |
| --- | --- | --- | --- |
| UPGRADE-002 | Account rollout enabled, no enrolled target | denied | `plan_not_found` |
| UPGRADE-002 | Target enrolled without scope opt-in | denied | `scope_not_enrolled` |
| UPGRADE-002 | Policy selects `report` only, mutation requested | denied | `endpoint_not_selected` |
| UPGRADE-002 | Mutation without a scoped delegation | denied | `policy_scoped_grant_required` |
| UPGRADE-002 | Mutation outside the granted scope | denied | `grant_scope_mismatch` |
| UPGRADE-003 | Both tracks default off | denied | `endpoint_not_selected` |
| UPGRADE-003 | Routine endpoint does not delegate the security track | denied | `endpoint_not_selected` |
| UPGRADE-004 | Upgrade merge while the project merge mode is `off` | denied | `merge_off_policy` |
| UPGRADE-004 | Explicit `policy_scoped` opt-in plus a version-pinned grant | permitted | — |
| UPGRADE-005 | Selected endpoint below `merge` | denied | `endpoint_not_selected` |
| UPGRADE-005 | Human-only hold recorded on the merge boundary | denied | `human_only_hold` |
| UPGRADE-006 | Grant revoked before the step started | denied | `authority_revoked` |
| UPGRADE-006 | Containment and recovery of the in-flight operation after revocation | permitted | — |
| UPGRADE-006 | Policy tightened after the grant | denied | `policy_tightened` |
| UPGRADE-007 | Tenant owner acting on a platform target | denied | `platform_authority_required` |
| UPGRADE-007 | Independently authorized platform operator | permitted | — |
| UPGRADE-007 | Platform scope reading another account's inventory | denied | `cross_account_inventory_denied` |
| UPGRADE-023 | One consumer has unknown consent | denied | `unknown_consumer` |
| UPGRADE-023 | One consumer opted out, security track, adopt endpoint | denied | `opted_out_consumer` |
| UPGRADE-023 | Actor without service-owner authority | denied | `service_owner_authority_required` |
| UPGRADE-023 | Every consumer consented | permitted | — |
| UPGRADE-023 | Shared mutation by an actor whose authority is only asserted | denied | `label_not_trusted` |
| UPGRADE-023 | Shared mutation while a human-only hold is recorded | denied | `human_only_hold` |
| UPGRADE-023 | Shared mutation for an unknown plan | denied | `plan_not_found` |
| UPGRADE-023 | Isolated migration of the consenting consumers only | permitted, moves only the opted-in consumer | — |
| UPGRADE-023 | Isolated migration for a security plan classified by a label | denied | `security_classification_unverified` |
| UPGRADE-024 | Provision, claim and bind behind an active fence | denied | `fence_active` |
| UPGRADE-024 | A participant that cannot enforce the fence | denied | `fence_enforcement_unestablished` |
| UPGRADE-024 | A claim from an actor that cannot enforce the fence | denied | `fence_protocol_unknown` |
| UPGRADE-024 | Bounded drain waiting | wait | `bounded_wait` |
| UPGRADE-025 | Image outside the account allowlist | denied | `image_not_allowed` |
| UPGRADE-025 | Exactly delegated, service-scoped artifact approval | permitted | — |
| UPGRADE-025 | The same artifact on another service of the account | denied | `image_not_allowed` |
| UPGRADE-025 | Image adoption by an actor whose authority is only asserted | denied | `label_not_trusted` |
| UPGRADE-039 | Live upgrade lease, no agent references | denied | `lease_held` |
| UPGRADE-039 | Expired lease without journal reconciliation | denied | `journal_reconciliation_required` |
| UPGRADE-039 | Expired lease with a reconciled journal entry | permitted | — |
| UPGRADE-002 | Mutation pinned to a superseded plan version | denied | `plan_version_stale` |
| UPGRADE-002 | Grant pinned to a superseded plan version | denied | `grant_version_stale` |
| UPGRADE-002 | Security classification taken from a label | denied | `security_classification_unverified` |
| UPGRADE-002 | Actor whose authority is only asserted | denied | `label_not_trusted` |

## Retained interleaving receipt

One fenced shared-service upgrade, recorded in order. Every step after the
fence is refused, and the refusals name the reason rather than the absence of
a decision:

| # | Action | Outcome | Reason |
| --- | --- | --- | --- |
| 1 | `prepare_pr` | permitted | — |
| 2 | `claim` | denied | `fence_active` |
| 3 | `bind` | denied | `fence_active` |
| 4 | `adopt_service` | denied | `unknown_consumer` |
| 5 | `reconcile` | denied | `fence_enforcement_unestablished` |
| 6 | `cleanup` | denied | `lease_held` |

The interleaving shows the ordering property directly: behind the fence no new
consumer is admitted, the shared mutation stops on the unknown consumer, and
the leased migration resource survives the cleanup actor. The stale-plan,
stale-grant, revoked-grant and out-of-scope refusals that keep a superseded
plan from mutating a resource or widening a permission are in the scenario
table above.

## Findings against the current product

The model is satisfiable. The product is not yet able to express the required
semantics: the findings table names six gaps, which is the decisive result of
this qualification.

| Required semantic | Product state at the qualified revision | Evidence |
| --- | --- | --- |
| Narrow `policy_scoped` merge mode | Absent. The project merge mode accepts only `off`, `dependabot_only` and `all`, so a qualified upgrade merge has no narrow mode; the only automatic-merge grant is the project-wide setting that UPGRADE-004 forbids changing silently. | `app/models/project.rb:426` |
| Upgrade-plan-scoped merge delegation | The closest existing mechanism is the bounded delegated action, which allows a `merge` action with an exclusive stop boundary but binds no upgrade plan, endpoint or target. | `app/services/automation/authorize_bounded_action.rb:14`, `app/models/bounded_delegated_action.rb:16` |
| Drain fence honored by provisioning, claim and bind actors | Absent. Project/service bindings are created without consulting a fence, and provisioning resolves run service containers without one, so fence enforcement cannot be asserted on the running participants today. | `app/services/projects/detect_services.rb:365`, `app/controllers/projects/service_containers_controller.rb:13`, `app/services/containers/provision.rb:3643` |
| Lease-aware cleanup and reconciliation | Absent. Orphan selection uses active agent-run references alone, and the janitor removes resources on that basis, so zero agent references is currently the only signal against removing a migration or canary resource. | `app/services/execution_runners/resource_reconciler.rb:70`, `app/jobs/agent_run_resource_janitor_job.rb:12` |
| Effective consumer consent for a shared service | Absent. The service is account-owned and the project binding records no consent state, so an unknown or opted-out consumer cannot block a shared mutation today. | `app/models/service_container.rb:7`, `app/models/project_service_container.rb:4` |
| Separately authorized platform-target execution | Absent. Platform-level reads use the single system-access path, and nothing binds a platform target to an independently authorized operator execution, so tenant ownership cannot yet be shown to be insufficient by construction. | `app/services/tenant_context.rb:49` |

## Product anchors asserted by the retained spec

| Anchor | Assertion | Source |
| --- | --- | --- |
| Merge mode vocabulary | `Project` accepts `off`, `dependabot_only` and `all` only; there is no `policy_scoped` mode. | `app/models/project.rb:426` |
| Label trust | A login outside the project's allowlist is not trusted, so a label it applied grants nothing. | `app/models/project.rb:928` |
| Tenant scope | A tenant scope sees no shared service of another account. | `app/services/tenant_context.rb:36` |
| Platform scope | An authorized system scope sees that same shared service, so the platform authority is a separate, deliberate grant. | `app/services/tenant_context.rb:49` |
| Service ownership | A project binding to another account's service is invalid. | `app/models/project_service_container.rb:22` |
| Project association | A plain project member is not authorized to mutate the project's shared-service binding. | `app/policies/application_policy.rb:28` |

## Conclusion

- The required authority and fence semantics are expressible and mutually
  consistent: every scenario in the table has a determinate outcome, and the
  interleaving receipt shows that no stale, revoked or unconsented step
  mutates a resource or widens a permission.
- Six of those semantics are not expressible in the product today. RDR-087
  must not reach Final while the "scoped upgrade delegation can preserve
  existing merge and platform authority" assumption is unproven; the gaps
  above are the work that assumption now names.
- This qualification activated no runtime policy: no feature flag, no project
  setting, no migration, no operating mutation, no worker restart. The
  implementation slices stay blocked by [#6284](https://github.com/viamin/paid/issues/6284)
  and the reconciled, merged LID handoff.

## Reproduction

```bash
bundle exec rspec spec/services/upgrade_qualification/rdr087_upgrade_qualification_spec.rb
```

The spec is retained on purpose: it is the executable form of this record and
the regression check for the qualification's semantics.
