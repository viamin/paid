# EARS Specs: LID-Aware Agent Runs

> Testable claims for LID-aware prompt injection, planning runs, and coherence
> reporting. Status markers: `[x]` implemented · `[ ]` active gap · `[D]`
> deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r LID-RUNS-001`).

- [x] **LID-RUNS-001** — When a project declares `lid_mode`, prompt building
  SHALL append a LID-aware workflow section instructing the agent to read the
  design tree, work tests-first, add `@spec` annotations, and run the
  coherence checker before finishing. When the run includes confirmed elicited
  intent from issue enhancement, that section SHALL also instruct the agent to
  draft or update the relevant LLD and EARS artifacts before or alongside code
  changes.
  *Code:* `app/services/lid/inject_into_prompt.rb`.
  *Test:* `spec/services/lid/inject_into_prompt_spec.rb`.

- [x] **LID-RUNS-002** — When a user queues `start_lid` for a project without
  existing LID configuration, the system SHALL create a queued `lid_planning`
  agent run and persist the optional `plan_doc_source` so planning can weight
  authored design docs over code inference.
  *Code:* `app/controllers/projects_controller.rb`, `app/models/agent_run.rb`.
  *Test:* `spec/requests/projects_spec.rb`,
  `spec/services/prompts/build_for_lid_planning_spec.rb`.

- [x] **LID-RUNS-003** — When a LID-aware run captures a failed coherence
  report, the system SHALL persist the report on the agent run and surface the
  soft-block summary in the PR body instead of discarding it.
  *Code:* `app/services/lid/coherence_check.rb`,
  `app/temporal/activities/create_pull_request_activity.rb`.
  *Test:* `spec/services/lid/coherence_check_spec.rb`,
  `spec/temporal/activities/create_pull_request_activity_spec.rb`.

- [x] **LID-RUNS-004** — When a Planning PR receives review feedback on
  inferred decisions, the system SHALL detect that the `review` goal is acting
  on a `lid_planning` PR and carry the review feedback into a dedicated
  intent-correction prompt path that instructs the agent to revise the affected
  LLD/EARS content and replace `[inferred]` markers with authored rationale,
  rather than treating the Planning PR like a generic code-review PR.
  *Code:* `app/models/agent_run.rb` (`planning_run_for_pr`),
  `app/services/prompts/build_for_pr.rb` (`planning_pr_revision_section`).
  *Test:* `spec/services/prompts/build_for_pr_spec.rb`.

- [x] **LID-RUNS-005** — When `lid_planning` uses named plan docs, the system
  SHALL treat them as authored intent (not inferred): the prompt SHALL instruct
  the agent that decisions sourced from named plan docs map into HLD, LLD, and
  EARS as authored rationale and MUST NOT carry an `[inferred]` marker, while
  code-sourced rationale remains `[inferred]`. Queued-run prompt preparation
  SHALL include `plan_doc_source` alongside metadata plan docs.
  *Code:* `app/services/prompts/build_for_lid_planning.rb`,
  `app/temporal/activities/create_agent_run_activity.rb`.
  *Test:* `spec/services/prompts/build_for_lid_planning_spec.rb`,
  `spec/temporal/activities/create_agent_run_activity_spec.rb`.

- [x] **LID-RUNS-006** — External-agent entry points SHALL receive the same
  LID-aware prompt discipline and coherence reporting that native Paid agent
  runs already receive.
  *Code:* `app/services/interop/external_agent_lid_contract.rb`,
  `app/controllers/api/projects/external_agent_contracts_controller.rb`,
  `app/mcp/tools/get_project.rb`.
  *Tests:* `spec/requests/project_interoperability_spec.rb`,
  `spec/mcp/tools/get_project_spec.rb`.

- [x] **LID-RUNS-007** — A successful `lid_planning` run SHALL satisfy an
  explicit output contract beyond the prompt: it SHALL produce the required
  docs-only artifact set, validated separately for adoption (the project has no
  `lid_mode` — requires HLD, LLD(s), EARS specs, the `## LID` block, and
  `docs/arrows/index.yaml`) versus refinement (the project declares `lid_mode` —
  requires at least one LLD and its EARS specs). The run SHALL fail when the
  contract is not met. The prompt SHALL enumerate permitted paths and require
  adoption configuration in root `AGENTS.md` or `CLAUDE.md` under an exact
  `## LID` heading with Mode and Version bullets.
  *Code:* `app/services/lid/planning_contract.rb`,
  `app/temporal/activities/create_pull_request_activity.rb`.
  *Test:* `spec/services/lid/planning_contract_spec.rb`,
  `spec/temporal/activities/create_pull_request_activity_spec.rb`.

