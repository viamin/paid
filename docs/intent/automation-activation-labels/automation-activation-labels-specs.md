# EARS Specs: Automation Activation Labels

> Testable claims for per-item additive automation activation labels.
> Status markers: `[ ]` active gap · `[x]` implemented · `[D]` deferred.

- [x] **AUTOMATION-ACTIVATION-001** — `Project`, `UserSetting`, and
  `TenantSetting` SHALL each persist an optional `feature_activation_labels`
  JSONB map whose effective value resolves project override → owner
  user-setting override → tenant override → built-in defaults, mirroring the
  existing `auto_pick_skip_labels` override chain. `nil` SHALL mean inherit; an
  empty hash SHALL mean an explicit override with no activation labels.
  *Code:* `app/models/concerns/feature_activation_labels.rb`,
  `app/models/project.rb`, `app/models/user_setting.rb`,
  `app/models/tenant_setting.rb`,
  `db/migrate/<ts>_add_feature_activation_labels_to_tenant_settings_user_settings_and_projects.rb`.
  *Test:* `spec/models/project_spec.rb`.

- [x] **AUTOMATION-ACTIVATION-002** — `Projects::EnsureStandardLabels` SHALL
  provision the resolved activation labels alongside the existing standard
  labels, under a new `kind: :activation`, creating missing labels and
  reconciling drift by configured name rather than hard-coded literal. When
  the `auto_pick` activation label resolves to `automation_label_name`, the
  label SHALL be provisioned exactly once (no cross-category collision).
  *Code:* `app/services/projects/ensure_standard_labels.rb`,
  `app/models/project.rb`.
  *Test:* `spec/services/projects/ensure_standard_labels_spec.rb`.

- [x] **AUTOMATION-ACTIVATION-003** — When a project-level automation setting
  is off, the corresponding issue or pull request activation label SHALL enable
  only that labeled work item for the scoped feature; when the project-level
  setting is already on, the activation label SHALL be a no-op and SHALL NOT
  convert the project into an allowlist. The issue-side activation path SHALL
  still require `automation_on_label_enabled`; with the label master switch
  off, activation labels SHALL NOT queue issue work. With `auto_scan_prs` on,
  the PR scan set SHALL remain limited to automation-labeled PRs.
  *Code:* `app/services/automation/feature_activation.rb`,
  `app/services/automation/label_policy.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/temporal/activities/scan_security_alerts_activity.rb`,
  `app/temporal/activities/evaluate_auto_release_activity.rb`,
  `app/jobs/auto_release_evaluation_job.rb`,
  `app/jobs/dependabot_auto_merge_job.rb`.
  *Test:* `spec/services/automation/issue_evaluator_spec.rb`,
  `spec/services/automation/feature_activation_spec.rb`,
  `spec/temporal/activities/detect_labels_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/scan_security_alerts_activity_spec.rb`,
  `spec/temporal/activities/evaluate_auto_release_activity_spec.rb`,
  `spec/jobs/auto_release_evaluation_job_spec.rb`.

- [x] **AUTOMATION-ACTIVATION-004** — Issue-scoped activation SHALL respect
  the existing subtractive skip labels first: if an issue carries any effective
  auto-pick skip label, activation labels (including `paid-in-full`) SHALL NOT
  queue work for that issue. A pull request's own synchronized pause SHALL prevent
  automatic scanning and defer unclaimed automatic PR repairs without replacing
  the run or resetting its queue age. Resuming the PR SHALL make the same queued
  repair eligible again. A paused source issue SHALL NOT pause a separate PR;
  explicit manual requests, already-queued reviews and executing workflow owners
  SHALL remain unaffected.
  Label-triggered automatic source-issue coding and implementation-preparation
  analysis SHALL honor terminal merged-PR and no-code eligibility at admission
  and dequeue, regardless of the auto-pick provenance flag or inherited manual
  queue priority. Terminal checks SHALL read current persisted no-code state,
  including changes recorded after an issue association was cached. Existing current partial-closeout exceptions SHALL use the
  shared eligibility decision; unknown acceptance alone SHALL NOT authorize
  replacement coding. Explicit manual runs, existing-PR repairs and scoped
  continuations SHALL retain their own admission paths. Acceptance audits SHALL
  remain report-only under their explicit continuation mode.
  Automatic authorization SHALL include repairs inheriting manual queue priority
  and follow-ups marked automatic. Pause confirmation and persisted column
  metadata SHALL describe this deferral contract.
  *Code:* `app/services/automation/feature_activation.rb`,
  `app/services/automation/label_policy.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/services/agent_runs/recheck_issue_eligibility.rb`,
  `app/helpers/application_helper.rb`,
  `db/migrate/20261209003710_update_paused_issue_contract_comment.rb`.
  *Test:* `spec/services/automation/issue_evaluator_closeout_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_label_closeout_spec.rb`,
  `spec/services/automation/feature_activation_spec.rb`,
  `spec/services/automation/issue_evaluator_spec.rb`,
  `spec/temporal/activities/detect_labels_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/helpers/application_helper_pause_toggle_spec.rb`.

- [x] **AUTOMATION-ACTIVATION-005** — Specific activation labels SHALL override
  the `paid-in-full` catchall for the same feature on the same work item. In
  particular, `paid-tdd-auto` SHALL override `paid-in-full`'s strict TDD
  default and select non-strict TDD instead.
  *Code:* `app/services/automation/feature_activation.rb`,
  `app/models/agent_run.rb`, `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Test:* `spec/services/automation/feature_activation_spec.rb`,
  `spec/models/agent_run_spec.rb`.

- [x] **AUTOMATION-ACTIVATION-006** — Every activation label SHALL be honored
  only when `Automation::LabelPolicy` confirms that a project-trusted GitHub
  user added that activating label to the issue or pull request. A trusted issue
  creator alone SHALL NOT authorize a newly added activation label.
  *Code:* `app/services/automation/feature_activation.rb`,
  `app/services/automation/label_policy.rb`.
  *Test:* `spec/services/automation/feature_activation_spec.rb`,
  `spec/services/automation/issue_evaluator_spec.rb`,
  `spec/temporal/activities/detect_labels_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.