- [x] **LID-RUNS-014** — When producing a coherence report, the checker SHALL
  discover annotations, intent definitions and drift candidates in the current
  checkout, excluding nested checkouts with a `.git` file or directory while
  preserving each discovery scope's generated-directory behavior. It SHALL
  retain eligible tracked, untracked and ignored
  local source and current missing-reference findings, preserve binary and
  symlink exclusions, and support standalone reporting without requiring Git.
  *Code:* `bin/coherence-check.mjs`.
  *Tests:* `spec/services/lid/coherence_check_cli_spec.rb`,
  `spec/support/coherence_check_cases.mjs`.

- [x] **LID-RUNS-015** — When a coherence check runs with a resolvable target
  ref and integration base, it SHALL compare the set of spec IDs newly declared
  in the proposed head (including uncommitted working-tree changes) since the
  base against the set of IDs newly declared on the target tip since the same
  base, and SHALL report each intersection subject to LID-RUNS-016 as an independently allocated
  collision. The check SHALL use the current common ancestor, falling back
  to the recorded base only when shallow history prevents resolving it.
  When either the target ref or the base cannot be resolved, or
  when the effective merge target is not reachable from the container's
  `origin` remote (an upstream-mode project, whose PR base is the upstream
  repository's default branch rather than the fork's own, and whose
  container only ever clones the fork), the collision section SHALL be
  skipped with an advisory note rather than reported as a finding or a
  failure, or compared against the wrong tree.
  *Code:* `bin/coherence-check.mjs`,
  `app/services/lid/coherence_check.rb` (env wiring).
  *Test:* `spec/lib/coherence_check_script_spec.rb`,
  `spec/services/lid/coherence_check_spec.rb`.

- [x] **LID-RUNS-016** — The collision rule SHALL be structural: an ID
  declared at the common base SHALL NOT be reported as a collision when the
  head amends or leaves unchanged that existing claim, and a complete head claim
  byte-identical to the target's claim of the same ID, or a target tip
  already merged into the head, SHALL be treated as an adopted or reconciled
  claim rather than an independent allocation. Each reported collision SHALL
  cite the head and target declaration sites and the head's `@spec` code and
  test annotation sites, so the incoming claim and its Code/Test annotations
  are reconciled together. The rule SHALL NOT branch on spec text keywords or
  other semantic content judgments.
  *Code:* `bin/coherence-check.mjs`.
  *Test:* `spec/lib/coherence_check_script_spec.rb`.

- [x] **LID-RUNS-017** — When the textual integration of the proposed head
  with the target tip (computed via `git merge-tree` using the resolved
  integration base, with uncommitted
  and ignored working-tree state captured through a temporary index so the real
  index and working tree are not modified) would leave some (file, declaration-text)
  site occurring more often in the merged tree than at the base — including
  an exact copy of an existing declaration — the check SHALL report a
  duplicate declaration finding naming the ID, the merged-tree sites, and
  the base/head/target revisions. When merge simulation is unavailable, the
  check SHALL fall back to scanning the working tree and SHALL note the
  fallback.
  *Code:* `bin/coherence-check.mjs`.
  *Test:* `spec/lib/coherence_check_script_spec.rb`.

- [x] **LID-RUNS-018** — Collision and duplicate-declaration findings SHALL
  surface through the existing coherence soft-block contract — persisted on
  the agent run (including the compared base/head/target revision line and
  any advisory notes from a skipped or degraded sub-check, so a zero count
  is never mistaken for a verified absence), summarized in the report
  status, and rendered with their detail evidence in the PR body — and
  SHALL NOT introduce a new merge blocker, nor change the advisory status of
  unrelated coherence findings.
  *Code:* `app/services/lid/coherence_report.rb`,
  `app/services/lid/coherence_section.rb`.
  *Test:* `spec/services/lid/coherence_report_spec.rb`,
  `spec/services/lid/coherence_section_spec.rb`.

LID-RUNS-015 through LID-RUNS-018 only report coherence evidence. They do not
implement or change the proposed planning-approval policy below; in particular,
LID-RUNS-011 remains unchecked.

## Proposed planning approval policy

The following unchecked claims are planning intent under Accepted RDR-085,
tracked by
[#6158](https://github.com/viamin/paid/issues/6158). They do not assert shipped
behavior or authorize implementation before Final handoff.

- [ ] **LID-RUNS-008** — When a project configures planning approvals, the system
  SHALL keep the approval policy independent from Full/Scoped/disabled coverage,
  preserve existing coverage values, and default absent policy to stage approvals.
  It SHALL snapshot the effective policy and instruction revision for each planning
  lineage; a more permissive change SHALL NOT silently migrate in-flight work,
  and rollback SHALL preserve history and stop the next dependent boundary.
- [ ] **LID-RUNS-009** — While consolidated planning approval is effective, the
  agent SHALL draft linked HLD/LLD/EARS artifacts, edge audits, provisional
  decisions and verification strategy without routine intermediate approval stops,
  and SHALL request essential missing information or resolve contradictory
  constraints before relying on an invented answer. Consolidation SHALL require
  an owner-authorized, supported repository overlay for the applicable paths;
  missing, conflicting or unreadable instructions SHALL retain mandatory stops.
- [ ] **LID-RUNS-010** — Before implementation under consolidated planning
  approval, the system SHALL require authorized approval of the presented plan's
  exact artifact revision and scope, including its decision summary and links;
  pending, rejected or stale decisions SHALL NOT authorize continuation. The
  identity SHALL bind tenant/project/work scope, artifact and authored-source
  revisions, summary, required PR heads, policy and presentation generation.
  Decision commit SHALL atomically recheck authority, readiness and that identity;
  rejection SHALL return to drafting, duplicate commands SHALL be idempotent and
  concurrent responses SHALL have only one effective winner.
- [ ] **LID-RUNS-011** — When approved intent materially changes under consolidated
  planning approval, the system SHALL require approval of the changed plan revision
  before implementation continues and SHALL preserve prior decision history.
  Source drift SHALL invalidate dependent continuation until a revision-bound
  agent_harness assessment resolves materiality; unavailable, malformed or stale
  assessments SHALL remain unknown. Editorial correspondence SHALL NOT bypass
  independently required exact-head feature approval. Retries SHALL retain
  identity and revalidate current authority without reviving stale decisions.
- [ ] **LID-RUNS-012** — When exposing a project's planning approval policy, native
  UI and external-agent API/MCP contracts SHALL expose equivalent effective policy
  and decision state, distinguish coverage from approval timing, and honor
  reconciled repository instructions and existing authorization controls. All
  surfaces SHALL share readiness, package identity/generation, effective-policy
  reason and decision results through the existing approval capability; selecting
  planning approvals SHALL NOT migrate feature delivery policy.
- [ ] **LID-RUNS-013** — While consolidated planning approval is effective, the
  system SHALL preserve authored/inferred provenance, proposed/approved decision
  distinction, test-first execution, @spec linkage and coherence reporting, and
  SHALL NOT treat plan approval as RDR acceptance, expanded execution authority,
  merge approval or deployment approval.
