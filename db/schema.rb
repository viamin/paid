# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_30_181125) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "hstore"
  enable_extension "pg_catalog.plpgsql"
  enable_extension "pg_trgm"

  create_table "ab_test_assignments", force: :cascade do |t|
    t.bigint "ab_test_cohort_id"
    t.bigint "ab_test_id", null: false
    t.bigint "ab_test_variant_id", null: false
    t.bigint "agent_run_id", null: false
    t.datetime "created_at", null: false
    t.decimal "quality_score", precision: 5, scale: 4
    t.datetime "updated_at", null: false
    t.index ["ab_test_cohort_id"], name: "index_ab_test_assignments_on_ab_test_cohort_id"
    t.index ["ab_test_id", "agent_run_id"], name: "index_ab_test_assignments_unique", unique: true
    t.index ["ab_test_variant_id"], name: "index_ab_test_assignments_on_ab_test_variant_id"
    t.index ["agent_run_id"], name: "index_ab_test_assignments_on_agent_run_id"
  end

  create_table "ab_test_cohorts", force: :cascade do |t|
    t.bigint "ab_test_id", null: false
    t.bigint "ab_test_variant_id", null: false
    t.datetime "created_at", null: false
    t.datetime "enrolled_at", null: false
    t.bigint "issue_id", null: false
    t.datetime "observation_ends_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ab_test_id", "issue_id"], name: "index_ab_test_cohorts_on_ab_test_id_and_issue_id", unique: true
    t.index ["ab_test_id"], name: "index_ab_test_cohorts_on_ab_test_id"
    t.index ["ab_test_variant_id"], name: "index_ab_test_cohorts_on_ab_test_variant_id"
    t.index ["id", "ab_test_id", "ab_test_variant_id"], name: "idx_ab_cohorts_assignment_identity", unique: true
    t.index ["issue_id"], name: "index_ab_test_cohorts_on_issue_id"
  end

  create_table "ab_test_variants", force: :cascade do |t|
    t.bigint "ab_test_id", null: false
    t.decimal "avg_quality_score", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.boolean "is_control", default: false, null: false
    t.bigint "prompt_version_id", null: false
    t.bigint "repair_prompt_version_id"
    t.integer "sample_count", default: 0, null: false
    t.decimal "total_quality_score", precision: 10, scale: 4, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["ab_test_id", "is_control"], name: "index_ab_test_variants_on_test_and_control"
    t.index ["ab_test_id", "prompt_version_id"], name: "index_ab_test_variants_on_test_and_prompt_version", unique: true
    t.index ["ab_test_id"], name: "index_ab_test_variants_on_control_per_test", unique: true, where: "(is_control = true)"
    t.index ["id", "ab_test_id"], name: "idx_ab_variants_cohort_identity", unique: true
    t.index ["prompt_version_id"], name: "index_ab_test_variants_on_prompt_version_id"
    t.index ["repair_prompt_version_id"], name: "index_ab_test_variants_on_repair_prompt_version_id"
  end

  create_table "ab_tests", force: :cascade do |t|
    t.string "analysis_samples_key"
    t.string "assignment_unit", default: "agent_run", null: false
    t.jsonb "cached_analysis"
    t.datetime "completed_at"
    t.decimal "confidence_threshold", precision: 5, scale: 4, default: "0.95", null: false
    t.bigint "control_version_id", null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.string "idempotency_key"
    t.integer "min_samples_per_variant", default: 30, null: false
    t.string "name", limit: 255, null: false
    t.integer "observation_window_days", default: 14, null: false
    t.bigint "prompt_id", null: false
    t.datetime "started_at"
    t.string "status", limit: 50, default: "draft", null: false
    t.datetime "updated_at", null: false
    t.bigint "winner_variant_id"
    t.index ["control_version_id"], name: "index_ab_tests_on_control_version_id"
    t.index ["prompt_id", "idempotency_key"], name: "index_ab_tests_on_prompt_and_idempotency_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["prompt_id", "status"], name: "index_ab_tests_on_prompt_id_and_status"
    t.index ["prompt_id"], name: "index_ab_tests_one_running_per_prompt", unique: true, where: "((status)::text = 'running'::text)"
    t.index ["status"], name: "index_ab_tests_on_status"
    t.index ["winner_variant_id"], name: "index_ab_tests_on_winner_variant_id"
    t.check_constraint "assignment_unit::text = ANY (ARRAY['agent_run'::character varying::text, 'issue'::character varying::text])", name: "ab_tests_assignment_unit"
    t.check_constraint "observation_window_days >= 1 AND observation_window_days <= 90", name: "ab_tests_observation_window"
  end

  create_table "account_activity_events", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account whose administration history this event belongs to."
    t.string "action", null: false, comment: "Stable action key for the account administration event."
    t.bigint "actor_id", comment: "User who performed the action, when available."
    t.datetime "created_at", null: false
    t.jsonb "metadata", default: {}, null: false, comment: "Structured event details for UI rendering and audits."
    t.bigint "subject_id"
    t.string "subject_type", comment: "Polymorphic subject type affected by the action."
    t.datetime "updated_at", null: false
    t.index ["account_id", "created_at"], name: "index_account_activity_events_on_account_id_and_created_at"
    t.index ["actor_id"], name: "index_account_activity_events_on_actor_id"
    t.index ["subject_type", "subject_id"], name: "index_account_activity_events_on_subject_type_and_subject_id"
  end

  create_table "account_memberships", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "log_data"
    t.integer "role", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["account_id", "role"], name: "index_account_memberships_on_account_id_and_role"
    t.index ["user_id", "account_id"], name: "index_account_memberships_on_user_id_and_account_id", unique: true
  end

  create_table "accounts", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "deactivated_at"
    t.integer "default_max_tokens_per_run", default: 10000000, null: false
    t.jsonb "log_data"
    t.string "name", null: false
    t.datetime "onboarding_completed_at"
    t.string "plan", default: "trial", null: false
    t.bigint "platform_defect_project_id", comment: "Tenant-authorized repository for Paid control-plane defect filing."
    t.jsonb "remediation_policy", default: {}, null: false, comment: "Per-action self-heal remediation modes and thresholds for this account."
    t.datetime "scheduler_paused_at"
    t.string "seed_owner", comment: "Seed tool that owns this account (paid-journey); NULL for accounts not created by a seed tool."
    t.string "slug", null: false
    t.integer "status", default: 0, null: false
    t.datetime "suspended_at"
    t.datetime "trial_ends_at"
    t.datetime "updated_at", null: false
    t.index ["platform_defect_project_id"], name: "index_accounts_on_platform_defect_project_id"
    t.index ["slug"], name: "index_accounts_on_slug", unique: true
    t.index ["status"], name: "index_accounts_on_status"
  end

  create_table "agent_coordination_signals", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "parent_workflow_id", limit: 255, null: false
    t.jsonb "payload", default: {}, null: false
    t.string "signal_type", limit: 50, null: false
    t.bigint "source_agent_run_id", null: false
    t.bigint "target_agent_run_id"
    t.index ["parent_workflow_id", "signal_type"], name: "idx_coordination_signals_workflow_type"
    t.index ["source_agent_run_id"], name: "index_agent_coordination_signals_on_source_agent_run_id"
    t.index ["target_agent_run_id", "signal_type"], name: "idx_coordination_signals_target_type"
  end

  create_table "agent_images", comment: "Immutable registry of agent container images identified by (registry, repository, digest, architecture) and tracked through active/deprecated/blocked states for audit, scheduling, and rollback.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account that owns the image registry record. Image identity is scoped per account so different accounts can record the same upstream digest independently."
    t.string "architecture", default: "amd64", null: false, comment: "Target architecture of this image (amd64, arm64, 386, arm, ppc64le, s390x). The same digest on a different architecture is a separate image record."
    t.datetime "blocked_at", comment: "Timestamp the image was transitioned to blocked. Distinct from deprecated: blocked images cannot be scheduled even if they are still installed."
    t.text "blocked_reason", comment: "Free-text reason captured when the image was blocked (e.g. CVE identifier and severity)."
    t.datetime "built_at", null: false, comment: "Wall-clock time the image was built or pushed upstream, recorded by the build pipeline."
    t.datetime "created_at", null: false
    t.datetime "deprecated_at", comment: "Timestamp the image was transitioned to deprecated. Preserved for historical queries; not the same as blocked."
    t.text "deprecation_reason", comment: "Free-text reason captured when the image was deprecated (e.g. the successor image reference)."
    t.string "digest", null: false, comment: "Immutable content-addressed identity, accepted as sha256:<64-hex> or 64-hex characters. The digest is the production source of truth for what image runs."
    t.jsonb "log_data", comment: "Logidze change history for image lifecycle transitions and provenance/metadata edits."
    t.jsonb "metadata", default: {}, null: false, comment: "Extensible observability and operations metadata (build log URL, runbook link, signing identity). Mutable without affecting the image identity."
    t.string "name", null: false, comment: "Logical image profile name (e.g. base, elixir-node, ruby) used for ImageResolver / scheduling decisions."
    t.jsonb "provenance", default: {}, null: false, comment: "Build provenance such as the GitHub Actions run id, repository, ref, and commit SHA that produced the image. Mutable for late-arriving provenance updates."
    t.string "registry", default: "docker.io", null: false, comment: "OCI registry host the image was pulled from (docker.io, ghcr.io, registry.example.test). docker.io is the implicit default."
    t.string "repository", null: false, comment: "OCI repository path within the registry (e.g. paid-agent, paid-agent-extra, organization/paid-agent)."
    t.string "status", default: "active", null: false, comment: "Lifecycle state: active (schedulable), deprecated (still runnable but superseded), or blocked (excluded from future scheduling)."
    t.string "tag", null: false, comment: "Docker tag that produced this image (e.g. latest, ruby-3.3.0). Mutable on the registry but immutable once recorded against a digest."
    t.datetime "updated_at", null: false
    t.index ["account_id", "name", "architecture"], name: "idx_agent_images_profile_arch", comment: "Lookup index for scheduling and image-resolver queries that need the current image for a (profile, architecture) within an account."
    t.index ["account_id", "registry", "repository", "digest", "architecture"], name: "idx_agent_images_identity", unique: true, comment: "Uniqueness over the immutable content-addressed identity (account + registry + repository + digest + architecture)."
    t.index ["status"], name: "idx_agent_images_inactive", where: "((status)::text <> 'active'::text)", comment: "Partial index over non-active images so audit and rollback queries against deprecated/blocked rows stay fast as the active set grows."
  end

  create_table "agent_planning_holds", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id"
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false
    t.bigint "issue_id"
    t.string "label", default: "planning", null: false
    t.text "last_error"
    t.boolean "operator_override", default: false, null: false
    t.bigint "project_id", null: false
    t.text "reason"
    t.datetime "reconciled_at"
    t.jsonb "release_condition", default: {}, null: false
    t.integer "remote_issue_number", null: false
    t.string "status", default: "needs_review", null: false
    t.string "task_kind"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_agent_planning_holds_on_account_id"
    t.index ["agent_run_id"], name: "index_agent_planning_holds_on_agent_run_id"
    t.index ["issue_id", "label"], name: "index_agent_planning_holds_on_issue_id_and_label", unique: true
    t.index ["project_id", "remote_issue_number", "label"], name: "index_agent_planning_holds_on_remote_issue_and_label", unique: true
    t.index ["project_id", "status"], name: "index_agent_planning_holds_on_project_id_and_status"
  end

  create_table "agent_run_anomalies", comment: "Stores statistical outliers detected when an agent run metric deviates materially from the project's historical baseline.", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.string "anomaly_type", limit: 50, null: false, comment: "Direction of the deviation relative to baseline, such as high_value or low_value."
    t.float "baseline_mean", null: false, comment: "Historical mean for the metric from the project's baseline record."
    t.float "baseline_standard_deviation", null: false, comment: "Historical standard deviation for the metric from the project's baseline record."
    t.datetime "created_at", null: false
    t.float "deviation_factor", null: false, comment: "Number of baseline standard deviations between the observed value and the baseline mean."
    t.text "message", comment: "Human-readable explanation of why the run was flagged as anomalous."
    t.string "metric_name", limit: 50, null: false, comment: "Baseline-tracked metric that triggered the anomaly, such as duration_seconds or cost_cents."
    t.float "metric_value", null: false, comment: "Observed value for the anomalous metric on this agent run."
    t.bigint "project_id", null: false
    t.string "severity", limit: 20, null: false, comment: "Escalation level for the anomaly. Currently warning or critical."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "metric_name"], name: "index_agent_run_anomalies_on_agent_run_id_and_metric_name", unique: true
    t.index ["anomaly_type"], name: "index_agent_run_anomalies_on_anomaly_type"
    t.index ["project_id", "created_at"], name: "index_agent_run_anomalies_on_project_id_and_created_at"
  end

  create_table "agent_run_logs", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.text "content", null: false
    t.datetime "created_at", null: false
    t.string "log_type", limit: 50, null: false
    t.jsonb "metadata"
    t.index ["agent_run_id", "log_type"], name: "index_agent_run_logs_on_agent_run_id_and_log_type"
    t.index ["created_at"], name: "index_agent_run_logs_on_created_at"
  end

  create_table "agent_run_marketplace_entries", comment: "Marketplace entries attached to a specific agent run with rendered provider payloads", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.string "attachment_source", limit: 50, null: false, comment: "Whether the attachment came from manual selection, a team default, or automatic matching."
    t.datetime "created_at", null: false
    t.bigint "marketplace_entry_id", null: false
    t.bigint "marketplace_entry_version_id", null: false
    t.integer "position", default: 0, null: false
    t.string "rendered_format", limit: 100, default: "canonical_v1", null: false, comment: "Exact provider-facing format emitted for this run."
    t.jsonb "rendered_payload", default: {}, null: false, comment: "Resolved provider-facing payload snapshot used by this run."
    t.text "selection_reason"
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "attachment_source", "position"], name: "index_agent_run_marketplace_entries_on_run_source_position"
    t.index ["agent_run_id", "marketplace_entry_id"], name: "index_agent_run_marketplace_entries_unique_attachment", unique: true
    t.index ["marketplace_entry_id"], name: "index_agent_run_marketplace_entries_on_marketplace_entry_id"
    t.index ["marketplace_entry_version_id"], name: "idx_arm_entries_entry_ver"
  end

  create_table "agent_run_phases", comment: "Tracks the discrete lifecycle phases recorded for an agent run so setup, execution, post-processing, and cleanup can be timed and inspected.", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.datetime "created_at", null: false
    t.integer "duration_seconds", default: 0, null: false
    t.datetime "finished_at", null: false
    t.jsonb "metadata", default: {}, null: false, comment: "Structured phase-specific details captured for debugging or UI display."
    t.string "phase_group", limit: 50, null: false, comment: "High-level phase bucket: setup, prompt, agent, post, or cleanup."
    t.string "phase_key", limit: 100, null: false, comment: "Specific phase identifier such as create_agent_run, provision_container, run_agent, or create_pull_request."
    t.datetime "started_at", null: false
    t.string "status", limit: 50, default: "completed", null: false, comment: "Outcome for the recorded phase. Currently completed or failed."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "started_at"], name: "index_agent_run_phases_on_agent_run_id_and_started_at"
    t.index ["phase_group", "started_at"], name: "index_agent_run_phases_on_phase_group_and_started_at"
    t.index ["phase_key", "started_at"], name: "index_agent_run_phases_on_phase_key_and_started_at"
    t.check_constraint "duration_seconds >= 0", name: "agent_run_phases_duration_seconds_non_negative"
    t.check_constraint "finished_at >= started_at", name: "agent_run_phases_finished_at_after_started_at"
  end

  create_table "agent_run_resource_profiles", comment: "Learned memory usage rollups for agent runs across exact and fallback scopes.", force: :cascade do |t|
    t.bigint "account_id", comment: "Owning account for account/project-scoped profiles."
    t.boolean "capacity_blocked", default: false, null: false, comment: "True when the profile has hit the configured memory ceiling while still OOM-killing runs. Further limit growth is paused until Docker capacity or the ceiling increases."
    t.datetime "capacity_blocked_at", comment: "When the profile first transitioned into capacity_blocked. Nil while the profile remains unblocked."
    t.integer "consecutive_low_memory_samples", default: 0, null: false, comment: "Counter of consecutive successful samples where observed peak stayed well below the recommended limit. Required before any downward tuning, to prevent oscillation."
    t.datetime "created_at", null: false
    t.integer "downward_tuning_count", default: 0, null: false, comment: "Total number of times the profile has been downward-tuned. Useful for debugging anti-oscillation behavior."
    t.string "goal", comment: "Agent goal for runner-scoped profiles."
    t.datetime "last_oom_at", comment: "Timestamp of the most recent sampled OOM event."
    t.string "lookup_key", null: false, comment: "Deterministic unique key for one profile scope row."
    t.bigint "max_memory_bytes", default: 0, null: false, comment: "Maximum observed peak memory across sampled runs."
    t.integer "oom_count", default: 0, null: false, comment: "Number of sampled runs that showed container OOM evidence."
    t.bigint "p50_memory_bytes", default: 0, null: false, comment: "Median observed peak memory across sampled runs."
    t.bigint "p95_memory_bytes", default: 0, null: false, comment: "95th percentile observed peak memory across sampled runs."
    t.string "profile_level", null: false, comment: "Profile scope: specific, runner_goal, project, account, or global."
    t.bigint "project_id", comment: "Project for exact or project-level profiles."
    t.bigint "recommended_memory_limit_bytes", default: 0, null: false, comment: "Learned memory limit recommendation derived from observed peaks and OOMs."
    t.string "runner_key", comment: "Normalized runner key for runner-scoped profiles."
    t.integer "sample_count", default: 0, null: false, comment: "Number of terminal runs contributing a memory sample."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_agent_run_resource_profiles_on_account_id"
    t.index ["lookup_key"], name: "index_agent_run_resource_profiles_on_lookup_key", unique: true
    t.index ["profile_level", "sample_count"], name: "idx_on_profile_level_sample_count_92a9d20505"
    t.index ["project_id"], name: "index_agent_run_resource_profiles_on_project_id"
    t.index ["runner_key", "goal"], name: "index_agent_run_resource_profiles_on_runner_key_and_goal", where: "((runner_key IS NOT NULL) AND (goal IS NOT NULL))"
  end

  create_table "agent_run_session_summaries", comment: "Synthesized session-summary knowledge observations captured after selected agent runs.", force: :cascade do |t|
    t.bigint "agent_run_id", null: false, comment: "Agent run this summary was synthesized from."
    t.jsonb "assumptions", default: [], null: false, comment: "Assumptions the agent made when information was incomplete."
    t.bigint "change_intent_id", comment: "Change Intent Record created when this observation was promoted."
    t.datetime "created_at", null: false
    t.jsonb "decisions", default: [], null: false, comment: "Decisions the agent made and why."
    t.jsonb "failures", default: [], null: false, comment: "Approaches that were tried and failed, or errors encountered."
    t.jsonb "files_touched", default: [], null: false, comment: "File paths created, modified, or investigated."
    t.jsonb "follow_ups", default: [], null: false, comment: "Follow-up work identified but not completed in this run."
    t.datetime "generated_at", comment: "When the LLM synthesis that produced this summary completed."
    t.bigint "issue_id", comment: "Issue the agent run worked on, when applicable."
    t.jsonb "learnings", default: [], null: false, comment: "Reusable insights about the repository or codebase."
    t.bigint "project_id", null: false, comment: "Project the summarized agent run belongs to."
    t.datetime "promoted_at", comment: "When this observation was promoted to a durable Change Intent Record."
    t.bigint "promoted_by_id", comment: "User who promoted this observation, when applicable."
    t.integer "pull_request_number", comment: "Pull request number produced or updated by the run, when applicable."
    t.string "pull_request_url", comment: "Pull request URL produced or updated by the run, when applicable."
    t.string "status", limit: 50, default: "observation", null: false, comment: "Lifecycle state: observation (raw capture) or promoted (accepted into durable intent)."
    t.text "summary", null: false, comment: "Narrative summary of what happened during the agent run."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_agent_run_session_summaries_on_agent_run_id", unique: true
    t.index ["change_intent_id"], name: "index_agent_run_session_summaries_on_change_intent_id"
    t.index ["issue_id"], name: "index_agent_run_session_summaries_on_issue_id"
    t.index ["project_id", "created_at"], name: "index_agent_run_session_summaries_on_project_id_and_created_at"
    t.index ["project_id", "status"], name: "index_agent_run_session_summaries_on_project_id_and_status"
    t.index ["promoted_by_id"], name: "index_agent_run_session_summaries_on_promoted_by_id"
  end

  create_table "agent_runs", force: :cascade do |t|
    t.string "adoption_mode_snapshot", comment: "Project adoption mode captured when an external execution was ingested."
    t.string "agent_type", limit: 50, null: false
    t.string "approved_design_revision", comment: "Approved feature design revision that admitted this implementation run."
    t.string "auth_provider", limit: 50
    t.jsonb "authority_grants", default: {}, null: false, comment: "Secret-free execution authority grant snapshot for the run"
    t.boolean "auto_pick", default: false, null: false
    t.float "avg_cpu_percent"
    t.decimal "avg_memory_bytes", precision: 20, scale: 4
    t.string "base_commit_sha", limit: 40
    t.integer "billed_duration_seconds", default: 0, null: false, comment: "Cloud-billed lifetime of the run's resource (provisioned_at → terminated_at). Mirrors ExecutionUsage#billed_duration_seconds."
    t.bigint "blocked_by_issue_ids", default: [], comment: "IDs of issues/PRs that block the created issue from being picked up for work.", array: true
    t.string "branch_name", limit: 255
    t.string "closeout_criterion_key", comment: "Reviewed criterion bound to this synthetic closeout verification run."
    t.string "closeout_environment", comment: "Reviewed live environment class bound to a closeout verification run."
    t.bigint "closeout_mapping_id", comment: "Reviewed staged-closeout mapping revision admitted for this synthetic verification run."
    t.bigint "closeout_measurement_attempt_id", comment: "Trusted measurement attempt attached to a live-target closeout verification run."
    t.string "closeout_receipt_digest", comment: "Execution-time digest binding the retained closeout verification receipt."
    t.string "closeout_recipe_digest", comment: "Reviewed recipe digest bound to this synthetic closeout verification run."
    t.string "closeout_recipe_version", comment: "Reviewed recipe version bound to this synthetic closeout verification run."
    t.string "closeout_target_revision", comment: "Confirmed environment signal revision bound to a live-target verification run."
    t.integer "closeout_verification_generation", default: 0, null: false, comment: "Zero-based reviewed retry generation; terminal verification runs are never restarted."
    t.datetime "completed_at"
    t.jsonb "confidence_delivery_snapshot", default: {}, null: false, comment: "Immutable confidence-delivery scope, evidence, thresholds, and merged-design baseline admitted for this run."
    t.bigint "configuration_bundle_id", comment: "Configuration bundle assigned to the run before execution."
    t.string "configuration_bundle_selection_context", comment: "Primary optimization context used for bundle routing, such as task or project."
    t.string "configuration_bundle_selection_mode", comment: "Whether configuration bundle routing favored exploitative or exploratory selection for this run."
    t.string "container_host", limit: 64, default: "local", comment: "Container backend host identifier used to provision and reconnect to this run's container."
    t.string "container_id", limit: 128
    t.integer "container_metrics_count", default: 0, null: false
    t.datetime "container_retained_until"
    t.bigint "continuation_request_id", comment: "The scoped continuation authorization this run executes, if any."
    t.integer "cost_cents", default: 0
    t.boolean "count_toward_draft_review_round", default: false, null: false
    t.datetime "created_at", null: false
    t.integer "created_issue_number"
    t.string "created_issue_url", limit: 500
    t.jsonb "cross_repo_issues", default: []
    t.text "custom_prompt"
    t.datetime "dependency_bottleneck_priority_requested_at", comment: "Current synced dependency evidence that this fresh coding run unblocks active delivery; cleared when the evidence is stale."
    t.string "diagnosis_issue_url", limit: 500
    t.string "diagnosis_status", limit: 50
    t.integer "duration_seconds"
    t.text "error_message"
    t.string "execution_origin", default: "paid_native", null: false, comment: "Whether the run executed inside Paid or was ingested from an external toolchain."
    t.integer "expected_draft_review_count"
    t.string "expected_remote_head_sha", limit: 40, comment: "Immutable PR branch tip captured at checkout admission; the --force-with-lease baseline a publish is entitled to overwrite until superseded by this run's own verified result_commit_sha."
    t.jsonb "external_metadata", default: {}, null: false, comment: "Structured metadata captured from external execution and migration workflows."
    t.string "external_run_key", comment: "Stable external run identifier used for idempotent ingestion."
    t.string "external_source_key", comment: "External system that executed the run, such as github_copilot, cursor, devin, factory, or internal_agent_workflows."
    t.string "final_runner", limit: 50
    t.string "focus", limit: 50, default: "general", null: false, comment: "Focused run intent derived from the highest-priority PR trigger or assigned workflow context."
    t.boolean "git_credential_fallback_active", default: false, null: false, comment: "Transient flag set by Containers::GitOperations only while retrying a push with the project's git_push_fallback_token PAT. The git-credentials proxy serves the fallback PAT (instead of the App installation token) while this is true, then it is cleared. Not part of run history/state."
    t.string "goal", limit: 50, default: "create_pr", null: false
    t.jsonb "guardrail_context"
    t.string "guardrail_violation_type", limit: 50
    t.integer "infra_cost_cents", default: 0, null: false, comment: "Estimated (or provider-reported) infrastructure cost for the run. Mirrors ExecutionUsage#infra_cost_cents so per-run queries avoid joining the usage table."
    t.bigint "initiating_user_id", comment: "User who explicitly initiated the run; null for system-triggered runs."
    t.bigint "issue_id"
    t.integer "iterations", default: 0
    t.text "maintenance_guidance", comment: "Free-text user guidance captured verbatim when the maintenance run started."
    t.jsonb "maintenance_limits", comment: "Effective cost/time limits snapshotted when the maintenance run started."
    t.string "maintenance_objective", limit: 100, comment: "Recipe key for maintenance runs; nil for a free-text user question."
    t.string "maintenance_pinned_revision", limit: 255, comment: "Requested repository revision reference pinned at maintenance run start; the cloned SHA lands in base_commit_sha."
    t.string "maintenance_recipe_version", limit: 50, comment: "Effective recipe version snapshotted when the maintenance run started."
    t.text "maintenance_scope", comment: "Verbatim user-named scope (paths/symbols or free-form target) for maintenance runs; nil means broad scope."
    t.string "maintenance_scope_kind", limit: 10, comment: "Explicit scope classification recorded at maintenance run start: named or broad."
    t.string "maintenance_type", limit: 100, comment: "Raw optimization catalog type selected at maintenance-run start; unmapped values are retained."
    t.jsonb "mcp_provisioned_servers", default: {}, null: false, comment: "Materialized MCP server specs (stdio_servers + url_servers) produced by provisioning"
    t.jsonb "mcp_server_snapshot", default: [], null: false
    t.jsonb "mcp_sidecar_container_ids", default: [], null: false, comment: "Docker container IDs of MCP sidecar containers provisioned for this run"
    t.datetime "operator_coding_priority_requested_at", comment: "Explicit operator scheduling request for an existing coding retry; execution authority remains unchanged."
    t.datetime "operator_first_implementation_priority_requested_at", comment: "Explicit operator scheduling request for an existing automatic first implementation; execution authority remains unchanged."
    t.datetime "operator_priority_requested_at", comment: "Explicit operator scheduling request for an existing audit; original execution authority remains unchanged."
    t.bigint "originating_audit_run_id"
    t.string "parent_workflow_id", limit: 255
    t.datetime "paused_at"
    t.float "peak_cpu_percent"
    t.bigint "peak_memory_bytes"
    t.string "plan_doc_source", limit: 1000, comment: "User-named plan document (RDR/ADR/design doc path or URL) the lid_planning run treats as authored intent. Only set for lid_planning runs."
    t.datetime "pr_identity_recovery_attempted_at", comment: "Last successful GitHub lookup that found zero or ambiguous open PRs for the run branch."
    t.string "priority_tier", limit: 10
    t.bigint "project_id", null: false
    t.bigint "prompt_version_id"
    t.timestamptz "provisioning_started_at", comment: "When queue admission started provisioning this attempt for provisioning-rate enforcement."
    t.string "proxy_token", limit: 64
    t.integer "pull_request_number"
    t.string "pull_request_url", limit: 500
    t.datetime "queue_entered_at", comment: "Most recent time this run entered queued status so queue latency metrics reflect the current queue episode."
    t.datetime "rate_limited_until"
    t.jsonb "reconciliation", default: {}, null: false, comment: "Durable replay state for partial PR closeout gap reconciliation."
    t.string "requested_model", comment: "Explicit per-run model request; distinct from selected and executed models"
    t.string "requested_model_source", default: "automatic", null: false, comment: "Whether the run model request was automatic or explicitly authorized"
    t.string "result_commit_sha", limit: 40
    t.string "review_depth_snapshot", limit: 32, default: "balanced", null: false, comment: "Effective review_depth preset snapshotted at run creation. Focused/Balanced/Thorough."
    t.jsonb "review_execution_diagnostics", default: {}, null: false, comment: "Sanitized review execution receipt: selected route, terminal agent result, publication attempt and proxy/upstream outcome. Retained after cleanup to diagnose missing review publication (#5396)."
    t.datetime "review_posted_at"
    t.jsonb "review_proxy_diagnostics", default: {}, null: false, comment: "Latest known outcome of the review-creation proxy POST for this run (outcome: attempted/timeout/connection_failed/upstream_error/succeeded, plus http_status/error_class/error_message/recorded_at when available). Lets CompleteReviewGoalActivity explain review-goal failures without raw log inspection (#2779). Not part of run history/state."
    t.string "review_url", limit: 500
    t.string "runner_backend", limit: 64, comment: "Execution runner/backend key copied from the run's ExecutionUsage for cheap aggregation. Mirrors the per-host rate key (e.g. local, fly_machine)."
    t.jsonb "runner_handle", comment: "Persisted ExecutionRunners::RunnerHandle for recovery after worker restart/failover (RDR-054). Populated from container_id during migration; stored alongside (not replacing) container_id."
    t.bigint "runner_id"
    t.integer "runner_switches", default: 0, null: false
    t.jsonb "runners_attempted", default: [], null: false
    t.jsonb "screenshot_hints", default: {}, null: false, comment: "Per-route screenshot hints derived from the agent's change (route name => {summary, selector}). Used to scope and annotate UI screenshots to what the agent actually changed."
    t.jsonb "service_container_ids", default: []
    t.jsonb "service_environment", default: {}
    t.integer "source_pull_request_number"
    t.integer "stale_requeue_count", default: 0, null: false
    t.integer "stale_skip_count", default: 0, null: false
    t.datetime "started_at"
    t.string "status", limit: 50, default: "queued", null: false
    t.jsonb "streaming_turns_data", default: [], null: false, comment: "Per-turn metrics from streaming JSONL events (turn number, tokens, duration)"
    t.boolean "synthetic", default: false, null: false, comment: "Operational-only run that reuses the agent-run lifecycle to drive infrastructure (e.g. live-preview provisioning) but never executes a real agent or produces a PR/issue/review artifact. Excluded from user-facing run history and totals. Keyed off this flag rather than agent_type because internal_agent is shared with legitimate externally-ingested runs."
    t.string "tdd_phase", comment: "RDR-056 TDD phase governing this run's write guard: test_writing | test_fixing | refactor | null (not TDD-governed)"
    t.boolean "tdd_returned_to_test_review", default: false, null: false, comment: "RDR-056: true once this test_fixing run has reset the PR to test review, permitting it to alter tests"
    t.string "temporal_run_id", limit: 255
    t.string "temporal_workflow_id", limit: 255
    t.string "token_limit_status", limit: 50
    t.integer "tokens_input", default: 0
    t.integer "tokens_output", default: 0
    t.jsonb "tool_sidecar_container_ids", default: [], null: false, comment: "Docker container IDs of marketplace tool sidecars provisioned for this run"
    t.jsonb "tool_sidecar_endpoints", default: [], null: false, comment: "Run-scoped endpoint manifest for provisioned marketplace tool sidecars"
    t.jsonb "tool_sidecar_snapshot", default: [], null: false, comment: "Marketplace tool sidecar definitions snapshotted when the run attaches entries"
    t.string "trigger_type", limit: 50, default: "automatic", null: false
    t.integer "turns_completed", default: 0, null: false, comment: "Number of agent turns completed, tracked via streaming JSONL progress events"
    t.string "unpublished_result_commit_sha", limit: 40, comment: "Local commit retained when publication is rejected; distinct from the last successfully published result_commit_sha."
    t.datetime "updated_at", null: false
    t.jsonb "verification_result", default: {}, null: false, comment: "Persisted interactive self-verification outcome and related artifacts for verification-enabled agent runs."
    t.bigint "work_item_id"
    t.string "worktree_path", limit: 500
    t.index "status, COALESCE(completed_at, updated_at)", name: "index_agent_runs_on_status_terminal_timestamp"
    t.index ["approved_design_revision"], name: "index_agent_runs_on_approved_design_revision"
    t.index ["closeout_measurement_attempt_id"], name: "index_agent_runs_on_closeout_measurement_attempt_id"
    t.index ["configuration_bundle_id"], name: "index_agent_runs_on_configuration_bundle_id"
    t.index ["continuation_request_id"], name: "index_agent_runs_on_continuation_request_id", where: "(continuation_request_id IS NOT NULL)"
    t.index ["created_at"], name: "index_agent_runs_on_created_at"
    t.index ["execution_origin"], name: "index_agent_runs_on_execution_origin"
    t.index ["focus"], name: "index_agent_runs_on_focus"
    t.index ["guardrail_violation_type"], name: "index_agent_runs_on_guardrail_violation_type", where: "(guardrail_violation_type IS NOT NULL)"
    t.index ["id", "project_id"], name: "idx_agent_runs_execution_owner_identity", unique: true
    t.index ["initiating_user_id"], name: "index_agent_runs_on_initiating_user_id"
    t.index ["issue_id"], name: "index_agent_runs_on_issue_id"
    t.index ["originating_audit_run_id"], name: "index_agent_runs_on_originating_audit_run_id"
    t.index ["parent_workflow_id"], name: "index_agent_runs_on_parent_workflow_id"
    t.index ["project_id", "created_at"], name: "idx_agent_runs_project_created_at_desc", order: { created_at: :desc }
    t.index ["project_id", "external_source_key", "external_run_key"], name: "idx_agent_runs_external_dedup", unique: true, where: "(external_run_key IS NOT NULL)"
    t.index ["project_id", "goal", "status"], name: "index_agent_runs_cycle_analysis_lookup"
    t.index ["project_id", "goal"], name: "index_agent_runs_on_project_and_maintenance_goal", where: "((goal)::text = 'maintenance'::text)"
    t.index ["project_id", "issue_id", "closeout_criterion_key", "closeout_recipe_version", "closeout_environment", "closeout_target_revision", "closeout_verification_generation"], name: "index_agent_runs_live_closeout_verification_attempt_identity", unique: true, where: "(((goal)::text = 'closeout_verification'::text) AND (closeout_target_revision IS NOT NULL))"
    t.index ["project_id", "issue_id", "goal"], name: "idx_agent_runs_unique_active_issue", unique: true, where: "((issue_id IS NOT NULL) AND ((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('pending'::character varying)::text, ('running'::character varying)::text, ('paused'::character varying)::text, ('waiting_recovery'::character varying)::text])) AND ((goal)::text <> 'closeout_verification'::text))"
    t.index ["project_id", "issue_id", "id"], name: "idx_agent_runs_dependency_bottleneck_candidates", where: "(((status)::text = 'queued'::text) AND (temporal_workflow_id IS NULL) AND (synthetic = false) AND ((trigger_type)::text = 'automatic'::text) AND ((goal)::text = 'create_pr'::text) AND (auto_pick = true) AND (source_pull_request_number IS NULL) AND (continuation_request_id IS NULL) AND (issue_id IS NOT NULL))"
    t.index ["project_id", "issue_id", "source_pull_request_number", "base_commit_sha", "closeout_mapping_id", "closeout_verification_generation"], name: "index_agent_runs_closeout_verification_attempt_identity", unique: true, where: "((goal)::text = 'closeout_verification'::text)"
    t.index ["project_id", "source_pull_request_number", "goal"], name: "idx_agent_runs_unique_active_pr", unique: true, where: "((source_pull_request_number IS NOT NULL) AND ((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('pending'::character varying)::text, ('running'::character varying)::text, ('paused'::character varying)::text, ('waiting_recovery'::character varying)::text])) AND ((goal)::text <> 'closeout_verification'::text))"
    t.index ["project_id", "source_pull_request_number", "status"], name: "idx_agent_runs_review_feedback_lookup"
    t.index ["project_id", "status", "completed_at"], name: "index_agent_runs_on_project_status_completed_at"
    t.index ["project_id", "status", "created_at"], name: "idx_agent_runs_project_status_created_at_desc", order: { created_at: :desc }
    t.index ["project_id"], name: "idx_agent_runs_unique_active_bootstrap_readiness", unique: true, where: "(((goal)::text = 'bootstrap_readiness'::text) AND ((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('running'::character varying)::text, ('paused'::character varying)::text, ('rate_limited'::character varying)::text])))"
    t.index ["project_id"], name: "idx_agent_runs_unique_active_lid_planning", unique: true, where: "(((goal)::text = 'lid_planning'::text) AND ((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('rate_limited'::character varying)::text, ('running'::character varying)::text, ('paused'::character varying)::text])))"
    t.index ["prompt_version_id"], name: "index_agent_runs_on_prompt_version_id"
    t.index ["provisioning_started_at"], name: "index_agent_runs_on_provisioning_started_at", where: "(provisioning_started_at IS NOT NULL)"
    t.index ["proxy_token"], name: "index_agent_runs_on_proxy_token", unique: true
    t.index ["runner_id"], name: "index_agent_runs_on_runner_id"
    t.index ["status", "completed_at"], name: "index_agent_runs_on_status_completed_at"
    t.index ["temporal_workflow_id"], name: "index_agent_runs_on_temporal_workflow_id"
    t.index ["work_item_id"], name: "index_agent_runs_on_work_item_id"
  end

  create_table "api_usage_attempts", comment: "Idempotent accounting reports for individual API provider requests.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "actor_id"
    t.bigint "agent_run_id"
    t.string "attempt_id", limit: 255, null: false, comment: "Harness-generated stable physical request identity."
    t.integer "cache_read_tokens", comment: "Provider-reported cached input tokens, when available."
    t.integer "cache_write_tokens", comment: "Provider-reported cache creation tokens, when available."
    t.bigint "chat_message_id"
    t.bigint "chat_session_id"
    t.datetime "created_at", null: false
    t.datetime "finished_at", null: false
    t.integer "input_tokens", comment: "Nil means the provider did not report input usage."
    t.string "llm_model", limit: 100
    t.jsonb "metadata", default: {}, null: false
    t.integer "ordinal", null: false, comment: "Harness retry ordinal within the logical request."
    t.integer "output_tokens", comment: "Nil means the provider did not report output usage."
    t.string "pricing_source", limit: 30, default: "unknown", null: false
    t.bigint "project_id"
    t.string "provider", limit: 100, null: false
    t.decimal "provider_cost_amount", precision: 20, scale: 8, comment: "Raw provider charge in provider_currency."
    t.string "provider_currency", limit: 3, comment: "ISO 4217 currency for the raw provider charge."
    t.datetime "provider_priced_at", comment: "Provider or historical-pricing timestamp."
    t.bigint "runner_id"
    t.datetime "started_at", null: false
    t.string "status", limit: 20, null: false
    t.bigint "token_usage_id"
    t.datetime "updated_at", null: false
    t.index ["account_id", "created_at"], name: "idx_api_usage_attempts_account_created"
    t.index ["actor_id"], name: "index_api_usage_attempts_on_actor_id"
    t.index ["agent_run_id"], name: "index_api_usage_attempts_on_agent_run_id"
    t.index ["attempt_id"], name: "idx_api_usage_attempts_idempotency", unique: true
    t.index ["chat_message_id"], name: "index_api_usage_attempts_on_chat_message_id"
    t.index ["chat_session_id"], name: "index_api_usage_attempts_on_chat_session_id"
    t.index ["project_id", "created_at"], name: "idx_api_usage_attempts_project_created"
    t.index ["runner_id"], name: "index_api_usage_attempts_on_runner_id"
    t.index ["token_usage_id"], name: "index_api_usage_attempts_on_token_usage_id"
    t.check_constraint "((agent_run_id IS NOT NULL)::integer + (chat_session_id IS NOT NULL)::integer) = 1", name: "api_usage_attempts_exactly_one_owner"
    t.check_constraint "cache_read_tokens IS NULL OR cache_read_tokens >= 0", name: "api_usage_attempts_cache_read_tokens_nonnegative"
    t.check_constraint "cache_write_tokens IS NULL OR cache_write_tokens >= 0", name: "api_usage_attempts_cache_write_tokens_nonnegative"
    t.check_constraint "input_tokens IS NULL OR input_tokens >= 0", name: "api_usage_attempts_input_tokens_nonnegative"
    t.check_constraint "output_tokens IS NULL OR output_tokens >= 0", name: "api_usage_attempts_output_tokens_nonnegative"
  end

  create_table "apple_verification_artifacts", comment: "Protected Apple verification result artifacts.", force: :cascade do |t|
    t.bigint "apple_verification_attempt_id", null: false
    t.string "content_type"
    t.datetime "created_at", null: false
    t.datetime "expires_at"
    t.string "kind", null: false
    t.jsonb "metadata", default: {}, null: false
    t.string "storage_key", null: false
    t.datetime "updated_at", null: false
    t.index ["apple_verification_attempt_id", "kind"], name: "idx_on_apple_verification_attempt_id_kind_82be1ab43b"
  end

  create_table "apple_verification_attempts", comment: "Apple verification attempt lifecycle and source provenance.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "admission_reserved_at", comment: "Time the scheduler reserved the Apple worker slot for this attempt."
    t.bigint "agent_run_id"
    t.bigint "apple_verification_workflow_revision_id", null: false
    t.bigint "apple_worker_profile_id", null: false
    t.datetime "bundle_retained_until", comment: "Deadline until which the workspace bundle binary is retained; null when no bundle was created."
    t.string "commit_sha"
    t.datetime "container_retained_until", comment: "Deadline until which a failed Apple VM is retained before destroy; null when destroyed promptly or never retained."
    t.datetime "created_at", null: false
    t.string "failure_classification"
    t.datetime "finished_at"
    t.string "lifecycle_gate", null: false
    t.bigint "project_id", null: false
    t.datetime "queue_entered_at", comment: "Time an Apple verification attempt entered the fair admission queue."
    t.string "requested_capture", comment: "Declared capture selected for this attempt; null for full workflow verification."
    t.integer "retry_number", default: 0, null: false
    t.bigint "retry_of_attempt_id", comment: "Terminal attempt this queued retry reruns."
    t.string "source_digest", null: false
    t.datetime "started_at"
    t.string "status", default: "queued", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_apple_verification_attempts_on_account_id"
    t.index ["agent_run_id"], name: "idx_apple_attempts_one_active_per_run", unique: true, where: "((agent_run_id IS NOT NULL) AND ((status)::text <> ALL (ARRAY[('succeeded'::character varying)::text, ('failed'::character varying)::text, ('cancelled'::character varying)::text, ('timed_out'::character varying)::text, ('unavailable'::character varying)::text])))"
    t.index ["agent_run_id"], name: "index_apple_verification_attempts_on_agent_run_id"
    t.index ["apple_verification_workflow_revision_id"], name: "idx_on_apple_verification_workflow_revision_id_af6c72353a"
    t.index ["apple_worker_profile_id"], name: "index_apple_verification_attempts_on_apple_worker_profile_id"
    t.index ["bundle_retained_until"], name: "idx_apple_attempts_bundle_retained_until", where: "(bundle_retained_until IS NOT NULL)"
    t.index ["container_retained_until"], name: "idx_apple_attempts_container_retained_until", where: "(container_retained_until IS NOT NULL)"
    t.index ["project_id", "status", "created_at"], name: "idx_apple_attempts_project_status_created"
    t.index ["retry_of_attempt_id"], name: "idx_apple_attempts_one_retry_per_source", unique: true
    t.index ["status", "queue_entered_at", "id"], name: "idx_apple_attempts_fair_queue"
    t.check_constraint "lifecycle_gate::text = ANY (ARRAY['agent_iteration'::character varying::text, 'completion_verification'::character varying::text, 'pull_request_verification'::character varying::text])", name: "chk_apple_attempts_gate"
    t.check_constraint "retry_number >= 0", name: "chk_apple_attempts_retry_nonnegative"
    t.check_constraint "status::text = ANY (ARRAY['queued'::character varying::text, 'provisioning'::character varying::text, 'running'::character varying::text, 'succeeded'::character varying::text, 'failed'::character varying::text, 'cancelled'::character varying::text, 'timed_out'::character varying::text, 'unavailable'::character varying::text])", name: "chk_apple_attempts_status"
  end

  create_table "apple_verification_images", comment: "Operator-published immutable macOS guest images for Apple verification.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account whose operator-approved worker catalog contains this image."
    t.datetime "created_at", null: false
    t.datetime "deprecated_at", comment: "Time the image was deprecated."
    t.text "deprecation_reason", comment: "Reason and migration guidance for deprecation or retirement."
    t.string "digest", null: false, comment: "Immutable sha256 content digest of the macOS VM image."
    t.jsonb "gui_account", default: {}, null: false, comment: "Dedicated verification-account security posture."
    t.jsonb "log_data", comment: "Logidze change history for Apple verification image lifecycle transitions."
    t.string "name", null: false, comment: "Operator-visible logical worker profile name."
    t.jsonb "network_capability", default: {}, null: false, comment: "Guest network mechanism and policy-enforcement declaration."
    t.datetime "promoted_at", comment: "Time a smoke-tested candidate was promoted."
    t.jsonb "provenance", default: {}, null: false, comment: "Non-secret operator build provenance and runbook references."
    t.jsonb "resources", default: {}, null: false, comment: "Approved guest CPU, memory, and disk envelope."
    t.datetime "retirement_at", comment: "Scheduled or completed retirement time."
    t.text "revocation_reason", comment: "Security or operational reason for immediate revocation."
    t.datetime "revoked_at", comment: "Time an operator immediately revoked the image."
    t.jsonb "smoke_test", default: {}, null: false, comment: "Isolation and toolchain smoke-test result used for promotion."
    t.string "status", default: "candidate", null: false, comment: "candidate, active, deprecated, retired, or revoked; only active images accept new work."
    t.jsonb "toolchain", default: {}, null: false, comment: "macOS, Xcode, SDK, Simulator runtime, and executor versions."
    t.datetime "updated_at", null: false
    t.index ["account_id", "digest"], name: "idx_apple_verification_images_identity", unique: true
    t.index ["account_id", "name", "status"], name: "idx_apple_verification_images_catalog"
  end

  create_table "apple_verification_waivers", comment: "One-attempt administrator waivers for required Apple verification checks.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "apple_verification_attempt_id", null: false
    t.bigint "apple_verification_workflow_revision_id", null: false
    t.jsonb "check_ids", default: [], null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.datetime "expires_at", null: false
    t.string "lifecycle_gate", null: false
    t.bigint "project_id", null: false
    t.text "reason", null: false
    t.string "source_digest", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_apple_verification_waivers_on_account_id"
    t.index ["apple_verification_attempt_id"], name: "idx_on_apple_verification_attempt_id_5c22a16122", unique: true
    t.index ["apple_verification_workflow_revision_id"], name: "idx_on_apple_verification_workflow_revision_id_12adb79e42"
    t.index ["created_by_id"], name: "index_apple_verification_waivers_on_created_by_id"
    t.index ["project_id"], name: "index_apple_verification_waivers_on_project_id"
    t.check_constraint "lifecycle_gate::text = ANY (ARRAY['agent_iteration'::character varying::text, 'completion_verification'::character varying::text, 'pull_request_verification'::character varying::text])", name: "chk_apple_waivers_gate"
  end

  create_table "apple_verification_worker_healths", comment: "Persistent scheduling health and quarantine state for Apple verification workers.", force: :cascade do |t|
    t.bigint "apple_worker_profile_id", null: false, comment: "Worker profile whose scheduler health this row tracks."
    t.integer "consecutive_failures", default: 0, null: false, comment: "Consecutive infrastructure health failures observed by the scheduler."
    t.datetime "created_at", null: false
    t.datetime "isolation_smoke_tested_at", comment: "Passing isolation smoke-test time required before return to service."
    t.datetime "quarantined_at", comment: "Time admission was stopped for repeated health failures."
    t.string "status", default: "healthy", null: false, comment: "healthy or quarantined; quarantined workers cannot receive new attempts."
    t.datetime "updated_at", null: false
    t.index ["apple_worker_profile_id"], name: "idx_on_apple_worker_profile_id_35bb856a13", unique: true
    t.check_constraint "consecutive_failures >= 0", name: "chk_apple_worker_health_failures"
    t.check_constraint "status::text = ANY (ARRAY['healthy'::character varying::text, 'quarantined'::character varying::text])", name: "chk_apple_worker_health_status"
  end

  create_table "apple_verification_workflow_revisions", comment: "Digest-bound Apple verification workflow revisions and approval state.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.jsonb "advisory_checks", default: [], null: false
    t.bigint "apple_worker_profile_id", null: false
    t.datetime "approved_at"
    t.bigint "approved_by_id", comment: "Project administrator that approved this revision."
    t.text "configuration_content", comment: "Committed Apple verification configuration bound to the workflow digest."
    t.string "content_digest", null: false, comment: "SHA-256 digest of committed workflow content."
    t.datetime "created_at", null: false
    t.string "lifecycle_gate", null: false
    t.bigint "project_id", null: false
    t.jsonb "required_checks", default: [], null: false
    t.integer "revision", null: false
    t.string "status", default: "draft", null: false
    t.datetime "updated_at", null: false
    t.jsonb "verification_files", default: [], null: false, comment: "Digest-addressed committed verification file references."
    t.index ["account_id"], name: "index_apple_verification_workflow_revisions_on_account_id"
    t.index ["apple_worker_profile_id"], name: "idx_on_apple_worker_profile_id_2e5f94b25f"
    t.index ["approved_by_id"], name: "index_apple_verification_workflow_revisions_on_approved_by_id"
    t.index ["project_id", "revision"], name: "idx_apple_workflow_revisions_project_revision", unique: true
    t.index ["project_id", "status"], name: "idx_on_project_id_status_309d97d26e"
    t.index ["project_id"], name: "idx_apple_workflow_revisions_one_approved_per_project", unique: true, where: "((status)::text = 'approved'::text)"
    t.check_constraint "lifecycle_gate::text = ANY (ARRAY['agent_iteration'::character varying::text, 'completion_verification'::character varying::text, 'pull_request_verification'::character varying::text])", name: "chk_apple_workflow_revisions_gate"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'approved'::character varying::text, 'superseded'::character varying::text, 'disabled'::character varying::text])", name: "chk_apple_workflow_revisions_status"
  end

  create_table "apple_worker_profiles", comment: "Immutable provider-neutral Apple verification worker profiles.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.jsonb "capabilities", default: {}, null: false, comment: "Provider-neutral capability inventory."
    t.integer "consecutive_health_failures", default: 0, null: false, comment: "Consecutive worker health failures since the last passing smoke test."
    t.jsonb "constraints", default: {}, null: false, comment: "Immutable platform, Xcode, runtime, and resource constraints."
    t.datetime "created_at", null: false
    t.bigint "created_by_id", comment: "Operator that registered the profile."
    t.string "image_digest", null: false, comment: "Approved immutable guest image digest."
    t.datetime "last_health_failure_at", comment: "When the most recent health failure was observed for this profile."
    t.datetime "last_smoke_test_passed_at", comment: "When the profile last passed its smoke test."
    t.string "name", null: false
    t.string "quarantine_reason", comment: "Failure taxonomy reason recorded when the profile was quarantined."
    t.datetime "quarantined_at", comment: "When the profile was taken out of service for failing health checks."
    t.datetime "returned_to_service_at", comment: "When a quarantined profile was returned to service after a passing smoke test."
    t.string "status", default: "active", null: false, comment: "active, deprecated, or revoked."
    t.datetime "updated_at", null: false
    t.index ["account_id", "name"], name: "index_apple_worker_profiles_on_account_id_and_name", unique: true
    t.index ["created_by_id"], name: "index_apple_worker_profiles_on_created_by_id"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'deprecated'::character varying::text, 'revoked'::character varying::text])", name: "chk_apple_worker_profiles_status"
  end

  create_table "auto_merge_attempts", comment: "Sanitized history of auto-merge decisions and blockers for pull requests.", force: :cascade do |t|
    t.string "actor_path", null: false, comment: "Automation path that evaluated the PR, such as review_auto_merge or dependabot_auto_merge."
    t.datetime "attempted_at", null: false, comment: "When the merge, skip, or blocker decision was recorded."
    t.datetime "created_at", null: false
    t.string "credential_mode", comment: "Credential path used for the decisive attempt, such as github_app, pat, or pat_fallback."
    t.bigint "issue_id", null: false, comment: "Local pull-request issue row the auto-merge evaluation targeted."
    t.bigint "project_id", null: false, comment: "Project that owned the auto-merge evaluation."
    t.string "reason_code", comment: "Sanitized machine-readable explanation for the outcome."
    t.text "sanitized_message"
    t.string "status", null: false, comment: "Outcome category for the attempt, such as merged, skipped, blocked, or failed."
    t.datetime "updated_at", null: false
    t.index ["issue_id", "attempted_at"], name: "index_auto_merge_attempts_on_issue_id_and_attempted_at"
    t.index ["project_id", "attempted_at"], name: "index_auto_merge_attempts_on_project_id_and_attempted_at"
  end

  create_table "billing_invoices", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "billing_period_id", null: false
    t.datetime "created_at", null: false
    t.datetime "due_at"
    t.string "external_id", limit: 255
    t.datetime "issued_at"
    t.jsonb "log_data"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "paid_at"
    t.string "status", limit: 20, default: "draft", null: false
    t.integer "subtotal_cents", default: 0, null: false
    t.integer "tax_cents", default: 0, null: false
    t.integer "total_cents", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "status"], name: "index_billing_invoices_on_account_id_and_status"
    t.index ["billing_period_id"], name: "index_billing_invoices_on_billing_period_id"
    t.index ["external_id"], name: "index_billing_invoices_on_external_id", unique: true, where: "(external_id IS NOT NULL)"
  end

  create_table "billing_line_items", force: :cascade do |t|
    t.bigint "billing_invoice_id", null: false
    t.datetime "created_at", null: false
    t.string "description", null: false
    t.string "line_item_type", limit: 30, null: false
    t.jsonb "metadata", default: {}, null: false
    t.decimal "quantity", precision: 18, scale: 4, default: "0.0", null: false
    t.integer "total_cents", default: 0, null: false
    t.integer "unit_price_cents", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["billing_invoice_id"], name: "index_billing_line_items_on_billing_invoice_id"
    t.index ["line_item_type"], name: "index_billing_line_items_on_line_item_type"
  end

  create_table "billing_periods", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "billing_plan_id", null: false
    t.datetime "created_at", null: false
    t.datetime "ends_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.string "period_type", limit: 20, null: false
    t.datetime "starts_at", null: false
    t.string "status", limit: 20, default: "open", null: false
    t.integer "total_compute_seconds", default: 0, null: false
    t.integer "total_cost_cents", default: 0, null: false
    t.bigint "total_input_tokens", default: 0, null: false
    t.bigint "total_output_tokens", default: 0, null: false
    t.integer "total_runs", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "starts_at", "ends_at"], name: "index_billing_periods_on_account_id_and_starts_at_and_ends_at"
    t.index ["account_id", "status"], name: "index_billing_periods_on_account_id_and_status"
    t.index ["billing_plan_id"], name: "index_billing_periods_on_billing_plan_id"
  end

  create_table "billing_plans", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.boolean "active", default: true, null: false
    t.integer "base_rate_cents", default: 0, null: false
    t.string "billing_model", limit: 30, null: false
    t.datetime "created_at", null: false
    t.integer "included_projects", default: 0, null: false
    t.integer "included_runs", default: 0, null: false
    t.bigint "included_tokens", default: 0, null: false
    t.jsonb "log_data"
    t.jsonb "metadata", default: {}, null: false
    t.string "name", limit: 100, null: false
    t.integer "per_project_rate_cents", default: 0, null: false
    t.integer "per_run_rate_cents", default: 0, null: false
    t.decimal "per_token_rate_cents", precision: 12, scale: 6, default: "0.0", null: false
    t.string "period_type", limit: 20, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "active"], name: "index_billing_plans_on_account_id_and_active"
  end

  create_table "bounded_delegated_actions", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "action", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.jsonb "evidence", default: {}, null: false
    t.datetime "expires_at", null: false
    t.bigint "issue_id", null: false
    t.bigint "project_id", null: false
    t.jsonb "reassessment_reasons", default: [], null: false
    t.datetime "reassessment_required_at"
    t.datetime "revoked_at"
    t.bigint "revoked_by_id"
    t.string "status", default: "active", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_bounded_delegated_actions_on_account_id"
    t.index ["created_by_id"], name: "index_bounded_delegated_actions_on_created_by_id"
    t.index ["issue_id"], name: "index_bounded_delegated_actions_on_issue_id"
    t.index ["project_id", "issue_id", "action"], name: "index_bounded_actions_on_project_issue_action"
    t.index ["reassessment_required_at"], name: "index_bounded_delegated_actions_on_reassessment_required_at"
    t.index ["revoked_by_id"], name: "index_bounded_delegated_actions_on_revoked_by_id"
    t.index ["status", "expires_at"], name: "index_bounded_actions_on_status_and_expiry"
  end

  create_table "bundle_outcomes", comment: "Measured results from using a configuration bundle on an agent run", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.bigint "configuration_bundle_id", null: false
    t.integer "cost_cents", comment: "Total cost of the agent run in cents"
    t.datetime "created_at", null: false
    t.integer "duration_seconds", comment: "Wall-clock time for the agent run"
    t.jsonb "metrics", default: {}, null: false, comment: "Additional outcome metrics (lines changed, test pass rate, etc.)"
    t.decimal "quality_score", precision: 5, scale: 4, comment: "Overall quality score (0.0-1.0)"
    t.boolean "success", default: false, null: false, comment: "Whether the agent run completed successfully"
    t.integer "tokens_used", comment: "Total tokens (input + output) consumed"
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_bundle_outcomes_on_agent_run_id"
    t.index ["configuration_bundle_id", "agent_run_id"], name: "index_bundle_outcomes_unique_run", unique: true
    t.index ["quality_score"], name: "index_bundle_outcomes_on_quality_score"
    t.index ["success"], name: "index_bundle_outcomes_on_success"
  end

  create_table "change_intents", comment: "Captures human directional intent that should persist in the knowledge base.", force: :cascade do |t|
    t.text "behavior", comment: "Expected behavior, often captured as given/when/then scenarios."
    t.bigint "chat_session_id", comment: "Chat session where the intent was captured, when applicable."
    t.text "constraints", comment: "Boundaries and constraints that shaped the implementation."
    t.datetime "created_at", null: false
    t.text "decisions_made", comment: "Alternatives that were rejected and why."
    t.text "intent", null: false, comment: "What the human was trying to accomplish."
    t.bigint "issue_id", comment: "Issue that motivated or contextualized the intent, when applicable."
    t.bigint "project_id", null: false, comment: "Project this change intent applies to."
    t.datetime "requested_changes_at", comment: "When the latest operator review requested changes to this draft Change Intent Record."
    t.text "requested_changes_reason", comment: "Operator-visible reason captured when the latest review requested changes on this draft."
    t.string "status", limit: 50, default: "draft", null: false, comment: "Lifecycle state for the record: draft, active, or superseded."
    t.bigint "superseded_by_id", comment: "Newer change intent that superseded this record."
    t.text "title", null: false, comment: "Short title summarizing the intent."
    t.datetime "updated_at", null: false
    t.index ["chat_session_id"], name: "index_change_intents_on_chat_session_id"
    t.index ["issue_id"], name: "index_change_intents_on_issue_id"
    t.index ["project_id", "status"], name: "index_change_intents_on_project_id_and_status"
    t.index ["requested_changes_at"], name: "index_change_intents_on_requested_changes_at", where: "(requested_changes_at IS NOT NULL)"
    t.index ["superseded_by_id"], name: "index_change_intents_on_superseded_by_id"
  end

  create_table "chat_diagram_comments", comment: "Human comments with durable diagram context", force: :cascade do |t|
    t.bigint "actor_id", null: false, comment: "User who made the comment"
    t.text "body", null: false
    t.bigint "chat_diagram_id", null: false
    t.datetime "created_at", null: false
    t.text "element_context", comment: "Selected element text copied at comment time"
    t.string "element_id", comment: "Selected element identity, if any"
    t.string "question_key", null: false, comment: "Question identity copied from the diagram"
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_chat_diagram_comments_on_actor_id"
    t.index ["chat_diagram_id", "created_at"], name: "index_chat_diagram_comments_on_chat_diagram_id_and_created_at"
  end

  create_table "chat_diagrams", comment: "Typed, temporary diagrams rendered in chat", force: :cascade do |t|
    t.bigint "chat_message_id", comment: "Optional transcript message that introduced the diagram"
    t.bigint "chat_session_id", null: false
    t.datetime "created_at", null: false
    t.boolean "current", default: true, null: false, comment: "Whether this is the active diagram for its question"
    t.jsonb "description", default: {}, null: false, comment: "Validated element and relationship description"
    t.string "question_key", null: false, comment: "Stable question identity supplied with the diagram"
    t.string "question_title", null: false, comment: "Human-readable question shown with the diagram"
    t.text "summary", null: false, comment: "Short collapsed-card summary"
    t.text "text_equivalent", null: false, comment: "Accessible textual equivalent of the diagram"
    t.datetime "updated_at", null: false
    t.index ["chat_message_id"], name: "index_chat_diagrams_on_chat_message_id"
    t.index ["chat_session_id", "question_key"], name: "index_chat_diagrams_one_current_per_question", unique: true, where: "current"
    t.index ["chat_session_id"], name: "index_chat_diagrams_on_chat_session_id"
  end

  create_table "chat_investigations", comment: "Bounded research or isolated experiment work requested from a chat question.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "cancelled_at", comment: "When a collaborator cancelled the investigation."
    t.bigint "chat_session_id", null: false
    t.bigint "clarifying_question_progress_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.integer "estimated_cost_cents", default: 0, null: false, comment: "Maximum cost checked before dispatch."
    t.datetime "finished_at", comment: "When the investigation reached a terminal state."
    t.string "kind", null: false, comment: "Investigation mode: research or experiment."
    t.jsonb "metadata", default: {}, null: false, comment: "Non-secret progress and isolated runtime metadata."
    t.bigint "project_id", null: false
    t.text "prompt", null: false, comment: "Question-scoped request, never executable application-origin HTML."
    t.integer "reserved_cost_cents", default: 0, null: false, comment: "Budget held while this investigation is active."
    t.text "result", comment: "Reconnectable textual result or failure explanation."
    t.datetime "started_at", comment: "When durable execution began."
    t.string "status", default: "queued", null: false, comment: "Lifecycle state, including authorization and cancellation outcomes."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_chat_investigations_on_account_id"
    t.index ["chat_session_id"], name: "index_chat_investigations_on_chat_session_id"
    t.index ["clarifying_question_progress_id", "created_at"], name: "idx_on_clarifying_question_progress_id_created_at_25dd030c72"
    t.index ["created_by_id"], name: "index_chat_investigations_on_created_by_id"
    t.index ["project_id", "status"], name: "index_chat_investigations_on_project_id_and_status"
  end

  create_table "chat_messages", force: :cascade do |t|
    t.bigint "chat_session_id", null: false
    t.text "content"
    t.datetime "created_at", null: false
    t.uuid "external_id", default: -> { "gen_random_uuid()" }, null: false
    t.jsonb "metadata", default: {}
    t.string "model"
    t.string "role", null: false
    t.integer "tokens_input"
    t.integer "tokens_output"
    t.jsonb "tool_arguments"
    t.string "tool_call_id"
    t.string "tool_name"
    t.jsonb "tool_result"
    t.string "tool_status", comment: "Confirmation state for write tool calls: pending, approved, or denied"
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "created_at"], name: "index_chat_messages_on_chat_session_id_and_created_at"
    t.index ["external_id"], name: "index_chat_messages_on_external_id", unique: true
    t.index ["role"], name: "index_chat_messages_on_role"
    t.index ["tool_status"], name: "index_chat_messages_on_tool_status", where: "((tool_status)::text = 'pending'::text)"
  end

  create_table "chat_session_projects", force: :cascade do |t|
    t.bigint "chat_session_id", null: false
    t.string "context_type", default: "reference", null: false
    t.datetime "created_at", null: false
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "project_id"], name: "index_chat_session_projects_on_chat_session_id_and_project_id", unique: true
    t.index ["project_id"], name: "index_chat_session_projects_on_project_id"
  end

  create_table "chat_sessions", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.boolean "auto_approve", default: false, null: false, comment: "When true, write tool calls (e.g. agent run creation) are auto-approved without a manual confirmation click"
    t.bigint "clarifying_question_issue_id", comment: "Inbox issue whose clarifying questions this chat resolves."
    t.jsonb "clone_manifest", default: [], null: false, comment: "Persisted clone metadata used to reopen a reaped multi-repo chat workspace."
    t.datetime "closed_at", comment: "When an interactive inbox chat session was closed or archived."
    t.string "container_capability", default: "none", null: false, comment: "Container capability lifecycle for the chat session: none, pending, provisioning, ready, failed, or stopped."
    t.string "container_id"
    t.datetime "container_ready_at", comment: "When the session's container-backed workspace most recently became ready."
    t.datetime "container_requested_at", comment: "When the session most recently requested a container-backed workspace."
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.uuid "external_id", default: -> { "gen_random_uuid()" }, null: false
    t.bigint "feature_intent_id", comment: "Feature whose related issues share this exploration conversation."
    t.datetime "idle_timeout_at"
    t.string "inbox_item_key", comment: "Stable Inbox::Queue entry key that this interactive chat session was opened from."
    t.jsonb "inbox_item_metadata", default: {}, null: false, comment: "Audit snapshot of the linked inbox item's queue metadata at chat open time."
    t.jsonb "metadata", default: {}
    t.string "model"
    t.datetime "opened_at", comment: "When an interactive inbox chat session was opened."
    t.bigint "project_id"
    t.string "proxy_token", limit: 64
    t.datetime "rate_limited_until", comment: "When a runner rate limit that paused this chat session is expected to clear. Set when a chat turn exhausts every fallback runner with an AgentHarness::RateLimitError; cleared on a successful resend."
    t.bigint "runner_id"
    t.datetime "started_at", comment: "When the first user message started this chat session."
    t.string "status", default: "active", null: false
    t.text "system_prompt"
    t.string "title"
    t.datetime "updated_at", null: false
    t.string "workspace_volume"
    t.index ["account_id", "updated_at", "id"], name: "index_chat_sessions_visible_sidebar", order: { updated_at: :desc, id: :desc }, where: "((status)::text <> 'archived'::text)"
    t.index ["account_id"], name: "index_chat_sessions_on_account_id"
    t.index ["clarifying_question_issue_id"], name: "index_chat_sessions_on_clarifying_question_issue_id"
    t.index ["clarifying_question_issue_id"], name: "index_chat_sessions_one_open_clarifying_question_chat", unique: true, where: "((clarifying_question_issue_id IS NOT NULL) AND ((status)::text <> 'archived'::text))"
    t.index ["created_by_id", "inbox_item_key", "status"], name: "index_chat_sessions_inbox_history", where: "(inbox_item_key IS NOT NULL)"
    t.index ["created_by_id"], name: "index_chat_sessions_on_created_by_id"
    t.index ["created_by_id"], name: "index_chat_sessions_one_unstarted_untitled_personal", unique: true, where: "((started_at IS NULL) AND (NULLIF(btrim((title)::text), ''::text) IS NULL) AND (inbox_item_key IS NULL) AND (clarifying_question_issue_id IS NULL) AND (feature_intent_id IS NULL) AND ((status)::text <> 'archived'::text))"
    t.index ["external_id"], name: "index_chat_sessions_on_external_id", unique: true
    t.index ["feature_intent_id"], name: "index_chat_sessions_on_feature_intent_id"
    t.index ["feature_intent_id"], name: "index_chat_sessions_one_open_feature_chat", unique: true, where: "((feature_intent_id IS NOT NULL) AND ((status)::text <> 'archived'::text))"
    t.index ["idle_timeout_at"], name: "index_chat_sessions_on_idle_timeout_at"
    t.index ["project_id"], name: "index_chat_sessions_on_project_id"
    t.index ["proxy_token"], name: "index_chat_sessions_on_proxy_token", unique: true
    t.index ["rate_limited_until"], name: "index_chat_sessions_on_rate_limited_until"
    t.index ["runner_id"], name: "index_chat_sessions_on_runner_id"
    t.index ["status"], name: "index_chat_sessions_on_status"
  end

  create_table "chat_turn_lifecycle_events", comment: "Append-only audit trail of stall classification, recovery attempts, and outcomes for a chat turn (#4680). Rows are never updated after insert.", force: :cascade do |t|
    t.bigint "actor_id", comment: "The user who triggered the event, when it was human-initiated (e.g. a manual Resume click)."
    t.bigint "chat_session_id", null: false
    t.bigint "chat_turn_id", null: false
    t.datetime "created_at", null: false
    t.string "event_name", null: false, comment: "Dotted event name, e.g. chat_turn.stall_detected, chat_turn.recovery_attempted."
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.index ["actor_id"], name: "index_chat_turn_lifecycle_events_on_actor_id"
    t.index ["chat_session_id"], name: "index_chat_turn_lifecycle_events_on_chat_session_id"
    t.index ["chat_turn_id", "occurred_at"], name: "idx_on_chat_turn_id_occurred_at_87ddf0bbe7"
    t.index ["event_name"], name: "index_chat_turn_lifecycle_events_on_event_name"
  end

  create_table "chat_turns", comment: "Durable lifecycle tracking for one chat turn (#4680), from the triggering user message to a terminal outcome or stall.", force: :cascade do |t|
    t.datetime "attempt_heartbeat_at", comment: "Throttled durable liveness lease for the currently executing provider loop."
    t.bigint "chat_session_id", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.string "failure_classification", comment: "Set when status is failed: rate_limited, provider_error, budget_exhausted, validation_error, unsupported_configuration, or unexpected_error."
    t.datetime "last_activity_at", null: false, comment: "Last durable checkpoint (a persisted message), not raw streaming chunks."
    t.jsonb "metadata", default: {}, null: false
    t.integer "recovery_attempts", default: 0, null: false
    t.datetime "recovery_locked_at"
    t.datetime "stall_detected_at"
    t.datetime "started_at", null: false
    t.string "status", default: "pending", null: false, comment: "pending, streaming, completed, failed, stalled, or abandoned."
    t.datetime "updated_at", null: false
    t.bigint "user_message_id", null: false
    t.boolean "write_tool_dispatched", default: false, null: false, comment: "True once any write tool call has been persisted for this turn; gates eligibility for automatic (unconfirmed) recovery."
    t.index ["chat_session_id"], name: "index_chat_turns_on_chat_session_id"
    t.index ["status", "last_activity_at"], name: "index_chat_turns_on_status_and_last_activity_at"
    t.index ["user_message_id"], name: "index_chat_turns_on_user_message_id", unique: true
  end

  create_table "clarifying_question_progresses", comment: "Durable per-question exploration progress and attributable answer evidence.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.text "answer", comment: "Latest draft or final human answer; nil means unresolved."
    t.datetime "answered_at", comment: "When the latest answer was explicitly recorded."
    t.bigint "answered_by_id"
    t.bigint "chat_session_id", null: false
    t.datetime "created_at", null: false
    t.string "design_claim", comment: "Optional canonical design claim identifier supported by this answer."
    t.text "evidence_context", comment: "Human-readable context retained when temporary exploration material is removed."
    t.bigint "issue_id", null: false
    t.integer "position", null: false, comment: "One-based question position within the digested question set."
    t.bigint "project_id", null: false
    t.text "question", null: false, comment: "The exact pending-question text this progress addresses."
    t.string "question_digest", null: false, comment: "Digest of the ordered question set that produced this record."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_clarifying_question_progresses_on_account_id"
    t.index ["answered_by_id"], name: "index_clarifying_question_progresses_on_answered_by_id"
    t.index ["chat_session_id"], name: "index_clarifying_question_progresses_on_chat_session_id"
    t.index ["issue_id", "question_digest", "position"], name: "index_clarifying_question_progresses_identity", unique: true
    t.index ["project_id"], name: "index_clarifying_question_progresses_on_project_id"
  end

  create_table "code_scanning_remediation_attempts", comment: "Durable scanner-verification evidence for merged code-scanning remediation PRs.", force: :cascade do |t|
    t.bigint "agent_run_id", comment: "Run that produced the remediation PR."
    t.text "blocked_reason"
    t.string "category"
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false, comment: "Alert, PR, and analysis evidence retained for operator review."
    t.bigint "issue_id", null: false, comment: "Synthetic code-scanning issue for the finding."
    t.string "merge_commit_sha", null: false, comment: "Merge commit that scanner evidence must contain."
    t.datetime "merged_at", null: false
    t.integer "pull_request_number", null: false
    t.string "status", default: "awaiting_verification", null: false, comment: "awaiting_verification, verified_fixed, verification_failed, verification_blocked, or upstream_resolved."
    t.string "tool_name"
    t.datetime "updated_at", null: false
    t.string "verification_analysis_id"
    t.string "verification_commit_sha"
    t.string "verification_ref"
    t.datetime "verified_at"
    t.index ["agent_run_id"], name: "index_code_scanning_remediation_attempts_on_agent_run_id"
    t.index ["issue_id", "pull_request_number"], name: "idx_code_scanning_remediation_attempts_unique_pr", unique: true
    t.index ["issue_id", "status"], name: "idx_on_issue_id_status_9b22a66bc2"
  end

  create_table "collector_container_leases", force: :cascade do |t|
    t.bigint "collector_run_id", null: false, comment: "Collector lifecycle record that owned the container"
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false, comment: "Lease expiry after which the labeled container may be recovered"
    t.string "host", null: false, comment: "Docker backend that owned the collector container"
    t.string "token", null: false, comment: "Opaque owner token copied to the collector container label"
    t.datetime "updated_at", null: false
    t.index ["collector_run_id"], name: "index_collector_container_leases_on_collector_run_id"
    t.index ["token"], name: "index_collector_container_leases_on_token", unique: true
  end

  create_table "collector_runs", force: :cascade do |t|
    t.integer "artifacts_count", default: 0
    t.string "collector_type", limit: 100, null: false
    t.datetime "completed_at"
    t.datetime "container_lease_expires_at", comment: "Bounded ownership lease expiry for a collector container"
    t.string "container_lease_host", comment: "Docker backend that owns the collector container"
    t.string "container_lease_token", comment: "Opaque owner token for a collector container"
    t.datetime "created_at", null: false
    t.integer "duration_ms"
    t.text "error_message"
    t.jsonb "metadata", default: {}
    t.string "progress_cursor"
    t.bigint "project_version_id", null: false
    t.datetime "started_at"
    t.string "status", limit: 50, default: "pending", null: false
    t.string "tool_version", limit: 100
    t.datetime "updated_at", null: false
    t.index ["container_lease_token"], name: "index_collector_runs_on_container_lease_token", unique: true, where: "(container_lease_token IS NOT NULL)"
    t.index ["project_version_id", "collector_type"], name: "index_collector_runs_on_project_version_id_and_collector_type", unique: true
    t.index ["status"], name: "index_collector_runs_on_status"
  end

  create_table "configuration_bundles", comment: "Versioned snapshots of configuration components used for agent runs", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "activated_at", comment: "When the bundle was promoted to active"
    t.jsonb "context", default: {}, null: false, comment: "Additional context such as guardrails, token budgets, or feature flags"
    t.datetime "created_at", null: false
    t.jsonb "definition", default: {}, null: false, comment: "Canonical runtime configuration snapshot used for optimization and fingerprinting"
    t.text "description"
    t.string "fingerprint", limit: 64, comment: "Content-addressable hash for deduplication"
    t.bigint "llm_model_id", comment: "The LLM model included in this bundle"
    t.jsonb "log_data"
    t.string "name", limit: 255, null: false
    t.bigint "project_id", comment: "Optional project scope; NULL means account-wide bundle"
    t.bigint "prompt_version_id", comment: "The prompt template version included in this bundle"
    t.datetime "retired_at", comment: "When the bundle was retired"
    t.string "status", limit: 50, default: "draft", null: false, comment: "Lifecycle state: draft, active, retired"
    t.string "strategy", limit: 100, comment: "Orchestration strategy identifier (e.g. single_agent, multi_agent)"
    t.jsonb "strategy_params", default: {}, null: false, comment: "Strategy-specific parameters (concurrency, escalation thresholds, etc.)"
    t.datetime "updated_at", null: false
    t.integer "version", default: 1, null: false, comment: "Monotonic version number within the account/project scope"
    t.index ["account_id", "fingerprint"], name: "index_config_bundles_unique_fingerprint", unique: true, where: "(fingerprint IS NOT NULL)"
    t.index ["account_id", "project_id", "version"], name: "index_config_bundles_unique_version_project", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["account_id", "status"], name: "index_config_bundles_on_account_status"
    t.index ["account_id", "version"], name: "index_config_bundles_unique_version_account", unique: true, where: "(project_id IS NULL)"
    t.index ["llm_model_id"], name: "index_configuration_bundles_on_llm_model_id"
    t.index ["project_id", "status"], name: "index_config_bundles_on_project_status"
    t.index ["prompt_version_id"], name: "index_configuration_bundles_on_prompt_version_id"
    t.index ["status"], name: "index_configuration_bundles_on_status"
  end

  create_table "configuration_experiment_assignments", comment: "Records which experiment variant a specific agent run received so outcomes can be analyzed later.", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.bigint "configuration_experiment_id", null: false
    t.bigint "configuration_experiment_variant_id", null: false
    t.datetime "created_at", null: false
    t.decimal "quality_score", precision: 5, scale: 4, comment: "Observed quality score attributed to the assigned variant for this run."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_configuration_experiment_assignments_on_agent_run_id"
    t.index ["configuration_experiment_id", "agent_run_id"], name: "index_config_experiment_assignments_unique", unique: true
    t.index ["configuration_experiment_variant_id"], name: "idx_on_configuration_experiment_variant_id_9de5ff7df6"
  end

  create_table "configuration_experiment_variants", comment: "Defines the control and treatment values that participate in a configuration experiment.", force: :cascade do |t|
    t.decimal "avg_quality_score", precision: 5, scale: 4, comment: "Average observed quality score for runs assigned to this variant."
    t.text "config_value", null: false, comment: "Concrete configuration value assigned to traffic for this variant."
    t.bigint "configuration_experiment_id", null: false
    t.datetime "created_at", null: false
    t.boolean "is_control", default: false, null: false, comment: "Marks the baseline variant that represents the pre-experiment behavior."
    t.integer "sample_count", default: 0, null: false, comment: "Number of agent runs assigned to this variant."
    t.decimal "total_quality_score", precision: 10, scale: 4, default: "0.0", null: false, comment: "Sum of quality scores across assignments so averages can be derived incrementally."
    t.datetime "updated_at", null: false
    t.index ["configuration_experiment_id", "is_control"], name: "index_config_experiment_variants_on_experiment_and_control"
    t.index ["configuration_experiment_id"], name: "index_config_experiment_variants_one_control", unique: true, where: "(is_control = true)"
  end

  create_table "configuration_experiments", comment: "Runs A/B-style experiments on configuration values so Paid can compare rollout variants using downstream quality signals.", force: :cascade do |t|
    t.bigint "account_id", comment: "Owning account for account-scoped experiments. Null means the experiment is global."
    t.string "analysis_samples_key", comment: "Cache key derived from assignment counts so stale cached analysis can be detected."
    t.jsonb "cached_analysis", comment: "Persisted summary of the latest experiment analysis for dashboards and polling."
    t.datetime "completed_at"
    t.decimal "confidence_threshold", precision: 5, scale: 4, default: "0.95", null: false, comment: "Statistical confidence threshold required before selecting a winning variant."
    t.string "config_key", null: false, comment: "Configuration setting under test, such as a prompt or model-related behavior flag."
    t.text "control_value", null: false, comment: "Baseline configuration value that treatment variants are compared against."
    t.datetime "created_at", null: false
    t.text "description"
    t.string "experiment_type", limit: 50, null: false, comment: "Kind of signal being optimized, such as agent_output, llm_output, or quality_signal."
    t.integer "min_samples_per_variant", default: 30, null: false, comment: "Minimum assignment count required for each variant before analysis is considered reliable."
    t.string "name", null: false
    t.datetime "started_at"
    t.string "status", limit: 50, default: "draft", null: false, comment: "Lifecycle state for the experiment: draft, running, completed, or cancelled."
    t.integer "traffic_percentage", default: 100, null: false, comment: "Percentage of eligible traffic routed into the experiment instead of bypassing it."
    t.datetime "updated_at", null: false
    t.bigint "winner_variant_id", comment: "Variant selected as the winner when the experiment is completed."
    t.index ["account_id", "config_key", "status"], name: "idx_on_account_id_config_key_status_a42f39cd2a"
    t.index ["account_id", "config_key"], name: "index_config_experiments_one_running_per_account_key", unique: true, where: "(((status)::text = 'running'::text) AND (account_id IS NOT NULL))"
    t.index ["config_key"], name: "index_global_config_experiments_one_running_per_key", unique: true, where: "(((status)::text = 'running'::text) AND (account_id IS NULL))"
    t.index ["winner_variant_id"], name: "index_configuration_experiments_on_winner_variant_id"
  end

  create_table "conflict_repair_scope_evidences", comment: "Immutable, provider-head-bound scope decisions for existing conflict-repair artifacts.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id", null: false
    t.jsonb "base_imported_paths", default: [], null: false
    t.datetime "created_at", null: false
    t.text "explanation", null: false
    t.string "integration_base_sha", null: false
    t.bigint "issue_id", null: false
    t.string "pre_run_sha", null: false
    t.bigint "project_id", null: false
    t.string "provider_head_sha", null: false
    t.jsonb "repair_authored_paths", default: [], null: false
    t.bigint "requested_by_id"
    t.string "result_sha", null: false
    t.string "status", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_conflict_repair_scope_evidences_on_account_id"
    t.index ["agent_run_id", "pre_run_sha", "integration_base_sha", "result_sha", "provider_head_sha", "status"], name: "index_conflict_repair_scope_evidence_identity", unique: true
    t.index ["issue_id"], name: "index_conflict_repair_scope_evidences_on_issue_id"
    t.index ["project_id"], name: "index_conflict_repair_scope_evidences_on_project_id"
    t.index ["requested_by_id"], name: "index_conflict_repair_scope_evidences_on_requested_by_id"
  end

  create_table "container_metrics", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.string "container_id", limit: 128, null: false
    t.float "cpu_percent", default: 0.0, null: false
    t.datetime "created_at", null: false
    t.bigint "memory_bytes", default: 0, null: false
    t.bigint "memory_limit_bytes", default: 0, null: false
    t.float "memory_percent", default: 0.0, null: false
    t.integer "pids_count"
    t.datetime "recorded_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "recorded_at"], name: "index_container_metrics_on_run_and_recorded"
    t.index ["container_id"], name: "index_container_metrics_on_container_id"
    t.index ["recorded_at"], name: "index_container_metrics_on_recorded_at"
  end

  create_table "container_pool_entries", comment: "Represents a warm-container pool slot that can be pre-provisioned, claimed by a run, or recycled after failure.", force: :cascade do |t|
    t.bigint "agent_run_id", comment: "Agent run that claimed or last used the warm pool entry."
    t.datetime "claimed_at", precision: nil, comment: "Time an agent run claimed the warm container entry."
    t.string "container_host", limit: 64, default: "local", comment: "Container backend host identifier for the warmed container."
    t.string "container_id", limit: 128
    t.datetime "created_at", null: false
    t.string "image", null: false
    t.text "last_error", comment: "Most recent provisioning or lifecycle error for this pool entry."
    t.string "network", limit: 64, null: false
    t.bigint "project_id", null: false
    t.jsonb "runner_handle", comment: "Persisted ExecutionRunners::RunnerHandle for warm-pool entries (RDR-054). Stored alongside container_id/workspace_volume."
    t.jsonb "runtime_image_metadata", comment: "Warm-time immutable runtime image selection (RDR-059) for the warmed container; copied onto the claiming run."
    t.string "status", limit: 20, null: false, comment: "Warm pool lifecycle state: warming, warm, claimed, or error."
    t.datetime "updated_at", null: false
    t.datetime "warmed_at", precision: nil, comment: "Time the container finished warming and became available for claiming."
    t.string "workspace_volume", limit: 128, null: false, comment: "Docker volume that preserves the prepared workspace for fast reuse."
    t.index ["agent_run_id"], name: "index_container_pool_entries_on_agent_run_id"
    t.index ["container_id"], name: "index_container_pool_entries_on_container_id", unique: true, where: "(container_id IS NOT NULL)"
    t.index ["project_id", "container_host", "status"], name: "idx_pool_entries_project_host_status"
    t.index ["project_id", "status", "warmed_at"], name: "idx_on_project_id_status_warmed_at_d791387888"
    t.index ["workspace_volume"], name: "index_container_pool_entries_on_workspace_volume", unique: true
  end

  create_table "context_intake_questions", comment: "Catalog of data-driven business-context wizard questions, including authored and AI-generated follow-ups.", force: :cascade do |t|
    t.boolean "active", default: true, null: false, comment: "Whether this question is eligible to appear in the wizard."
    t.string "category", limit: 100, null: false, comment: "Semantic category for reporting and future branching logic."
    t.jsonb "conditions", default: {}, null: false, comment: "Branching conditions that determine when the question should be shown."
    t.datetime "created_at", null: false
    t.integer "display_order", default: 0, null: false, comment: "Question ordering within its section and round."
    t.boolean "is_follow_up", default: false, null: false, comment: "Marks questions that refine or extend prior answers."
    t.string "key", limit: 200, null: false, comment: "Stable question key used to match answers and link follow-up relationships."
    t.jsonb "metadata", default: {}, null: false, comment: "Additional extensible metadata that should evolve without schema churn."
    t.string "parent_question_key", limit: 200, comment: "Optional source question key this follow-up is refining."
    t.bigint "project_id", comment: "Project-specific question ownership. Null means a shared default catalog question."
    t.string "provenance", limit: 50, default: "human", null: false, comment: "Whether the question was authored manually or generated by an agent."
    t.text "question_text", null: false, comment: "Prompt text presented to the maintainer in the business-context wizard."
    t.boolean "required", default: false, null: false, comment: "Whether the question must be answered before completing the session."
    t.integer "round", default: 1, null: false, comment: "Question round. Round 1 is the base questionnaire; later rounds are follow-ups."
    t.string "section_key", limit: 100, null: false, comment: "Logical section identifier used for grouping and knowledge synthesis."
    t.integer "section_order", default: 0, null: false, comment: "Section ordering within a round."
    t.string "section_title", limit: 200, null: false, comment: "Human-readable section heading shown in the wizard."
    t.string "status", limit: 50, default: "approved", null: false, comment: "Review state for this question definition."
    t.datetime "updated_at", null: false
    t.jsonb "validation_rules", default: {}, null: false, comment: "Extensible validation metadata for future answer schemas."
    t.index ["key"], name: "idx_context_intake_questions_global_key_unique", unique: true, where: "(project_id IS NULL)"
    t.index ["project_id", "active", "status"], name: "idx_context_intake_questions_visibility"
    t.index ["project_id", "key"], name: "idx_context_intake_questions_project_key", unique: true
    t.index ["project_id", "parent_question_key"], name: "idx_context_intake_questions_parent"
    t.index ["project_id", "round", "section_order"], name: "idx_context_intake_questions_round_order"
  end

  create_table "context_intake_responses", comment: "Stores individual answers collected during a context intake session, including follow-up questions.", force: :cascade do |t|
    t.jsonb "answer_data", default: {}, comment: "Structured answer payload for non-freeform responses or extracted metadata."
    t.text "answer_text"
    t.bigint "context_intake_session_id", null: false
    t.datetime "created_at", null: false
    t.boolean "is_follow_up", default: false, comment: "Whether this response came from a generated follow-up question instead of the base questionnaire."
    t.bigint "parent_response_id", comment: "Original response that prompted this follow-up question, when applicable."
    t.string "provenance", limit: 50, default: "human", comment: "Who supplied the answer, currently human or agent."
    t.string "question_key", limit: 200, null: false, comment: "Stable identifier for the prompt so the same question can be referenced across schema versions."
    t.text "question_text", null: false
    t.string "section", limit: 100, null: false, comment: "Logical intake section used to group related questions in the UI."
    t.integer "sequence", default: 0, null: false, comment: "Ordering position within the section."
    t.boolean "skipped", default: false, comment: "Whether the question was intentionally skipped instead of unanswered."
    t.datetime "updated_at", null: false
    t.index ["context_intake_session_id", "question_key"], name: "idx_context_intake_responses_session_question", unique: true
    t.index ["context_intake_session_id", "section", "sequence"], name: "idx_context_intake_responses_session_section_seq"
    t.index ["parent_response_id"], name: "index_context_intake_responses_on_parent_response_id"
  end

  create_table "context_intake_sessions", comment: "Captures a structured context-gathering interview for a project before or between agent runs.", force: :cascade do |t|
    t.datetime "completed_at", comment: "When the intake session was explicitly completed."
    t.datetime "created_at", null: false
    t.integer "current_step", default: 0, comment: "Zero-based position within the intake flow so the UI can resume where it left off."
    t.jsonb "metadata", default: {}, comment: "Structured intake context that does not fit the normalized response rows."
    t.bigint "project_id", null: false
    t.string "schema_version", limit: 20, default: "1.0", null: false, comment: "Version of the intake questionnaire schema used to generate the session."
    t.datetime "stale_at", comment: "When the session was marked stale because its context was no longer current."
    t.bigint "started_by_id", null: false
    t.string "status", limit: 50, default: "in_progress", null: false, comment: "Session state: in_progress, completed, stale, or archived."
    t.datetime "updated_at", null: false
    t.index ["project_id", "created_at"], name: "index_context_intake_sessions_on_project_id_and_created_at", order: { created_at: :desc }
    t.index ["project_id", "status"], name: "index_context_intake_sessions_on_project_id_and_status"
    t.index ["started_by_id"], name: "index_context_intake_sessions_on_started_by_id"
  end

  create_table "coordination_experiment_assignments", comment: "Assignment and outcome for one feature orchestration workflow sample", force: :cascade do |t|
    t.bigint "coordination_experiment_id", null: false
    t.bigint "coordination_experiment_variant_id", null: false
    t.decimal "coordination_score", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.bigint "issue_id"
    t.jsonb "outcome_metrics", default: {}, null: false, comment: "Aggregated coordination quality and cost metrics"
    t.string "outcome_status", default: "assigned", null: false
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.string "workflow_id", null: false, comment: "Temporal workflow ID for the orchestrated feature sample"
    t.index ["coordination_experiment_id", "workflow_id"], name: "idx_coordination_experiment_assignments_unique", unique: true
    t.index ["coordination_experiment_variant_id"], name: "idx_on_coordination_experiment_variant_id_d60101236e"
    t.index ["issue_id"], name: "index_coordination_experiment_assignments_on_issue_id"
    t.index ["project_id"], name: "index_coordination_experiment_assignments_on_project_id"
  end

  create_table "coordination_experiment_variants", comment: "Individual policy arms within a coordination experiment", force: :cascade do |t|
    t.decimal "avg_coordination_score", precision: 5, scale: 4
    t.bigint "coordination_experiment_id", null: false
    t.datetime "created_at", null: false
    t.boolean "is_control", default: false, null: false
    t.jsonb "policy_config", default: {}, null: false, comment: "Effective policy config for this variant"
    t.integer "sample_count", default: 0, null: false
    t.decimal "total_coordination_score", precision: 10, scale: 4, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["coordination_experiment_id", "is_control"], name: "idx_coordination_experiment_variants_one_control", unique: true, where: "(is_control = true)"
    t.index ["coordination_experiment_id"], name: "idx_on_coordination_experiment_id_3f1ff8497b"
  end

  create_table "coordination_experiments", comment: "Workflow-scoped A/B tests for feature orchestration coordination policies", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "completed_at"
    t.jsonb "control_policy", default: {}, null: false, comment: "Baseline coordination policy configuration"
    t.datetime "created_at", null: false
    t.text "description"
    t.integer "min_samples_per_variant", default: 10, null: false
    t.string "name", null: false
    t.string "policy_name", default: "feature_orchestration", null: false, comment: "Coordination policy family under test"
    t.datetime "started_at"
    t.string "status", default: "draft", null: false
    t.integer "traffic_percentage", default: 100, null: false
    t.datetime "updated_at", null: false
    t.bigint "winner_variant_id"
    t.index ["account_id", "policy_name", "status"], name: "idx_coordination_experiments_account_policy_status"
    t.index ["account_id", "policy_name"], name: "idx_coordination_experiments_one_running_policy", unique: true, where: "((status)::text = 'running'::text)"
    t.index ["winner_variant_id"], name: "index_coordination_experiments_on_winner_variant_id"
  end

  create_table "coordination_policies", comment: "Versioned coordination policy catalogs that drive decomposition, recovery, escalation, and lifecycle decisions.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Tenant that owns this policy family."
    t.jsonb "context_selector", default: {}, null: false, comment: "Structured selector used to decide when this policy applies."
    t.datetime "created_at", null: false
    t.bigint "current_version_id"
    t.text "description", comment: "Long-form summary of what this policy is intended to optimize or protect."
    t.jsonb "metadata", default: {}, null: false, comment: "Additional structured provenance, rollout, and audit details."
    t.string "name", null: false, comment: "Human-readable policy name shown in admin and experiment tooling."
    t.string "policy_key", limit: 100, null: false, comment: "Stable identifier used by runtime policy selection."
    t.string "policy_type", limit: 50, null: false, comment: "Decision domain controlled by this policy: decomposition, recovery, escalation, or lifecycle_state."
    t.bigint "project_id", comment: "Optional project-specific override; nil means account-wide default."
    t.string "status", limit: 30, default: "draft", null: false, comment: "Catalog lifecycle state: draft, active, or archived."
    t.datetime "updated_at", null: false
    t.index ["account_id", "policy_type", "policy_key"], name: "idx_coordination_policies_account_scope_key", unique: true, where: "(project_id IS NULL)"
    t.index ["account_id", "policy_type", "status"], name: "idx_coordination_policies_account_type_status"
    t.index ["account_id", "project_id", "policy_type", "policy_key"], name: "idx_coordination_policies_project_scope_key", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["current_version_id"], name: "index_coordination_policies_on_current_version_id"
    t.index ["project_id", "policy_type", "status"], name: "idx_coordination_policies_project_type_status"
  end

  create_table "coordination_policy_versions", comment: "Immutable policy revisions that carry the executable rules and tunable parameters for a coordination policy.", force: :cascade do |t|
    t.datetime "activated_at", comment: "When this version became the policy's active revision."
    t.bigint "coordination_policy_id", null: false, comment: "Owning policy catalog entry."
    t.datetime "created_at", null: false
    t.string "idempotency_key"
    t.text "llm_prompt", comment: "Optional prompt template used when the policy delegates part of the decision to an LLM."
    t.jsonb "metadata", default: {}, null: false, comment: "Structured provenance such as generator metadata, rollout notes, and approval state."
    t.jsonb "parameters", default: {}, null: false, comment: "Thresholds, weights, and other tunable policy parameters."
    t.text "reasoning", comment: "Why this policy version exists and what changed from the prior version."
    t.datetime "retired_at", comment: "When this version stopped being eligible for runtime selection."
    t.jsonb "rules", default: {}, null: false, comment: "Structured decision rules executed by coordination services."
    t.string "status", limit: 30, default: "draft", null: false, comment: "Revision lifecycle state: draft, active, superseded, or retired."
    t.datetime "updated_at", null: false
    t.integer "version", null: false, comment: "Monotonic version number within the owning coordination policy."
    t.index ["coordination_policy_id", "idempotency_key"], name: "index_coordination_policy_versions_on_idempotency_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["coordination_policy_id", "status", "created_at"], name: "idx_coordination_policy_versions_policy_status_created"
    t.index ["coordination_policy_id", "version"], name: "idx_coordination_policy_versions_unique_version", unique: true
    t.index ["coordination_policy_id"], name: "idx_coordination_policy_versions_one_active", unique: true, where: "((status)::text = 'active'::text)"
  end

  create_table "cost_budgets", force: :cascade do |t|
    t.datetime "alert_sent_at"
    t.integer "alert_threshold_percent", default: 80, null: false
    t.string "budget_type", limit: 50, null: false
    t.datetime "created_at", null: false
    t.integer "current_usage_cents", default: 0, null: false
    t.string "enforcement_mode", limit: 20, default: "alert", null: false
    t.integer "grace_buffer_percent", default: 0, null: false
    t.integer "limit_cents", null: false
    t.jsonb "log_data"
    t.datetime "period_started_at"
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id", "budget_type"], name: "index_cost_budgets_on_project_id_and_budget_type", unique: true
  end

  create_table "decision_record_links", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "decision_record_id", null: false
    t.string "link_type", limit: 50, null: false
    t.string "linkable_id", limit: 100, null: false
    t.string "linkable_type", limit: 100, null: false
    t.index ["decision_record_id", "linkable_type", "linkable_id", "link_type"], name: "index_decision_record_links_on_record_and_linkable_and_type", unique: true
    t.index ["linkable_type", "linkable_id"], name: "index_decision_record_links_on_linkable_type_and_linkable_id"
  end

  create_table "decision_records", force: :cascade do |t|
    t.bigint "agent_run_id"
    t.string "commit_sha_end", limit: 40
    t.string "commit_sha_start", limit: 40
    t.text "consequences"
    t.text "context"
    t.datetime "created_at", null: false
    t.text "decision", null: false
    t.bigint "issue_id"
    t.bigint "project_id", null: false
    t.string "status", limit: 50, default: "draft", null: false
    t.text "summary", null: false
    t.bigint "superseded_by_id"
    t.jsonb "tags", default: [], null: false
    t.string "title", limit: 500, null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_decision_records_on_agent_run_id", unique: true, where: "(agent_run_id IS NOT NULL)"
    t.index ["issue_id"], name: "index_decision_records_on_issue_id"
    t.index ["project_id", "status"], name: "index_decision_records_on_project_id_and_status"
    t.index ["superseded_by_id"], name: "index_decision_records_on_superseded_by_id"
    t.index ["tags"], name: "index_decision_records_on_tags", using: :gin
  end

  create_table "decomposition_decisions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "decision_key", null: false, comment: "Idempotency key for this workflow decision boundary."
    t.string "decision_type", null: false, comment: "Decision boundary being recorded, such as planning_outcome or parallelization_outcome."
    t.jsonb "error_details", default: {}, null: false, comment: "Failure details when the decision path ended exceptionally."
    t.jsonb "hints", default: {}, null: false, comment: "Derived dependency and parallelism hints for later analysis."
    t.jsonb "input_context", default: {}, null: false, comment: "Issue and planning inputs available when the decision was made."
    t.bigint "issue_id", null: false, comment: "Parent issue being decomposed or parallelized."
    t.jsonb "metadata", default: {}, null: false, comment: "Additional workflow metadata such as prompt source and activity boundaries."
    t.string "outcome", null: false, comment: "Observed outcome at the decision boundary."
    t.jsonb "plan_data", default: {}, null: false, comment: "Generated tasks, created issues, and related plan artifacts."
    t.bigint "project_id", null: false, comment: "Project whose issue decomposition flow produced this decision."
    t.datetime "updated_at", null: false
    t.string "workflow_id", null: false, comment: "Temporal workflow identifier for correlation across activities."
    t.string "workflow_name", null: false, comment: "Temporal workflow class that emitted the decision."
    t.index ["decision_key"], name: "index_decomposition_decisions_on_decision_key", unique: true
    t.index ["issue_id", "created_at"], name: "index_decomposition_decisions_on_issue_id_and_created_at"
    t.index ["project_id", "created_at"], name: "index_decomposition_decisions_on_project_id_and_created_at"
    t.index ["workflow_id", "decision_type"], name: "index_decomposition_decisions_on_workflow_id_and_decision_type"
  end

  create_table "dependabot_alert_coverages", comment: "Durable alert-level Dependabot remediation coverage and escalation evidence.", force: :cascade do |t|
    t.datetime "acceptance_expires_at"
    t.text "acceptance_reason"
    t.bigint "accepted_by_id"
    t.bigint "account_id", null: false
    t.string "advisory_cve_id"
    t.string "advisory_ghsa_id", null: false
    t.integer "alert_number", null: false, comment: "GitHub Dependabot alert number within the repository."
    t.string "alert_state", default: "open", null: false
    t.string "coverage_state", default: "awaiting_processing", null: false
    t.datetime "created_at", null: false
    t.string "dependency_ecosystem", null: false
    t.string "dependency_name", null: false
    t.datetime "escalated_at"
    t.jsonb "evidence", default: {}, null: false
    t.datetime "first_detected_at", null: false
    t.datetime "last_detected_at", null: false
    t.string "manifest_path"
    t.bigint "project_id", null: false
    t.string "reason", default: "unknown", null: false
    t.jsonb "remediation_pull_requests", default: [], null: false
    t.datetime "uncovered_since", comment: "When the alert most recently transitioned from an effective remediation to an uncovered state; nil while the alert is covered. Drives the seven-day escalation grace check after a remediation PR closes unmerged."
    t.datetime "updated_at", null: false
    t.index ["accepted_by_id"], name: "index_dependabot_alert_coverages_on_accepted_by_id"
    t.index ["account_id"], name: "index_dependabot_alert_coverages_on_account_id"
    t.index ["project_id", "alert_number"], name: "idx_on_project_id_alert_number_4aee5d2590", unique: true
    t.index ["project_id", "alert_state", "last_detected_at"], name: "idx_dependabot_coverages_project_alert_state_detected", comment: "Supports projects#show listing of open Dependabot alerts (alert_state='open' filtered by project_id, ordered by last_detected_at desc) so the query stays a cheap index scan instead of growing linearly with backlog size."
    t.index ["project_id", "coverage_state"], name: "idx_on_project_id_coverage_state_9626caa4b8"
    t.index ["project_id", "dependency_ecosystem", "dependency_name", "advisory_ghsa_id", "manifest_path"], name: "index_dependabot_coverages_on_dependency_advisory_identity", unique: true
  end

  create_table "design_amendment_follow_ups", comment: "Follow-up human decisions for already-merged work affected by a design revision; never auto-rolled back.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "decided_at"
    t.bigint "decided_by_id"
    t.text "decision", comment: "Human's follow-up decision."
    t.bigint "design_amendment_id", null: false
    t.jsonb "evidence", default: {}, null: false, comment: "Cited design claims and reviewer explanation for the follow-up."
    t.bigint "issue_id", null: false
    t.string "status", default: "open", null: false, comment: "Follow-up status: open or resolved."
    t.datetime "updated_at", null: false
    t.index ["decided_by_id"], name: "index_design_amendment_follow_ups_on_decided_by_id"
    t.index ["design_amendment_id", "issue_id"], name: "index_design_amendment_follow_ups_unique_branch", unique: true
    t.index ["issue_id"], name: "index_design_amendment_follow_ups_on_issue_id"
    t.index ["status"], name: "index_design_amendment_follow_ups_on_status"
  end

  create_table "design_amendment_pauses", comment: "Per-branch holds applied while a design amendment's impact is resolved.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "design_amendment_id", null: false
    t.jsonb "evidence", default: {}, null: false, comment: "Cited design claims and reviewer explanation for the hold."
    t.bigint "issue_id", null: false
    t.string "reason_code", null: false, comment: "Why the branch is held: affected, dependent, or uncertain."
    t.text "release_reason"
    t.datetime "released_at"
    t.bigint "released_by_id"
    t.string "status", default: "held", null: false, comment: "Hold status: held or released."
    t.datetime "updated_at", null: false
    t.index ["design_amendment_id", "issue_id"], name: "index_design_amendment_pauses_unique_branch", unique: true
    t.index ["issue_id"], name: "index_design_amendment_pauses_on_issue_id"
    t.index ["released_by_id"], name: "index_design_amendment_pauses_on_released_by_id"
    t.index ["status"], name: "index_design_amendment_pauses_on_status"
  end

  create_table "design_amendments", comment: "RDR-067 design amendment: product-level drift routed through amended RDR/LID PRs, human approval, and merge.", force: :cascade do |t|
    t.string "amended_revision", comment: "Merged repository revision that becomes the new approved baseline."
    t.datetime "approved_at"
    t.bigint "approved_by_id"
    t.string "approved_pr_head_sha", comment: "Amended design PR head the human approved."
    t.datetime "created_at", null: false
    t.string "design_pr_url", comment: "Amended RDR/LID pull request under review."
    t.jsonb "drift_evidence", default: {}, null: false, comment: "Cited design claims, diff references, and reviewer evidence motivating the amendment."
    t.datetime "evaluated_at", comment: "When revision impact was last evaluated."
    t.bigint "feature_intent_id", null: false
    t.jsonb "impact", default: {}, null: false, comment: "Recorded revision-impact mapping per branch with actions taken."
    t.datetime "merged_at"
    t.bigint "project_id", null: false
    t.text "reason", null: false, comment: "Why the approved design is being amended."
    t.string "status", default: "open", null: false, comment: "Amendment status: open, approved, merged, abandoned."
    t.string "superseded_revision", null: false, comment: "Approved design revision this amendment supersedes."
    t.datetime "updated_at", null: false
    t.index ["approved_by_id"], name: "index_design_amendments_on_approved_by_id"
    t.index ["feature_intent_id", "status"], name: "index_design_amendments_on_feature_intent_id_and_status"
    t.index ["project_id", "status"], name: "index_design_amendments_on_project_id_and_status"
    t.index ["status"], name: "index_design_amendments_on_status"
  end

  create_table "design_artifact_associations", comment: "Evidence-backed local reconciliation links between a design artifact revision and synchronized GitHub work.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "artifact_path", limit: 2048, null: false
    t.string "artifact_revision", limit: 255, null: false
    t.datetime "created_at", null: false
    t.string "issue_identity", limit: 512, null: false, comment: "Repository-qualified synchronized issue identity."
    t.string "issue_revision", limit: 255, comment: "Synchronized issue revision assessed for this association."
    t.bigint "project_id", null: false
    t.string "provenance", limit: 255, null: false, comment: "Structural evidence that established the local association."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_design_artifact_associations_on_account_id"
    t.index ["project_id", "artifact_path", "artifact_revision", "issue_identity"], name: "idx_design_artifact_associations_identity", unique: true
  end

  create_table "design_artifact_findings", comment: "Durable issue-tree traceability gaps found while reconciling repository design artifacts.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "artifact_path", limit: 2048, null: false
    t.datetime "covered_at", null: false, comment: "When the GitHub issue coverage used for this finding was read."
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: [], null: false
    t.string "fingerprint", limit: 64, null: false, comment: "Stable reconciliation finding identity for one artifact, revision, and state."
    t.bigint "project_id", null: false
    t.bigint "resolution_actor_id", comment: "User who last made the recorded finding decision."
    t.bigint "resolution_issue_id", comment: "Authorized existing or newly filed issue assigned to resolve this finding."
    t.jsonb "resolution_metadata", default: {}, null: false, comment: "Decision provenance, including cited revision and idempotency marker."
    t.text "resolution_reason", comment: "Required operator explanation for a non-automatic finding decision."
    t.string "resolution_state", comment: "Operator decision: assigned, deferred, dismissed, or verified."
    t.datetime "resolved_at"
    t.string "revision", limit: 255, null: false
    t.string "state", limit: 32, null: false, comment: "missing_tree, partial_tree, stale_metadata, deferred, or unverifiable."
    t.string "status", limit: 16, default: "open", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_design_artifact_findings_on_account_id"
    t.index ["project_id", "fingerprint"], name: "index_design_artifact_findings_on_project_id_and_fingerprint", unique: true
    t.index ["project_id", "status"], name: "index_design_artifact_findings_on_project_id_and_status"
    t.index ["resolution_actor_id"], name: "index_design_artifact_findings_on_resolution_actor_id"
    t.index ["resolution_issue_id"], name: "index_design_artifact_findings_on_resolution_issue_id"
    t.check_constraint "state::text = ANY (ARRAY['missing_tree'::character varying::text, 'partial_tree'::character varying::text, 'stale_metadata'::character varying::text, 'deferred'::character varying::text, 'unverifiable'::character varying::text])", name: "chk_design_artifact_findings_state"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying::text, 'assigned'::character varying::text, 'deferred'::character varying::text, 'dismissed'::character varying::text, 'resolved'::character varying::text])", name: "chk_design_artifact_findings_status"
  end

  create_table "design_delivery_authorizations", comment: "One-time owner approval and delegated delivery of an exact design revision.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "authorized_by_id"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.jsonb "criteria", default: [], null: false
    t.string "head_sha", limit: 40, null: false
    t.string "intent_revision", null: false
    t.bigint "issue_id", null: false
    t.string "last_outcome"
    t.string "merged_sha", limit: 40
    t.bigint "project_id", null: false
    t.bigint "pull_request_id", null: false
    t.string "repository", null: false
    t.bigint "repository_id", null: false
    t.datetime "revoked_at"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_design_delivery_authorizations_on_account_id"
    t.index ["authorized_by_id"], name: "index_design_delivery_authorizations_on_authorized_by_id"
    t.index ["issue_id"], name: "index_design_delivery_active_issue", unique: true, where: "(revoked_at IS NULL)"
    t.index ["issue_id"], name: "index_design_delivery_authorizations_on_issue_id"
    t.index ["project_id"], name: "index_design_delivery_authorizations_on_project_id"
    t.index ["pull_request_id"], name: "index_design_delivery_active_pr", unique: true, where: "(revoked_at IS NULL)"
    t.index ["pull_request_id"], name: "index_design_delivery_authorizations_on_pull_request_id"
  end

  create_table "dispatch_circuit_breakers", comment: "Account-level dispatch circuit breaker that halts scheduling when all providers fail simultaneously", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account this circuit breaker belongs to"
    t.datetime "circuit_opened_at", comment: "When the circuit was last opened"
    t.string "circuit_state", limit: 20, default: "closed", null: false, comment: "Current circuit state: closed, open, or half_open"
    t.datetime "created_at", null: false
    t.integer "half_open_failure_count", default: 0, null: false, comment: "Consecutive failures in half_open state"
    t.integer "half_open_success_count", default: 0, null: false, comment: "Consecutive successes in half_open state"
    t.datetime "last_evaluated_at", comment: "When the circuit was last evaluated"
    t.datetime "last_probe_at", comment: "When the last probe run was dispatched during half_open"
    t.bigint "last_probe_run_id", comment: "Agent run dispatched as the half_open probe; only this run's outcome counts toward the breaker's half_open counters so stale in-flight runs from before the circuit opened cannot close or re-open the breaker"
    t.jsonb "trip_metadata", default: {}, null: false, comment: "Failure statistics at the time the circuit was tripped"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_dispatch_circuit_breakers_on_account_id", unique: true
  end

  create_table "docker_hosts", comment: "Persisted Docker backend targets and readiness metadata for account-level run placement.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account that owns and may place runs onto this Docker host."
    t.string "backend_type", null: false, comment: "Docker backend type, such as local, remote, or swarm."
    t.string "callback_url", comment: "Paid proxy callback URL that containers on this host must reach."
    t.text "client_ca_key_pem", comment: "Encrypted CA private key PEM retained when Paid must generate a matching remote Docker server certificate."
    t.text "client_ca_pem", comment: "Encrypted CA certificate PEM used by Paid when connecting to this remote Docker daemon over TLS."
    t.text "client_certificate_pem", comment: "Encrypted client certificate PEM used by Paid when connecting to this remote Docker daemon over TLS."
    t.text "client_private_key_pem", comment: "Encrypted client private key PEM used by Paid when connecting to this remote Docker daemon over TLS."
    t.datetime "created_at", null: false
    t.string "daemon_architecture", comment: "Docker daemon architecture reported by readiness checks."
    t.string "daemon_summary", comment: "Short Docker daemon summary surfaced to operators."
    t.datetime "disabled_at", comment: "When the host was disabled for new placements while retaining historical ownership."
    t.string "display_name", null: false, comment: "Operator-facing label shown in the account admin UI."
    t.boolean "enabled", default: true, null: false, comment: "Whether new manual or automatic placements may target this host."
    t.string "endpoint", comment: "Docker daemon endpoint for remote hosts; blank for the local host."
    t.string "failing_check", comment: "Named readiness check currently failing, if any."
    t.boolean "fallback_eligible", default: true, null: false, comment: "Whether first-healthy fallback may use this host when the preferred host is unavailable."
    t.string "identifier", null: false, comment: "Stable host identifier persisted onto agent_runs.container_host for historical ownership."
    t.string "image_status", default: "unknown", null: false, comment: "Whether the required agent image is present and compatible."
    t.string "image_tag", default: "paid-agent:latest", null: false, comment: "Expected agent image tag for readiness checks and setup guidance."
    t.datetime "last_checked_at", comment: "Most recent readiness probe time."
    t.text "last_error", comment: "Last readiness or provisioning error surfaced to operators."
    t.datetime "last_ready_at", comment: "Most recent successful readiness probe time."
    t.jsonb "log_data"
    t.integer "manual_concurrency_limit", default: 1, null: false, comment: "Independent host-level run cap enforced separately from account, user, and project guardrails."
    t.jsonb "metadata", default: {}, null: false, comment: "Extensible host-scoped readiness and setup metadata."
    t.string "readiness_status", default: "unknown", null: false, comment: "Cached host readiness state shown in the admin control plane."
    t.string "required_infra_network_status", default: "unknown", null: false, comment: "Whether the unrestricted paid_internal Docker network (subscription-auth/direct-outbound runs) exists on the host."
    t.string "required_network_name", comment: "Docker network name the remote host must provide for disposable agent containers."
    t.string "required_network_status", default: "unknown", null: false, comment: "Whether the required Docker network exists on the host."
    t.text "server_certificate_pem", comment: "Encrypted server certificate PEM generated or uploaded for operator installation on the remote Docker daemon host."
    t.text "server_csr_pem", comment: "Encrypted server certificate signing request PEM generated for operator submission to their certificate authority."
    t.text "server_private_key_pem", comment: "Encrypted server private key PEM generated for manual installation on the remote Docker daemon host."
    t.datetime "updated_at", null: false
    t.index ["account_id", "enabled"], name: "index_docker_hosts_on_account_id_and_enabled"
    t.index ["account_id", "fallback_eligible"], name: "index_docker_hosts_on_account_id_and_fallback_eligible"
    t.index ["account_id", "identifier"], name: "index_docker_hosts_on_account_id_and_identifier", unique: true
  end

  create_table "egress_allowlist_entries", comment: "Tenant-managed host allowlist entries that resolve into an agent run's egress policy snapshot.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "disabled_at"
    t.boolean "enabled", default: true, null: false
    t.string "host_pattern", limit: 255, null: false, comment: "Hostname pattern. Supports exact hosts and leading-wildcard subdomains (e.g. *.packages.example.com)."
    t.jsonb "log_data"
    t.integer "port", comment: "Optional destination port. When null, applies to standard ports for the scheme."
    t.bigint "project_id"
    t.text "reason", comment: "Operator-provided justification shown in audit and UI."
    t.string "scheme", limit: 10, comment: "Optional scheme filter. Allowed values: http, https. When null, applies to both."
    t.string "source_kind", limit: 20, default: "tenant", null: false, comment: "Origin of the entry (tenant, platform, operator_override) for provenance rendering on agent runs."
    t.datetime "updated_at", null: false
    t.index "account_id, host_pattern, COALESCE(scheme, ''::character varying), COALESCE(port, '-1'::integer)", name: "idx_egress_allowlist_entries_account_host_unique", unique: true, where: "(project_id IS NULL)"
    t.index "project_id, host_pattern, COALESCE(scheme, ''::character varying), COALESCE(port, '-1'::integer)", name: "idx_egress_allowlist_entries_project_host_unique", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["account_id", "enabled"], name: "idx_egress_allowlist_entries_account_enabled"
    t.index ["account_id", "project_id"], name: "idx_egress_allowlist_entries_account_project_scope", comment: "Account/project scope lookup used by per-run egress policy resolution."
    t.index ["created_by_id"], name: "index_egress_allowlist_entries_on_created_by_id"
    t.index ["project_id", "enabled"], name: "idx_egress_allowlist_entries_project_enabled"
    t.check_constraint "host_pattern IS NOT NULL", name: "chk_egress_allowlist_entries_host_present"
    t.check_constraint "port IS NULL OR port > 0 AND port <= 65535", name: "chk_egress_allowlist_entries_port_range"
    t.check_constraint "scheme IS NULL OR (scheme::text = ANY (ARRAY['http'::character varying::text, 'https'::character varying::text]))", name: "chk_egress_allowlist_entries_scheme_valid"
    t.check_constraint "source_kind::text = ANY (ARRAY['tenant'::character varying::text, 'platform'::character varying::text, 'operator_override'::character varying::text])", name: "chk_egress_allowlist_entries_source_kind_valid"
  end

  create_table "egress_security_events", comment: "Audit trail for blocked outbound traffic and redacted secret-extraction attempts captured by the agent container egress gateway.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id"
    t.datetime "created_at", null: false
    t.string "destination_host", limit: 255
    t.integer "destination_port"
    t.bigint "egress_allowlist_entry_id", comment: "Optional reference to the matching allowlist entry that triggered the event."
    t.string "event_kind", limit: 40, null: false, comment: "Type of security event: denied_egress, redacted_secret_extraction, allowlist_match."
    t.string "matched_rule", limit: 255, comment: "Free-form rule description surfaced in the agent-run audit view."
    t.datetime "occurred_at", null: false
    t.bigint "project_id"
    t.text "redacted_evidence", comment: "Redacted snippet or fingerprint used to trigger the block. Never contains raw secret material."
    t.string "scheme", limit: 10
    t.string "severity", limit: 20, default: "info", null: false, comment: "Severity for filtering on the audit surface: info, warn, critical."
    t.string "source_layer", limit: 40, default: "gateway", null: false, comment: "Which layer emitted the event: gateway, broker, firewall."
    t.datetime "updated_at", null: false
    t.index ["account_id", "occurred_at"], name: "idx_egress_security_events_account_recent", order: { occurred_at: :desc }
    t.index ["agent_run_id", "occurred_at"], name: "idx_egress_security_events_run_recent", order: { occurred_at: :desc }
    t.index ["egress_allowlist_entry_id"], name: "index_egress_security_events_on_egress_allowlist_entry_id"
    t.index ["event_kind"], name: "index_egress_security_events_on_event_kind"
    t.index ["project_id", "occurred_at"], name: "idx_egress_security_events_project_recent", order: { occurred_at: :desc }
    t.check_constraint "destination_port IS NULL OR destination_port > 0 AND destination_port <= 65535", name: "chk_egress_security_events_port_range"
    t.check_constraint "event_kind::text = ANY (ARRAY['denied_egress'::character varying::text, 'redacted_secret_extraction'::character varying::text, 'allowlist_match'::character varying::text])", name: "chk_egress_security_events_kind_valid"
    t.check_constraint "scheme IS NULL OR (scheme::text = ANY (ARRAY['http'::character varying::text, 'https'::character varying::text]))", name: "chk_egress_security_events_scheme_valid"
    t.check_constraint "severity::text = ANY (ARRAY['info'::character varying::text, 'warn'::character varying::text, 'critical'::character varying::text])", name: "chk_egress_security_events_severity_valid"
  end

  create_table "exception_incidents", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "action_taken", default: "logged", null: false
    t.text "backtrace"
    t.jsonb "context", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "exception_class", null: false
    t.bigint "filing_project_id", comment: "Repository owning remediation; affected project remains project_id."
    t.string "fingerprint", null: false
    t.integer "github_issue_number"
    t.string "github_issue_url"
    t.datetime "last_occurred_at", null: false
    t.jsonb "log_data"
    t.text "message", null: false
    t.integer "occurrence_count", default: 1, null: false
    t.bigint "project_id"
    t.datetime "resolved_at"
    t.string "severity", default: "p2", null: false
    t.string "status", default: "open", null: false
    t.string "subsystem", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "fingerprint"], name: "index_exception_incidents_on_dedup", unique: true
    t.index ["account_id", "status"], name: "index_exception_incidents_on_status"
    t.index ["account_id", "subsystem"], name: "index_exception_incidents_on_subsystem"
    t.index ["filing_project_id"], name: "index_exception_incidents_on_filing_project_id"
    t.index ["project_id"], name: "index_exception_incidents_on_project"
    t.index ["severity"], name: "index_exception_incidents_on_severity"
  end

  create_table "execution_audit_events", comment: "Append-only execution infrastructure/security audit trail (RDR-061). Rows are never updated after insert; secret-shaped metadata is rejected at the model layer.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Owning account; the tenant scope for row-level security."
    t.string "actor_id", limit: 100, comment: "Actor identifier within actor_type; free text so system actors don't need a users row."
    t.string "actor_type", limit: 50, comment: "Actor category: user, system, agent, job, runner."
    t.bigint "agent_run_id", comment: "Agent run the event concerns, when the event is run-scoped."
    t.bigint "apple_verification_attempt_id", comment: "Apple verification attempt the append-only event concerns."
    t.string "backend", limit: 64, comment: "Container backend identifier that executed or was targeted by the event."
    t.string "correlation_id", limit: 255, comment: "Cross-system correlation id (e.g. Temporal workflow id) for tracing an event across subsystems."
    t.datetime "created_at", null: false
    t.jsonb "credential_classes", default: [], null: false, comment: "Non-secret credential source classes involved (proxy_restricted, subscription_auth, direct_outbound), never raw credential values."
    t.string "event_name", limit: 100, null: false, comment: "Namespaced execution/security event name, e.g. container.provisioned, credential.materialized."
    t.integer "event_version", default: 1, null: false, comment: "Schema version of this event's payload shape."
    t.string "image_digest", limit: 128, comment: "Content-addressable image digest (e.g. sha256:...), when resolvable."
    t.string "image_reference", limit: 255, comment: "Container image reference (repository:tag) used for the run, when applicable."
    t.jsonb "metadata", default: {}, null: false, comment: "Additional secret-free event context; rejected at the model layer if it contains secret-shaped keys or values."
    t.jsonb "network_policy", default: {}, null: false, comment: "Secret-free network policy snapshot (mode, firewall, allow_destinations) applied at event time."
    t.datetime "occurred_at", null: false, comment: "When the underlying event happened; may predate created_at for buffered telemetry."
    t.bigint "project_id", comment: "Owning project, when the event is project-scoped."
    t.string "resource_id", limit: 255, comment: "Identifier of the primary resource this event concerns."
    t.string "resource_type", limit: 50, comment: "Type of the primary resource this event concerns (container, workspace_volume, service_container, network)."
    t.integer "run_attempt", comment: "Attempt/iteration number of the agent run when the event occurred, when applicable."
    t.string "runner_key", limit: 64, comment: "Provider/runner key (claude, codex, gemini, copilot), when the event is runner-specific."
    t.index ["account_id", "created_at"], name: "idx_execution_audit_events_account_created"
    t.index ["agent_run_id"], name: "index_execution_audit_events_on_agent_run_id"
    t.index ["apple_verification_attempt_id"], name: "index_execution_audit_events_on_apple_verification_attempt_id"
    t.index ["correlation_id"], name: "idx_execution_audit_events_correlation_id"
    t.index ["created_at"], name: "idx_execution_audit_events_created_at_brin", using: :brin
    t.index ["event_name"], name: "idx_execution_audit_events_event_name"
    t.index ["image_reference"], name: "idx_execution_audit_events_image_reference"
    t.index ["project_id"], name: "index_execution_audit_events_on_project_id"
    t.index ["resource_type", "resource_id"], name: "idx_execution_audit_events_resource"
    t.index ["runner_key"], name: "idx_execution_audit_events_runner_key"
  end

  create_table "execution_controls", comment: "Execution disable controls for global, account, project, runner, and backend scopes.", force: :cascade do |t|
    t.bigint "account_id", comment: "Account target when scope=account."
    t.datetime "created_at", null: false
    t.datetime "disabled_at", comment: "When the control was last cleared."
    t.bigint "docker_host_id", comment: "Docker host target when scope=backend."
    t.boolean "enabled", default: false, null: false, comment: "Whether new execution is currently disabled for the scope."
    t.datetime "enabled_at", comment: "When the control last became active."
    t.jsonb "metadata", default: {}, null: false, comment: "Structured metadata for audit context and affected-run tracking."
    t.string "mode", default: "capacity", null: false, comment: "Disable mode: emergency cancels active runs; capacity parks them."
    t.bigint "project_id", comment: "Project target when scope=project."
    t.text "reason", comment: "Operator-supplied reason for the current disable state."
    t.bigint "runner_id", comment: "Runner target when scope=runner."
    t.string "scope", null: false, comment: "Scope controlled by this row: global, account, project, runner, or backend."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "idx_execution_controls_account_scope", unique: true, where: "((scope)::text = 'account'::text)"
    t.index ["account_id"], name: "index_execution_controls_on_account_id"
    t.index ["docker_host_id"], name: "idx_execution_controls_backend_scope", unique: true, where: "((scope)::text = 'backend'::text)"
    t.index ["docker_host_id"], name: "index_execution_controls_on_docker_host_id"
    t.index ["enabled"], name: "index_execution_controls_on_enabled"
    t.index ["project_id"], name: "idx_execution_controls_project_scope", unique: true, where: "((scope)::text = 'project'::text)"
    t.index ["project_id"], name: "index_execution_controls_on_project_id"
    t.index ["runner_id"], name: "idx_execution_controls_runner_scope", unique: true, where: "((scope)::text = 'runner'::text)"
    t.index ["runner_id"], name: "index_execution_controls_on_runner_id"
    t.index ["scope"], name: "idx_execution_controls_global_scope_singleton", unique: true, where: "((scope)::text = 'global'::text)"
    t.index ["scope"], name: "index_execution_controls_on_scope"
  end

  create_table "execution_reservations", comment: "Scheduler-owned capacity promises and fenced admission; physical resource ownership remains separate.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "admitted_at", precision: nil
    t.bigint "agent_run_id"
    t.string "capacity_class", default: "background", null: false
    t.datetime "cleanup_verified_at", precision: nil
    t.datetime "completed_at", precision: nil
    t.integer "concurrency_units", default: 1, null: false
    t.string "container_host", null: false
    t.bigint "cpu_quota", null: false
    t.datetime "created_at", null: false
    t.string "defer_reason"
    t.bigint "disk_bytes", null: false
    t.string "dispatch_job_id"
    t.datetime "execution_deadline_at", precision: nil
    t.integer "execution_timeout_seconds", null: false
    t.integer "generation", null: false
    t.string "idempotency_key", null: false
    t.string "kind", null: false
    t.datetime "last_dispatched_at", precision: nil
    t.bigint "memory_bytes", null: false
    t.uuid "permit_nonce", default: -> { "gen_random_uuid()" }, null: false
    t.integer "pids_limit", null: false
    t.integer "priority", null: false, comment: "Comparable tier assigned by the existing scheduler policy, never by an arbitrary workload payload."
    t.string "profile_name", null: false
    t.integer "profile_version", null: false
    t.bigint "project_id", null: false
    t.uuid "public_id", default: -> { "gen_random_uuid()" }, null: false
    t.datetime "request_expires_at", precision: nil, null: false
    t.datetime "requested_at", precision: nil, null: false
    t.bigint "review_dependency_build_id"
    t.string "source_identity", null: false
    t.datetime "started_at", precision: nil
    t.string "state", default: "requested", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["account_id", "idempotency_key"], name: "idx_execution_reservations_idempotency", unique: true
    t.index ["agent_run_id", "generation"], name: "idx_execution_reservations_agent_generation", unique: true, where: "(agent_run_id IS NOT NULL)"
    t.index ["container_host", "capacity_class"], name: "idx_execution_reservations_waiting_claim", unique: true, where: "((state)::text = 'waiting'::text)"
    t.index ["container_host", "priority", "requested_at"], name: "idx_execution_reservations_pending_order", where: "((state)::text = ANY (ARRAY[('requested'::character varying)::text, ('waiting'::character varying)::text]))"
    t.index ["project_id"], name: "index_execution_reservations_on_project_id"
    t.index ["public_id"], name: "index_execution_reservations_on_public_id", unique: true
    t.index ["review_dependency_build_id", "generation"], name: "idx_execution_reservations_image_generation", unique: true, where: "(review_dependency_build_id IS NOT NULL)"
    t.index ["state", "request_expires_at"], name: "idx_execution_reservations_expiry"
    t.index ["user_id"], name: "index_execution_reservations_on_user_id"
    t.check_constraint "(state::text <> ALL (ARRAY['released'::character varying::text, 'expired'::character varying::text, 'cancelled'::character varying::text])) OR completed_at IS NOT NULL", name: "execution_reservations_terminal_time"
    t.check_constraint "capacity_class::text = ANY (ARRAY['control_plane'::character varying::text, 'interactive'::character varying::text, 'background'::character varying::text])", name: "execution_reservations_capacity_class"
    t.check_constraint "cpu_quota > 0 AND memory_bytes > 0 AND disk_bytes > 0 AND concurrency_units > 0 AND pids_limit > 0 AND execution_timeout_seconds > 0 AND profile_version > 0 AND generation > 0", name: "execution_reservations_positive_profile"
    t.check_constraint "kind::text <> 'review_dependency_image'::text OR request_expires_at <= (requested_at + 'PT1H'::interval)", name: "execution_reservations_image_queue_bound"
    t.check_constraint "kind::text = 'agent_run'::text AND agent_run_id IS NOT NULL AND review_dependency_build_id IS NULL OR kind::text = 'review_dependency_image'::text AND review_dependency_build_id IS NOT NULL AND agent_run_id IS NULL", name: "execution_reservations_typed_owner"
    t.check_constraint "request_expires_at > requested_at", name: "execution_reservations_finite_request"
    t.check_constraint "state::text <> 'running'::text OR started_at IS NOT NULL AND execution_deadline_at IS NOT NULL AND execution_deadline_at > started_at", name: "execution_reservations_running_deadline"
    t.check_constraint "state::text = ANY (ARRAY['requested'::character varying::text, 'waiting'::character varying::text, 'admitted'::character varying::text, 'running'::character varying::text, 'cleanup_pending'::character varying::text, 'released'::character varying::text, 'expired'::character varying::text, 'cancelled'::character varying::text])", name: "execution_reservations_state"
  end

  create_table "execution_resource_cleanups", comment: "Durable retry queue for cleanup of runner-managed external execution resources.", force: :cascade do |t|
    t.bigint "account_id", comment: "Owning account when known."
    t.bigint "agent_run_id", comment: "Owning agent run when known."
    t.integer "attempts", default: 0, null: false, comment: "Number of failed cleanup attempts."
    t.datetime "completed_at", comment: "When cleanup was confirmed complete."
    t.datetime "created_at", null: false
    t.datetime "last_attempted_at", comment: "When cleanup was last attempted."
    t.text "last_error", comment: "Last transient cleanup error."
    t.datetime "next_attempt_at", null: false, comment: "When the cleanup should be retried next."
    t.jsonb "ownership_tags", default: {}, null: false, comment: "Stable Paid ownership tags copied from the live resource or provisioning intent."
    t.bigint "project_id", comment: "Owning project when known."
    t.string "provider_resource_host", limit: 200, default: "", null: false, comment: "Owning backend host when applicable; blank when the provider has no host-local identity."
    t.string "provider_resource_id", limit: 200, null: false, comment: "Provider identifier of the resource to delete."
    t.bigint "provisioning_intent_id", comment: "Crash-window provisioning intent that led to this cleanup request, when present."
    t.string "resource_kind", limit: 100, null: false, comment: "Runner-declared resource kind."
    t.string "runner_type", limit: 50, null: false, comment: "Runner type used to clean up the resource."
    t.string "status", limit: 50, default: "pending", null: false, comment: "Cleanup queue state: pending | completed."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_execution_resource_cleanups_on_account_id"
    t.index ["agent_run_id"], name: "index_execution_resource_cleanups_on_agent_run_id"
    t.index ["project_id"], name: "index_execution_resource_cleanups_on_project_id"
    t.index ["provisioning_intent_id"], name: "index_execution_resource_cleanups_on_provisioning_intent_id"
    t.index ["runner_type", "resource_kind", "provider_resource_id", "provider_resource_host"], name: "index_execution_resource_cleanups_on_provider_reference", unique: true
    t.index ["status", "next_attempt_at"], name: "index_execution_resource_cleanups_on_status_and_next_attempt_at"
  end

  create_table "execution_resource_ledger_entries", comment: "Durable ledger of externally provisioned execution resources (containers, sidecars, workspaces, networks, tunnels, temporary storage) tracked across their provisioning-to-cleanup lifecycle.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "activated_at", comment: "When the resource transitioned to active."
    t.bigint "agent_run_id"
    t.bigint "apple_verification_attempt_id", comment: "Apple verification attempt that owns this external resource."
    t.string "backend", limit: 64, comment: "Backend or provider identifier for the runner, e.g. local, ecs, gke."
    t.integer "cleanup_attempts", default: 0, null: false, comment: "Number of cleanup attempts made for this resource."
    t.datetime "cleanup_failed_at", comment: "When the most recent cleanup attempt failed."
    t.datetime "cleanup_last_attempted_at", comment: "Timestamp of the most recent cleanup attempt."
    t.text "cleanup_last_error", comment: "Error message from the most recent failed cleanup attempt."
    t.datetime "cleanup_requested_at", comment: "When cleanup was first requested for the resource."
    t.datetime "created_at", null: false
    t.datetime "deleted_at", comment: "When the resource was confirmed deleted."
    t.datetime "orphaned_at", comment: "When the resource was flagged as orphaned."
    t.bigint "project_id"
    t.string "provider_resource_id", limit: 255, comment: "Provider-assigned identifier for the resource (container ID, volume ID, tunnel ID, etc.)."
    t.string "resource_kind", limit: 32, null: false, comment: "Category of resource: primary_environment, service, sidecar, workspace, network, preview_tunnel, temporary_storage."
    t.integer "run_attempt", comment: "Attempt number of the agent run that requested this resource, when applicable."
    t.jsonb "runner_handle", default: {}, null: false, comment: "Serialized ExecutionRunners::RunnerHandle reference used to locate the resource for cleanup/reconciliation."
    t.string "runner_type", limit: 64, null: false, comment: "Execution runner that owns this resource, e.g. docker, kubernetes."
    t.string "status", limit: 32, default: "provisioning", null: false, comment: "Lifecycle status: provisioning, active, cleanup_pending, deleted, orphaned, cleanup_failed."
    t.jsonb "tags", default: {}, null: false, comment: "Non-secret ownership/labeling tags attached to the resource. Never stores secret values."
    t.datetime "updated_at", null: false
    t.index ["account_id", "created_at"], name: "idx_execution_resource_ledger_account_recent", order: { created_at: :desc }
    t.index ["agent_run_id"], name: "index_execution_resource_ledger_entries_on_agent_run_id"
    t.index ["apple_verification_attempt_id"], name: "idx_on_apple_verification_attempt_id_e813c02e05"
    t.index ["project_id"], name: "index_execution_resource_ledger_entries_on_project_id"
    t.index ["resource_kind"], name: "index_execution_resource_ledger_entries_on_resource_kind"
    t.index ["runner_type", "backend", "provider_resource_id"], name: "idx_execution_resource_ledger_provider_identity", unique: true, where: "(provider_resource_id IS NOT NULL)", nulls_not_distinct: true
    t.index ["status"], name: "index_execution_resource_ledger_entries_on_status"
    t.check_constraint "cleanup_attempts >= 0", name: "chk_execution_resource_ledger_cleanup_attempts_nonneg"
    t.check_constraint "resource_kind::text = ANY (ARRAY['primary_environment'::character varying::text, 'service'::character varying::text, 'sidecar'::character varying::text, 'workspace'::character varying::text, 'network'::character varying::text, 'preview_tunnel'::character varying::text, 'temporary_storage'::character varying::text, 'verification_vm'::character varying::text])", name: "chk_execution_resource_ledger_kind_valid"
    t.check_constraint "status::text = ANY (ARRAY['provisioning'::character varying::text, 'active'::character varying::text, 'cleanup_pending'::character varying::text, 'deleted'::character varying::text, 'orphaned'::character varying::text, 'cleanup_failed'::character varying::text])", name: "chk_execution_resource_ledger_status_valid"
  end

  create_table "execution_resources", comment: "Durable execution-resource ledger rows tracked against provider state for reconciliation and cleanup retry.", force: :cascade do |t|
    t.bigint "account_id", comment: "Owning account for resources linked to a known Paid account."
    t.datetime "adopted_at"
    t.bigint "agent_run_id", comment: "Agent run that owns the tracked environment when the resource is tied to a specific run."
    t.datetime "cleaned_at"
    t.integer "cleanup_attempts", default: 0, null: false, comment: "How many durable cleanup retries have been recorded for this row."
    t.datetime "created_at", null: false
    t.string "host", default: "", null: false, comment: "Owning backend host or empty string when the provider has no host dimension."
    t.string "identifier", null: false, comment: "Provider-native resource identifier."
    t.string "last_cleanup_error", comment: "Last cleanup failure message recorded for retry."
    t.string "last_cleanup_error_class", comment: "Class name of the last cleanup failure recorded for retry."
    t.datetime "last_cleanup_failed_at"
    t.jsonb "metadata", default: {}, null: false, comment: "Provider-specific reconciliation metadata."
    t.datetime "next_cleanup_at"
    t.bigint "project_id", comment: "Owning project for resources linked to a known Paid project."
    t.datetime "reconciled_at"
    t.boolean "reduced_confidence", default: false, null: false, comment: "True when reconciliation had to degrade without provider list/tag support."
    t.string "resource_type", null: false, comment: "Tracked execution resource type: environment or workspace."
    t.jsonb "runner_handle", comment: "Persisted RunnerHandle used for handle-based cleanup when provider listing is unavailable."
    t.string "runner_type", null: false, comment: "Execution runner/provider type that owns the resource."
    t.string "state", default: "active", null: false, comment: "Ledger lifecycle state: active, cleanup_pending, or cleaned."
    t.jsonb "tags", default: {}, null: false, comment: "Provider-reported labels/tags captured for reconciliation and orphan adoption."
    t.datetime "updated_at", null: false
    t.string "workspace_ref", comment: "Opaque workspace reference carried by the runner handle for cleanup and reconciliation."
    t.index ["account_id"], name: "index_execution_resources_on_account_id"
    t.index ["agent_run_id", "resource_type"], name: "idx_execution_resources_agent_run_resource_type", unique: true, where: "(agent_run_id IS NOT NULL)"
    t.index ["agent_run_id"], name: "index_execution_resources_on_agent_run_id"
    t.index ["project_id"], name: "index_execution_resources_on_project_id"
    t.index ["runner_type", "host", "identifier"], name: "idx_execution_resources_provider_identity", unique: true
    t.index ["state", "next_cleanup_at"], name: "idx_execution_resources_cleanup_schedule"
  end

  create_table "execution_usages", comment: "Per-run infrastructure usage summary used to estimate cloud-provider cost separately from LLM token cost.", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.integer "billed_duration_seconds", default: 0, null: false, comment: "Cloud-billed lifetime of the resource in seconds (terminated_at - provisioned_at)."
    t.datetime "completed_at", comment: "When the agent finished executing."
    t.datetime "created_at", null: false
    t.datetime "execution_started_at", comment: "When the agent began executing inside the resource (often equal to or shortly after provisioned_at)."
    t.integer "infra_cost_cents", default: 0, null: false, comment: "Estimated (today) or provider-reported (later) infrastructure cost for this run."
    t.string "provider_resource_id", limit: 255, comment: "Cloud-provider resource identifier for cost reconciliation (Fly Machine ID, Cloud Run execution ID, etc.)."
    t.datetime "provisioned_at", null: false, comment: "When the run's cloud resource was first provisioned."
    t.integer "rate_cents_per_hour", default: 0, null: false, comment: "Snapshotted rate used for the estimate so later env changes do not re-price this row."
    t.decimal "requested_cpu_cores", precision: 6, scale: 3, comment: "CPU cores requested from the cloud provider at admission."
    t.integer "requested_disk_gb", comment: "Disk requested from the cloud provider at admission, in GiB."
    t.integer "requested_memory_mib", comment: "Memory requested from the cloud provider at admission, in MiB."
    t.string "runner_backend", limit: 64, null: false, comment: "Execution runner/backend key used for per-host rate resolution (e.g. local, fly_machine)."
    t.datetime "terminated_at", null: false, comment: "When the cloud resource was torn down; provider-billed runtime ends here."
    t.string "termination_reason", limit: 20, null: false, comment: "Reason the cloud resource terminated: completed, cancelled, timed_out, failed, evicted."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_execution_usages_on_agent_run_id"
    t.index ["runner_backend"], name: "index_execution_usages_on_runner_backend"
    t.index ["terminated_at"], name: "index_execution_usages_on_terminated_at"
    t.check_constraint "(completed_at IS NULL OR completed_at >= provisioned_at) AND terminated_at >= provisioned_at", name: "chk_execution_usages_timestamps_ordered"
    t.check_constraint "billed_duration_seconds >= 0", name: "chk_execution_usages_billed_duration_nonneg"
    t.check_constraint "infra_cost_cents >= 0", name: "chk_execution_usages_infra_cost_nonneg"
    t.check_constraint "rate_cents_per_hour >= 0", name: "chk_execution_usages_rate_nonneg"
    t.check_constraint "termination_reason::text = ANY (ARRAY['completed'::character varying::text, 'cancelled'::character varying::text, 'timed_out'::character varying::text, 'failed'::character varying::text, 'evicted'::character varying::text])", name: "chk_execution_usages_termination_reason_valid"
  end

  create_table "explicit_preferences", comment: "Explicit user statements retained for their confirmed scope; never inferred from interaction data.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Tenant that owns this preference."
    t.bigint "chat_session_id", comment: "Exploration conversation that supplied the statement, when applicable."
    t.datetime "created_at", null: false
    t.bigint "feature_intent_id", comment: "Feature target when the user explicitly chose feature scope."
    t.bigint "project_id", comment: "Project target when the user explicitly chose project or feature scope."
    t.bigint "recorded_by_id", null: false, comment: "Collaborator who confirmed the statement and scope."
    t.string "scope", limit: 20, null: false, comment: "Confirmed scope: user, project, or feature."
    t.text "statement", null: false, comment: "Verbatim explicit preference statement supplied by the user."
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false, comment: "User whose explicit preference this is."
    t.index ["account_id", "user_id", "scope"], name: "index_explicit_preferences_on_account_id_and_user_id_and_scope"
    t.index ["chat_session_id"], name: "index_explicit_preferences_on_chat_session_id"
    t.index ["feature_intent_id"], name: "index_explicit_preferences_on_feature_intent_id"
    t.index ["project_id", "scope"], name: "index_explicit_preferences_on_project_id_and_scope"
    t.index ["recorded_by_id"], name: "index_explicit_preferences_on_recorded_by_id"
    t.index ["user_id"], name: "index_explicit_preferences_on_user_id"
    t.check_constraint "scope::text = ANY (ARRAY['user'::character varying::text, 'project'::character varying::text, 'feature'::character varying::text])", name: "explicit_preferences_scope"
  end

  create_table "external_connector_events", comment: "Events ingested from external connectors (Jira, Linear, Slack, etc.) for coexistence workflows.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account this connector event belongs to."
    t.string "connector_key", null: false, comment: "Connector source key from Interop::Catalog (e.g. jira, linear, slack)."
    t.datetime "created_at", null: false
    t.string "event_type", null: false, comment: "Connector-specific event type (e.g. issue_created, pipeline_completed, message_posted)."
    t.string "external_event_id", null: false, comment: "Unique event ID from the external system, used for deduplication."
    t.jsonb "normalized_data", default: {}, comment: "Normalized data extracted from the payload for query and comparison."
    t.datetime "occurred_at", comment: "Timestamp when the event occurred in the external system."
    t.jsonb "payload", default: {}, null: false, comment: "Raw event payload from the external system."
    t.datetime "processed_at", comment: "Timestamp when the event was processed by Paid."
    t.bigint "project_id", null: false, comment: "Project this connector event belongs to."
    t.string "status", default: "pending", null: false, comment: "Processing status: pending, processed, failed."
    t.datetime "updated_at", null: false
    t.index ["account_id", "connector_key"], name: "idx_connector_events_account_connector"
    t.index ["occurred_at"], name: "idx_connector_events_occurred_at"
    t.index ["project_id", "connector_key", "event_type"], name: "idx_connector_events_project_connector_type"
    t.index ["project_id", "connector_key", "external_event_id"], name: "idx_connector_events_project_external_id", unique: true
    t.index ["status", "created_at"], name: "idx_connector_events_status_created"
  end

  create_table "facet_confidence_evaluation_label_revisions", comment: "Post-unblinding corrections to frozen reference judgments; originals remain immutable.", force: :cascade do |t|
    t.text "cited_evidence_reference", null: false
    t.datetime "created_at", null: false
    t.bigint "facet_confidence_evaluation_label_id", null: false
    t.string "intent_band", null: false
    t.string "readiness", null: false
    t.text "reason", null: false
    t.datetime "recorded_at", null: false
    t.bigint "recorded_by_id", null: false
    t.string "technical_band", null: false
    t.datetime "updated_at", null: false
    t.string "verdict", null: false
    t.index ["facet_confidence_evaluation_label_id"], name: "idx_on_facet_confidence_evaluation_label_id_937c99e1eb"
    t.index ["recorded_by_id"], name: "idx_on_recorded_by_id_ecd32ab3df"
  end

  create_table "facet_confidence_evaluation_labels", comment: "Durable blinded reference judgment for one corpus case of a facet-confidence closeout evaluation: save/resume state per case (#4596).", force: :cascade do |t|
    t.string "case_id", null: false, comment: "Case id inside the frozen corpus manifest."
    t.text "cited_evidence_reference", comment: "One evidence reference from the case cited by the judge."
    t.datetime "created_at", null: false
    t.bigint "facet_confidence_evaluation_id", null: false, comment: "Owning evaluation."
    t.string "intent_band", comment: "unknown | below_threshold | at_or_above_threshold; set when labeled."
    t.string "readiness", comment: "ready | not_ready; must follow the judged bands; set when labeled."
    t.text "reason", comment: "Judge's reason for the judgment."
    t.datetime "recorded_at", null: false, comment: "When the judgment (or last save) was recorded."
    t.bigint "recorded_by_id", null: false, comment: "Authenticated operator who recorded the judgment."
    t.string "state", default: "pending", null: false, comment: "pending | labeled | skipped. Skipped cases are never counted as completed and block freeze."
    t.string "technical_band", comment: "unknown | below_threshold | at_or_above_threshold; set when labeled."
    t.datetime "updated_at", null: false
    t.string "verdict", comment: "completed | clarification_needed | unknown; set when labeled."
    t.index ["facet_confidence_evaluation_id", "case_id"], name: "idx_facet_confidence_evaluation_labels_case", unique: true, comment: "One durable judgment row per case: saves update in place, giving durable save/resume."
    t.index ["recorded_by_id"], name: "index_facet_confidence_evaluation_labels_on_recorded_by_id"
  end

  create_table "facet_confidence_evaluations", comment: "Facet-confidence closeout evaluation (#4596): one blinded reference-judgment session per originating closeout (issue, frozen corpus digest, source revision) over the shipped RDR-070 corpus.", force: :cascade do |t|
    t.bigint "collection_issue_id", comment: "Open native child that currently owns the typed reference-collection prerequisite."
    t.string "collection_prerequisite_identity", comment: "Typed prerequisite occurrence reconciled by this reference collection."
    t.string "corpus_digest", null: false, comment: "SHA-256 of the frozen corpus manifest content; changing the corpus starts a new evidence generation."
    t.string "corpus_path", null: false, comment: "Repository-relative path of the frozen corpus manifest."
    t.string "corpus_version", null: false, comment: "Frozen corpus version pinned at start."
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false, comment: "Authenticated operator who started the evaluation and is its sole reference judge."
    t.bigint "issue_id", null: false, comment: "Originating partial-closeout work item; links the evaluation and its report back to the Inbox item."
    t.datetime "labels_frozen_at", comment: "Set by the explicit freeze action; frozen expectations stay hidden until then."
    t.string "model_version", null: false, comment: "Model version pinned at start."
    t.bigint "project_id", null: false, comment: "Project whose closeout is evaluated; also the authorization boundary."
    t.jsonb "report", default: {}, null: false, comment: "Compiled reproducible report (identities, judgments, measures, provenance)."
    t.text "report_markdown", comment: "Rendered markdown of the reproducible report."
    t.string "rubric_version", null: false, comment: "Rubric version pinned at start."
    t.string "source_revision", comment: "Closeout source revision pinned at start; a changed revision starts a new evidence generation."
    t.string "status", default: "labeling", null: false, comment: "labeling | frozen (see FacetConfidenceEvaluation::STATUSES)."
    t.datetime "updated_at", null: false
    t.index ["collection_issue_id"], name: "index_facet_confidence_evaluations_on_collection_issue_id"
    t.index ["created_by_id"], name: "index_facet_confidence_evaluations_on_created_by_id"
    t.index ["issue_id", "corpus_digest", "source_revision"], name: "idx_facet_confidence_evaluations_one_per_closeout_generation", unique: true, nulls_not_distinct: true, comment: "Repeated Start/Resume actions reuse the same evaluation for the same evidence generation (issue, corpus digest, source revision)."
    t.index ["issue_id"], name: "index_facet_confidence_evaluations_on_issue_id"
    t.index ["project_id"], name: "index_facet_confidence_evaluations_on_project_id"
  end

  create_table "failure_classifications", comment: "Persisted failure classification and chosen recovery action for coordination learning", force: :cascade do |t|
    t.jsonb "action_params", default: {}, null: false, comment: "Parameters passed to the chosen recovery action"
    t.jsonb "action_result", default: {}, null: false, comment: "Outcome of executing the recovery action"
    t.string "action_status", limit: 30, default: "pending", null: false, comment: "Lifecycle: pending, executing, completed, skipped"
    t.bigint "agent_run_id", null: false
    t.string "chosen_action", limit: 50, null: false, comment: "Recovery action selected from coordination policy"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "executed_at"
    t.string "failure_category", limit: 50, null: false, comment: "Classified failure type (e.g. provider_error, timeout, auth_failure)"
    t.jsonb "failure_context", default: {}, null: false, comment: "Structured details about the failure (error message, provider, etc.)"
    t.string "failure_subcategory", limit: 100, comment: "Optional finer-grained classification"
    t.string "parent_workflow_id", limit: 255, comment: "Workflow context for coordinated recovery"
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.index ["action_status"], name: "index_failure_classifications_on_action_status"
    t.index ["agent_run_id"], name: "index_failure_classifications_on_agent_run_id"
    t.index ["chosen_action"], name: "index_failure_classifications_on_chosen_action"
    t.index ["failure_category"], name: "index_failure_classifications_on_failure_category"
    t.index ["parent_workflow_id"], name: "index_failure_classifications_on_parent_workflow_id"
    t.index ["project_id", "created_at"], name: "idx_failure_classifications_project_created"
  end

  create_table "feature_intent_approval_revisions", comment: "Immutable RDR-066 approval snapshots for feature intent design revisions.", force: :cascade do |t|
    t.datetime "approved_at", null: false, comment: "When the authorized human approved this design revision."
    t.bigint "approved_by_id", null: false
    t.datetime "created_at", null: false
    t.bigint "feature_intent_id", null: false
    t.jsonb "pr_heads", default: {}, null: false, comment: "Exact design PR number => head SHA snapshot approved by the human."
    t.integer "revision_number", null: false, comment: "Feature-local immutable approval revision sequence."
    t.string "source", null: false, comment: "Approval source, such as inbox or direct_github_merge."
    t.datetime "updated_at", null: false
    t.index ["approved_by_id"], name: "index_feature_intent_approval_revisions_on_approved_by_id"
    t.index ["feature_intent_id", "revision_number"], name: "index_feature_intent_approval_revisions_unique_revision", unique: true
  end

  create_table "feature_intent_completions", comment: "Completion-cycle state and remote-write receipts for confidence-driven feature delivery.", force: :cascade do |t|
    t.datetime "completed_at"
    t.bigint "completion_issue_id"
    t.datetime "created_at", null: false
    t.integer "cycle", default: 1, null: false, comment: "Monotonic completion cycle, incremented when a post-completion finding reopens work."
    t.bigint "feature_intent_id", null: false
    t.integer "findings_generation", default: 0, null: false
    t.jsonb "pending_operations", default: {}, null: false, comment: "Durable remote-write intents that block a completion claim until read back."
    t.jsonb "release_readiness", default: {}, null: false, comment: "Acceptance, isolation, and release-authorization evidence for the current cycle."
    t.string "status", default: "pending", null: false, comment: "pending while forward work or remote writes remain; complete only after a verified closeout."
    t.datetime "updated_at", null: false
    t.index ["completion_issue_id"], name: "index_feature_intent_completions_on_completion_issue_id"
    t.index ["feature_intent_id"], name: "index_feature_intent_completions_on_feature_intent_id", unique: true
    t.check_constraint "cycle > 0", name: "chk_feature_intent_completions_cycle"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'complete'::character varying::text])", name: "chk_feature_intent_completions_status"
  end

  create_table "feature_intent_decisions", comment: "RDR-066 open product decisions for a feature intent: clarifying questions and AI-inferred decisions awaiting human confirmation.", force: :cascade do |t|
    t.text "answer", comment: "Human's answer or confirmation note."
    t.datetime "created_at", null: false
    t.text "design_claim", null: false, comment: "The design claim this decision affects, so the Inbox can explain what it holds."
    t.bigint "feature_intent_id", null: false
    t.bigint "intent_checkpoint_id"
    t.string "kind", null: false, comment: "question or inferred_decision."
    t.text "prompt", null: false, comment: "The question text, or the inferred decision's stated assumption."
    t.datetime "resolved_at"
    t.bigint "resolved_by_id"
    t.bigint "source_agent_run_id", comment: "Agent run whose recorded output explicitly emitted this decision; grounds recording and makes re-recording on a retried run a no-op."
    t.string "status", default: "open", null: false, comment: "open or resolved. For inferred_decision, resolved means human-confirmed."
    t.datetime "updated_at", null: false
    t.index ["feature_intent_id", "status"], name: "index_feature_intent_decisions_on_feature_intent_id_and_status"
    t.index ["intent_checkpoint_id"], name: "index_feature_intent_decisions_on_intent_checkpoint_id"
    t.index ["resolved_by_id"], name: "index_feature_intent_decisions_on_resolved_by_id"
    t.index ["source_agent_run_id"], name: "index_feature_intent_decisions_on_source_agent_run_id"
    t.index ["status"], name: "index_feature_intent_decisions_on_status"
  end

  create_table "feature_intent_design_prs", comment: "RDR-066 design PRs (RDR and/or LID Planning) linked to a feature intent, tracked for staleness and required-artifact checks.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "design_pr_kind", null: false, comment: "rdr or lid_planning."
    t.boolean "draft", comment: "GitHub pull request draft state from the most recent synchronization."
    t.bigint "feature_intent_id", null: false
    t.string "head_sha", null: false, comment: "Most recently synced PR head SHA."
    t.datetime "merged_at"
    t.integer "pull_request_number", null: false
    t.boolean "required", default: true, null: false, comment: "Whether this artifact must merge before the feature can release, per the project's LID mode."
    t.string "reviewed_head_sha", comment: "Head SHA the feature's current open decisions/evidence were generated against. When it differs from head_sha, the PR moved after discovery and approval is held until Paid re-evaluates the new head."
    t.datetime "updated_at", null: false
    t.index ["feature_intent_id", "pull_request_number"], name: "index_feature_intent_design_prs_unique_pr", unique: true
    t.index ["pull_request_number"], name: "index_feature_intent_design_prs_on_pull_request_number"
  end

  create_table "feature_intent_facet_assessments", comment: "Versioned agent assessments of candidate directions against facet evidence.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "assessed_at"
    t.datetime "created_at", null: false
    t.jsonb "evidence_references", default: [], null: false
    t.integer "evidence_revision", null: false
    t.text "explanation", default: "", null: false
    t.bigint "feature_intent_facet_direction_id", null: false
    t.text "inferred_fit"
    t.integer "intent_score"
    t.string "model_version", null: false
    t.string "rubric_version", null: false
    t.string "status", default: "unknown", null: false
    t.integer "technical_score"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_feature_intent_facet_assessments_on_account_id"
    t.index ["feature_intent_facet_direction_id", "evidence_revision"], name: "index_facet_assessments_direction_revision"
    t.check_constraint "intent_score >= 0 AND intent_score <= 100 OR intent_score IS NULL", name: "facet_assessments_intent_bounds"
    t.check_constraint "status::text = ANY (ARRAY['unknown'::character varying::text, 'pending'::character varying::text, 'completed'::character varying::text, 'failed'::character varying::text, 'superseded'::character varying::text])", name: "facet_assessment_status"
    t.check_constraint "technical_score >= 0 AND technical_score <= 100 OR technical_score IS NULL", name: "facet_assessments_technical_bounds"
  end

  create_table "feature_intent_facet_directions", comment: "Candidate directions for a facet; scores belong to a direction.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.text "description", null: false
    t.bigint "feature_intent_facet_id", null: false
    t.jsonb "log_data"
    t.string "name", null: false
    t.string "status", default: "active", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_feature_intent_facet_directions_on_account_id"
    t.index ["feature_intent_facet_id", "name"], name: "idx_on_feature_intent_facet_id_name_f5a6e56431", unique: true
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'superseded'::character varying::text])", name: "facet_direction_status"
  end

  create_table "feature_intent_facet_evidence", comment: "Attributable evidence retained independently of temporary visual artifacts.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "actor_id"
    t.datetime "created_at", null: false
    t.integer "evidence_revision", null: false
    t.bigint "feature_intent_decision_id"
    t.bigint "feature_intent_facet_direction_id"
    t.bigint "feature_intent_facet_id", null: false
    t.string "idempotency_key", null: false
    t.datetime "occurred_at", null: false
    t.string "source_reference", null: false
    t.string "source_type", null: false
    t.text "statement", null: false
    t.bigint "superseded_by_id"
    t.text "textual_context"
    t.datetime "updated_at", null: false
    t.index ["account_id", "idempotency_key"], name: "index_facet_evidence_idempotency", unique: true
    t.index ["actor_id"], name: "index_feature_intent_facet_evidence_on_actor_id"
    t.index ["feature_intent_decision_id"], name: "idx_on_feature_intent_decision_id_6fef7ea51c"
    t.index ["feature_intent_facet_direction_id"], name: "idx_on_feature_intent_facet_direction_id_01061c090f"
    t.index ["feature_intent_facet_id", "evidence_revision"], name: "idx_on_feature_intent_facet_id_evidence_revision_06283b242e"
    t.index ["superseded_by_id"], name: "index_feature_intent_facet_evidence_on_superseded_by_id"
  end

  create_table "feature_intent_facets", comment: "Named tenant-owned feature or issue aspects assessed independently.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.text "design_claim", null: false
    t.integer "evidence_revision", default: 0, null: false
    t.bigint "feature_intent_decision_id"
    t.bigint "feature_intent_id", null: false
    t.bigint "issue_id"
    t.jsonb "log_data"
    t.string "name", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "feature_intent_id"], name: "idx_on_account_id_feature_intent_id_22e10796a9"
    t.index ["feature_intent_decision_id"], name: "index_feature_intent_facets_on_feature_intent_decision_id"
    t.index ["feature_intent_id", "issue_id"], name: "index_feature_intent_facets_on_feature_intent_id_and_issue_id"
    t.index ["issue_id"], name: "index_feature_intent_facets_on_issue_id"
  end

  create_table "feature_intent_forward_work_items", comment: "Idempotent findings routed to an unstarted issue or a completion-blocking follow-up.", force: :cascade do |t|
    t.bigint "affected_issue_id"
    t.datetime "created_at", null: false
    t.bigint "feature_intent_completion_id", null: false
    t.jsonb "finding", default: {}, null: false
    t.string "fingerprint", limit: 64, null: false, comment: "Stable finding identity supplied by the assessment pipeline."
    t.bigint "follow_up_issue_id"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["affected_issue_id"], name: "index_feature_intent_forward_work_items_on_affected_issue_id"
    t.index ["feature_intent_completion_id", "fingerprint"], name: "index_forward_work_on_completion_and_fingerprint", unique: true
    t.index ["follow_up_issue_id"], name: "index_feature_intent_forward_work_items_on_follow_up_issue_id"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'applied'::character varying::text])", name: "chk_forward_work_items_status"
  end

  create_table "feature_intent_issue_dependencies", comment: "Snapshot of dependency edges between issues in one approved feature tree.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "depends_on_feature_intent_issue_id", null: false
    t.bigint "feature_intent_issue_id", null: false
    t.datetime "updated_at", null: false
    t.index ["depends_on_feature_intent_issue_id"], name: "idx_on_depends_on_feature_intent_issue_id_b2b58b0492"
    t.index ["feature_intent_issue_id", "depends_on_feature_intent_issue_id"], name: "idx_feature_intent_issue_dependencies_unique", unique: true
  end

  create_table "feature_intent_issue_prerequisite_mappings", comment: "Audited coverage and design baseline for one linked issue's prerequisites.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "coverage_assessment", default: "unknown", null: false
    t.text "coverage_rationale", default: "", null: false
    t.datetime "created_at", null: false
    t.bigint "feature_intent_issue_id", null: false
    t.jsonb "log_data"
    t.jsonb "relevant_design_documents", default: [], null: false
    t.string "scope_revision"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_feature_intent_issue_prerequisite_mappings_on_account_id"
    t.index ["feature_intent_issue_id"], name: "idx_on_feature_intent_issue_id_9dd9dd3e25", unique: true
    t.check_constraint "coverage_assessment::text = ANY (ARRAY['unknown'::character varying::text, 'incomplete'::character varying::text, 'complete'::character varying::text])", name: "issue_prerequisite_mapping_coverage"
  end

  create_table "feature_intent_issue_prerequisites", comment: "Material facet directions required before a linked issue can become ready.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "feature_intent_facet_direction_id"
    t.bigint "feature_intent_facet_id", null: false
    t.bigint "feature_intent_issue_prerequisite_mapping_id", null: false
    t.jsonb "log_data"
    t.text "materiality_rationale", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_feature_intent_issue_prerequisites_on_account_id"
    t.index ["feature_intent_facet_direction_id"], name: "idx_on_feature_intent_facet_direction_id_1cd66b5f10"
    t.index ["feature_intent_facet_id"], name: "idx_on_feature_intent_facet_id_5eef7ee3f6"
    t.index ["feature_intent_issue_prerequisite_mapping_id", "feature_intent_facet_id", "feature_intent_facet_direction_id"], name: "index_issue_prerequisites_unique_mapping", unique: true
  end

  create_table "feature_intent_issue_publications", comment: "Durable GitHub issue-create receipts for planning-held feature work.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "feature_intent_id", null: false
    t.bigint "remote_issue_id", comment: "GitHub issue node id recorded immediately after creation."
    t.integer "remote_issue_number", comment: "GitHub issue number used to reconcile a failed local sync."
    t.string "task_digest", limit: 16, null: false, comment: "Stable planning-held task identity."
    t.string "task_kind", limit: 16, null: false, comment: "Immutable admission semantics for the marker-identified task."
    t.datetime "updated_at", null: false
    t.index ["feature_intent_id", "task_digest"], name: "index_feature_intent_issue_publications_on_task", unique: true
  end

  create_table "feature_intent_issues", comment: "Links feature intent records to their issue trees (implementation issues and PR issues).", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "feature_intent_id", null: false
    t.bigint "issue_id", null: false
    t.jsonb "readiness_mapping", default: {}, null: false, comment: "Agent-authored current scope, facet prerequisites, and relevant design baseline for confidence delivery."
    t.text "release_error", comment: "Most recent GitHub planning-hold reconciliation failure, retained for visible retry."
    t.jsonb "release_snapshot", default: {}, null: false, comment: "Immutable readiness evidence recorded when Paid releases the workflow-owned planning hold."
    t.string "release_state", default: "held", null: false, comment: "Confidence-delivery projection state: held, pending, released, or reconciliation_failed."
    t.datetime "released_at", comment: "When the workflow-owned planning hold was reconciled successfully."
    t.datetime "updated_at", null: false
    t.index ["feature_intent_id"], name: "index_feature_intent_issues_on_feature_intent_id"
    t.index ["issue_id"], name: "index_feature_intent_issues_on_issue_id"
    t.index ["release_state"], name: "index_feature_intent_issues_on_release_state"
  end

  create_table "feature_intents", comment: "RDR-066 feature intent: links a feature's approved design revision to its issue tree.", force: :cascade do |t|
    t.datetime "approved_at", comment: "When the current design revision was approved."
    t.bigint "approved_by_id", comment: "User who recorded the Inbox Mark approved decision for the current design revision."
    t.string "approved_design_revision", comment: "Merged repository revision of the currently approved design."
    t.jsonb "approved_pr_heads", default: {}, null: false, comment: "Design PR number => head SHA snapshot the human approved; a later commit on any key makes the approval stale."
    t.datetime "approved_revision_recorded_at", comment: "When the approved design revision was recorded."
    t.text "brief", comment: "Feature brief the design was researched from."
    t.string "cancellation_reason", comment: "Why the feature proposal was declined."
    t.datetime "cancelled_at", comment: "When the feature proposal was declined."
    t.bigint "cancelled_by_id", comment: "User who declined the feature proposal."
    t.datetime "created_at", null: false
    t.datetime "criteria_clarity_evaluated_at", comment: "When criteria_clarity_state was last computed."
    t.text "criteria_clarity_explanation", comment: "Human-facing explanation of the criteria_clarity_state verdict."
    t.string "criteria_clarity_state", default: "pending", null: false, comment: "Cached AI clarity judgment for acceptance criteria: pending, clear, or vague. Computed by FeatureIntents::EvaluateCriteriaClarity, not on Inbox render, so listing entries never makes a live LLM call per feature."
    t.string "delivery_policy", default: "approval_gated", null: false, comment: "Immutable delivery-policy snapshot selected when the feature was enrolled."
    t.jsonb "design_document_paths", default: [], null: false, comment: "Repository paths (RDR plus required LID artifacts) that constitute this feature's approved design, read at approved_design_revision by the intent-conformance reviewer."
    t.jsonb "issue_tree_manifest", default: {}, null: false, comment: "Planned issue-tree receipt keyed by stable task identity, including expected relationships and qualified remote identities."
    t.jsonb "issue_tree_verification", default: {}, null: false, comment: "Latest structural issue-tree verification result, revision, time, filing progress, and unresolved work."
    t.bigint "project_id", null: false
    t.string "replacement_reference", comment: "Optional issue, pull request, or feature reference that supersedes this proposal."
    t.jsonb "speculative_alternatives", default: [], null: false, comment: "Speculative alternatives retained in Paid without GitHub issues (RDR-071 coherent-work publication)."
    t.string "status", default: "design_open", null: false, comment: "Lifecycle status: discovering, design_open, needs_decision, ready_for_approval, approved_waiting_for_merge, released, revising, cancelled."
    t.string "title", null: false, comment: "Human-readable feature name."
    t.datetime "updated_at", null: false
    t.index ["approved_by_id"], name: "index_feature_intents_on_approved_by_id"
    t.index ["cancelled_by_id"], name: "index_feature_intents_on_cancelled_by_id"
    t.index ["id", "project_id"], name: "idx_feature_intents_feedback_scope", unique: true
    t.index ["project_id", "status"], name: "index_feature_intents_on_project_id_and_status"
    t.index ["status"], name: "index_feature_intents_on_status"
  end

  create_table "flipper_features", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "key", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_flipper_features_on_key", unique: true
  end

  create_table "flipper_gates", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "feature_key", null: false
    t.string "key", null: false
    t.datetime "updated_at", null: false
    t.text "value"
    t.index ["feature_key", "key", "value"], name: "index_flipper_gates_on_feature_key_and_key_and_value", unique: true
  end

  create_table "github_health_states", force: :cascade do |t|
    t.datetime "circuit_opened_at"
    t.string "circuit_state", limit: 20, default: "closed", null: false
    t.datetime "created_at", null: false
    t.string "endpoint", limit: 50, default: "api", null: false
    t.integer "failure_count", default: 0, null: false
    t.text "last_error_message"
    t.integer "rate_limit_limit", comment: "Total hourly request cap reported by GitHub for this credential (5,000 for PATs, 15,000 for App installations)."
    t.datetime "rate_limit_observed_at", comment: "When the remaining/limit rate-limit figures were last sampled from the GitHub API for this credential endpoint."
    t.integer "rate_limit_remaining"
    t.datetime "rate_limit_reset_at"
    t.datetime "rate_limited_until", comment: "Timestamp at which the GitHub API rate limit is expected to reset. While this is in the future the endpoint is treated as unavailable so the queue scheduler pauses dispatching."
    t.datetime "updated_at", null: false
    t.index ["endpoint"], name: "index_github_health_states_on_endpoint", unique: true
  end

  create_table "github_installations", comment: "Per-account GitHub App installation records for paid-agents[bot]", force: :cascade do |t|
    t.jsonb "accessible_repositories", default: [], null: false, comment: "Cached list of accessible repos from install metadata"
    t.bigint "account_id", null: false
    t.string "account_login", comment: "GitHub org or user login that installed the App"
    t.datetime "created_at", null: false
    t.bigint "github_installation_id", null: false, comment: "GitHub installation ID from App install event"
    t.datetime "repositories_synced_at", comment: "When accessible_repositories was last refreshed from the GitHub App installation API"
    t.string "repository_selection", comment: "all or selected"
    t.datetime "revoked_at", comment: "When the installation was uninstalled/deleted"
    t.datetime "suspended_at", comment: "When the installation was suspended by GitHub"
    t.string "target_type", comment: "Organization or User"
    t.datetime "updated_at", null: false
    t.index ["account_id", "github_installation_id"], name: "idx_github_installations_on_account_installation", unique: true
    t.index ["github_installation_id"], name: "index_github_installations_on_github_installation_id"
  end

  create_table "github_tokens", force: :cascade do |t|
    t.jsonb "accessible_repositories", default: [], null: false
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "expires_at"
    t.datetime "last_used_at"
    t.jsonb "log_data"
    t.string "name", null: false
    t.integer "projects_count", default: 0, null: false
    t.datetime "repositories_synced_at"
    t.datetime "revoked_at"
    t.jsonb "scopes", default: [], null: false
    t.text "token", null: false
    t.datetime "updated_at", null: false
    t.text "validation_error"
    t.string "validation_status", limit: 50, default: "pending", null: false
    t.index ["account_id", "name"], name: "index_github_tokens_on_account_id_and_name", unique: true
    t.index ["created_by_id"], name: "index_github_tokens_on_created_by_id"
    t.index ["revoked_at"], name: "index_github_tokens_on_revoked_at"
    t.index ["validation_status"], name: "index_github_tokens_on_validation_status"
  end

  create_table "good_job_batches", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.integer "callback_priority"
    t.text "callback_queue_name"
    t.datetime "created_at", null: false
    t.text "description"
    t.datetime "discarded_at"
    t.datetime "enqueued_at"
    t.datetime "finished_at"
    t.datetime "jobs_finished_at"
    t.text "on_discard"
    t.text "on_finish"
    t.text "on_success"
    t.jsonb "serialized_properties"
    t.datetime "updated_at", null: false
  end

  create_table "good_job_executions", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.uuid "active_job_id", null: false
    t.datetime "created_at", null: false
    t.interval "duration"
    t.text "error"
    t.text "error_backtrace", array: true
    t.integer "error_event", limit: 2
    t.datetime "finished_at"
    t.text "job_class"
    t.uuid "process_id"
    t.text "queue_name"
    t.datetime "scheduled_at"
    t.jsonb "serialized_params"
    t.datetime "updated_at", null: false
    t.index ["active_job_id", "created_at"], name: "index_good_job_executions_on_active_job_id_and_created_at"
    t.index ["process_id", "created_at"], name: "index_good_job_executions_on_process_id_and_created_at"
  end

  create_table "good_job_processes", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "lock_type", limit: 2
    t.jsonb "state"
    t.datetime "updated_at", null: false
  end

  create_table "good_job_settings", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "key"
    t.datetime "updated_at", null: false
    t.jsonb "value"
    t.index ["key"], name: "index_good_job_settings_on_key", unique: true
  end

  create_table "good_jobs", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.uuid "active_job_id"
    t.uuid "batch_callback_id"
    t.uuid "batch_id"
    t.text "concurrency_key"
    t.datetime "created_at", null: false
    t.datetime "cron_at"
    t.text "cron_key"
    t.text "error"
    t.integer "error_event", limit: 2
    t.integer "executions_count"
    t.datetime "finished_at"
    t.boolean "is_discrete"
    t.text "job_class"
    t.text "labels", array: true
    t.datetime "locked_at"
    t.uuid "locked_by_id"
    t.datetime "performed_at"
    t.integer "priority"
    t.text "queue_name"
    t.uuid "retried_good_job_id"
    t.datetime "scheduled_at"
    t.jsonb "serialized_params"
    t.datetime "updated_at", null: false
    t.index ["active_job_id", "created_at"], name: "index_good_jobs_on_active_job_id_and_created_at"
    t.index ["batch_callback_id"], name: "index_good_jobs_on_batch_callback_id", where: "(batch_callback_id IS NOT NULL)"
    t.index ["batch_id"], name: "index_good_jobs_on_batch_id", where: "(batch_id IS NOT NULL)"
    t.index ["concurrency_key", "created_at"], name: "index_good_jobs_on_concurrency_key_and_created_at"
    t.index ["concurrency_key"], name: "index_good_jobs_on_concurrency_key_when_unfinished", where: "(finished_at IS NULL)"
    t.index ["cron_key", "created_at"], name: "index_good_jobs_on_cron_key_and_created_at_cond", where: "(cron_key IS NOT NULL)"
    t.index ["cron_key", "cron_at"], name: "index_good_jobs_on_cron_key_and_cron_at_cond", unique: true, where: "(cron_key IS NOT NULL)"
    t.index ["finished_at"], name: "index_good_jobs_jobs_on_finished_at_only", where: "(finished_at IS NOT NULL)"
    t.index ["job_class"], name: "index_good_jobs_on_job_class"
    t.index ["labels"], name: "index_good_jobs_on_labels", where: "(labels IS NOT NULL)", using: :gin
    t.index ["locked_by_id"], name: "index_good_jobs_on_locked_by_id", where: "(locked_by_id IS NOT NULL)"
    t.index ["priority", "created_at"], name: "index_good_job_jobs_for_candidate_lookup", where: "(finished_at IS NULL)"
    t.index ["priority", "created_at"], name: "index_good_jobs_jobs_on_priority_created_at_when_unfinished", order: { priority: "DESC NULLS LAST" }, where: "(finished_at IS NULL)"
    t.index ["priority", "scheduled_at"], name: "index_good_jobs_on_priority_scheduled_at_unfinished_unlocked", where: "((finished_at IS NULL) AND (locked_by_id IS NULL))"
    t.index ["queue_name", "scheduled_at"], name: "index_good_jobs_on_queue_name_and_scheduled_at", where: "(finished_at IS NULL)"
    t.index ["scheduled_at"], name: "index_good_jobs_on_scheduled_at", where: "(finished_at IS NULL)"
  end

  create_table "inbox_history_events", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "actor_label", null: false
    t.datetime "created_at", null: false
    t.string "event_key", null: false
    t.string "evidence_url"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "project_id", null: false
    t.string "result", null: false
    t.string "revision"
    t.string "source", null: false
    t.string "subject_key", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "subject_key", "event_key"], name: "index_inbox_history_events_dedup", unique: true
    t.index ["account_id", "subject_key", "occurred_at"], name: "index_inbox_history_events_subject_time"
    t.index ["project_id"], name: "index_inbox_history_events_on_project_id"
  end

  create_table "inbox_removals", force: :cascade do |t|
    t.datetime "cleared_at", comment: "When a qualifying return event restored the request."
    t.datetime "created_at", null: false
    t.string "entry_kind", null: false
    t.bigint "project_id"
    t.datetime "removed_at", null: false
    t.string "request_key", null: false
    t.string "request_occurrence", null: false, comment: "Occurrence token at removal time; a newer occurrence makes the request eligible again."
    t.string "responsible_phase"
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["project_id", "responsible_phase"], name: "index_inbox_removals_on_project_id_and_responsible_phase"
    t.index ["user_id", "request_key", "request_occurrence"], name: "index_inbox_removals_user_request_occurrence", unique: true
    t.index ["user_id", "request_key"], name: "index_inbox_removals_on_user_and_request", unique: true
  end

  create_table "inbox_request_ownerships", force: :cascade do |t|
    t.string "classification_state", default: "classified", null: false, comment: "classified | unknown | platform"
    t.datetime "classified_at", null: false
    t.datetime "created_at", null: false
    t.string "entry_kind", null: false
    t.bigint "origin_id"
    t.string "origin_kind", comment: "Originating work: issue | pull_request | run | project | notification."
    t.bigint "project_id"
    t.bigint "record_id", null: false
    t.string "request_key", null: false, comment: "Stable request identity: \"<kind>:<record_id>\"."
    t.string "responsible_phase", comment: "Phase that owns the request; NULL for platform requests."
    t.datetime "updated_at", null: false
    t.index ["project_id", "responsible_phase"], name: "idx_on_project_id_responsible_phase_049615cd29"
    t.index ["request_key"], name: "index_inbox_request_ownerships_on_request_key", unique: true
  end

  create_table "integration_credentials", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "auth_kind", null: false
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "expires_at"
    t.datetime "last_used_at"
    t.jsonb "log_data"
    t.jsonb "metadata", default: {}, null: false
    t.string "name", null: false
    t.datetime "revoked_at"
    t.text "secret", null: false
    t.string "service_key", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "category"], name: "index_integration_credentials_on_account_id_and_category"
    t.index ["account_id", "revoked_at"], name: "index_integration_credentials_on_account_id_and_revoked_at"
    t.index ["account_id", "service_key", "name"], name: "idx_on_account_id_service_key_name_e4c03e1ea7", unique: true
    t.index ["created_by_id"], name: "index_integration_credentials_on_created_by_id"
  end

  create_table "intent_conformance_decisions", comment: "Human resolutions of a material_drift/uncertain/not_evaluated intent-conformance verdict (RDR-067). A bounded_exception decision is scoped to its exact head_sha and stops applying the moment a new commit changes the PR HEAD.", force: :cascade do |t|
    t.string "action", null: false, comment: "fix_pr, bounded_exception, or design_amendment (see IntentConformanceDecision::ACTIONS)."
    t.bigint "actor_id", null: false, comment: "The human who recorded this decision."
    t.datetime "created_at", null: false
    t.string "head_sha", limit: 40, null: false, comment: "PR HEAD commit SHA this decision applies to. A bounded_exception only clears the auto-merge blocker while the PR HEAD still matches this value."
    t.bigint "issue_id", null: false, comment: "The pull request (Issue row) this decision resolves."
    t.text "reason", null: false, comment: "Actor-supplied justification, shown in the Inbox and audit trail."
    t.datetime "updated_at", null: false
    t.bigint "verdict_id", comment: "The intent-conformance verdict this decision responds to, when one exists."
    t.index ["actor_id"], name: "index_intent_conformance_decisions_on_actor_id"
    t.index ["issue_id", "action", "head_sha"], name: "index_intent_conformance_decisions_on_issue_action_head"
    t.index ["verdict_id"], name: "index_intent_conformance_decisions_on_verdict_id"
  end

  create_table "intent_conformance_resolutions", comment: "RDR-067 human resolution of an intent-conformance decision, bound to actor and PR head.", force: :cascade do |t|
    t.boolean "changes_acceptance_criteria", default: false, null: false, comment: "Approved acceptance criteria change; only valid on design_amendment resolutions."
    t.boolean "changes_behavior", default: false, null: false, comment: "Approved product behavior changes; only valid on design_amendment resolutions."
    t.boolean "changes_constraints", default: false, null: false, comment: "Approved constraints change; only valid on design_amendment resolutions."
    t.boolean "changes_scope", default: false, null: false, comment: "Approved in/out scope changes; only valid on design_amendment resolutions."
    t.datetime "created_at", null: false
    t.bigint "design_amendment_id", comment: "Amendment created when the resolution changes the product contract."
    t.bigint "issue_id", null: false, comment: "Local pull-request issue the resolution targets."
    t.string "pr_head_sha", null: false, comment: "Exact PR head the resolution is bound to; a new head must be reviewed again."
    t.bigint "project_id", null: false
    t.integer "pull_request_number"
    t.text "reason", null: false, comment: "Human's recorded reason for the resolution."
    t.string "resolution_type", null: false, comment: "Human choice: require_within_scope, implementation_exception, or design_amendment."
    t.bigint "resolved_by_id", null: false
    t.datetime "updated_at", null: false
    t.index ["design_amendment_id"], name: "index_intent_conformance_resolutions_on_design_amendment_id"
    t.index ["issue_id", "pr_head_sha"], name: "index_intent_resolutions_unique_issue_head", unique: true
    t.index ["project_id"], name: "index_intent_conformance_resolutions_on_project_id"
    t.index ["resolution_type"], name: "index_intent_conformance_resolutions_on_resolution_type"
    t.index ["resolved_by_id"], name: "index_intent_conformance_resolutions_on_resolved_by_id"
  end

  create_table "intent_conformance_review_schedules", comment: "Durable review schedules de-duplicating independent intent-conformance review runs per (issue, PR HEAD SHA, approved design revision) identity (RDR-067 #4050). Exactly one review chain (including bounded transient retries) runs per identity.", force: :cascade do |t|
    t.string "approved_design_revision", null: false, comment: "Approved design revision the review is de-duplicated against; a re-approved revision schedules a fresh review."
    t.integer "attempts_count", default: 0, null: false, comment: "Review attempts executed for this schedule, including transient retries."
    t.datetime "completed_at", comment: "When the schedule reached its terminal status."
    t.datetime "created_at", null: false
    t.datetime "enqueued_at", comment: "When the review job was last enqueued; a stale value allows lost-job recovery."
    t.bigint "issue_id", null: false, comment: "The pull request (Issue row) the independent review targets."
    t.string "last_failure_reason", comment: "Classified failure reason recorded when the schedule completed without a terminal reviewer outcome."
    t.string "pr_head_sha", limit: 40, null: false, comment: "PR HEAD commit SHA the review is de-duplicated against; a new head schedules a fresh review."
    t.bigint "project_id", null: false, comment: "Project whose pull request is reviewed."
    t.string "status", default: "pending", null: false, comment: "pending while the review chain (including retries) is active; completed once terminal (see IntentConformanceReviewSchedule::STATUSES)."
    t.datetime "updated_at", null: false
    t.index ["issue_id", "pr_head_sha", "approved_design_revision"], name: "idx_intent_review_schedules_unique_identity", unique: true, comment: "Repeated scans of the same (pull request, PR head, approved design revision) never spawn a second review chain."
    t.index ["project_id", "status"], name: "idx_intent_review_schedules_project_status", comment: "Backs the bounded per-project pending-schedule check."
  end

  create_table "intent_conformance_shadow_evaluation_labels", comment: "Durable blinded reference labels for one evaluation: save/resume state per case, original outcome preserved, post-result revisions appended alongside (#4594).", force: :cascade do |t|
    t.string "case_id", null: false, comment: "Case id inside the frozen corpus manifest."
    t.text "cited_design_claim", comment: "Cited approved design claim for the label."
    t.datetime "created_at", null: false
    t.string "outcome", comment: "within_scope | material_drift | uncertain; set when labeled."
    t.text "reason", comment: "Maintainer's reason for the label."
    t.datetime "recorded_at", comment: "When the label (or last save) was recorded."
    t.bigint "recorded_by_id", null: false, comment: "Authenticated maintainer who recorded the label."
    t.datetime "revised_at", comment: "When the revision was recorded."
    t.bigint "revised_by_id", comment: "Authenticated maintainer who recorded the revision."
    t.string "revised_outcome", comment: "Appended post-result revision; never overwrites the original outcome."
    t.text "revised_reason", comment: "Reason for the post-result revision."
    t.bigint "shadow_evaluation_id", null: false, comment: "Owning evaluation."
    t.string "state", default: "pending", null: false, comment: "pending | labeled | skipped. Skipped cases are never counted as completed and block freeze."
    t.datetime "updated_at", null: false
    t.index ["recorded_by_id"], name: "idx_on_recorded_by_id_38f8005397"
    t.index ["revised_by_id"], name: "idx_on_revised_by_id_74dce43a7b"
    t.index ["shadow_evaluation_id", "case_id"], name: "idx_shadow_evaluation_labels_case", unique: true, comment: "One durable label row per case: saves update in place, giving durable save/resume."
  end

  create_table "intent_conformance_shadow_evaluation_runs", comment: "Executed reviewer run per corpus case: the actual reviewer verdict recorded after the reference set froze (#4594). Failures persist as not_evaluated with a reason.", force: :cascade do |t|
    t.string "case_id", null: false, comment: "Case id inside the frozen corpus manifest."
    t.integer "cost_cents", default: 0, null: false, comment: "Reviewer invocation cost when available."
    t.datetime "created_at", null: false
    t.text "failure_reason", comment: "Why the reviewer output is missing or failed for this case."
    t.string "prompt_digest", default: "", null: false, comment: "Digest of the reviewer prompt identity."
    t.datetime "recorded_at", null: false, comment: "When the run was recorded."
    t.string "reviewer_model", default: "", null: false, comment: "Model the reviewer ran with."
    t.string "reviewer_run_id", default: "", null: false, comment: "Identifier for the reviewer invocation that produced this verdict."
    t.bigint "shadow_evaluation_id", null: false, comment: "Owning evaluation."
    t.datetime "updated_at", null: false
    t.string "verdict", default: "not_evaluated", null: false, comment: "within_scope | material_drift | uncertain | not_evaluated."
    t.index ["shadow_evaluation_id", "case_id"], name: "idx_shadow_evaluation_runs_case", unique: true, comment: "At most one executed reviewer run per case; re-execution retries failures in place."
  end

  create_table "intent_conformance_shadow_evaluations", comment: "Solo-maintainer RDR-067 shadow evaluation: one labeling session per evidence generation (project, purpose, frozen corpus manifest digest) with blinded reference labels, executed reviewer runs, and the reproducible report (#4594).", force: :cascade do |t|
    t.datetime "cancellation_requested_at", comment: "Cooperative stop requested by an authorized operator; observed between reviewer cases."
    t.datetime "cancelled_at", comment: "When a queued or running execution stopped without fabricating remaining case results."
    t.datetime "completed_at", comment: "When every case had an executed reviewer verdict."
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false, comment: "Authenticated operator who started the evaluation."
    t.datetime "execute_started_at", comment: "When reviewer execution last started."
    t.datetime "execution_enqueued_at", comment: "When the authorized asynchronous reviewer execution was queued."
    t.datetime "labels_frozen_at", comment: "Set by the explicit finish action; reviewer outputs stay hidden until then."
    t.text "last_failure_reason", comment: "Why execution ended (or partially ended) without evaluated verdicts for every case."
    t.string "manifest_commit", default: "", null: false, comment: "Git commit SHA of the frozen corpus manifest."
    t.string "manifest_digest", default: "", null: false, comment: "SHA-256 of the frozen corpus manifest content; changing the corpus starts a new evidence generation."
    t.string "manifest_path", null: false, comment: "Repository-relative path of the frozen corpus manifest."
    t.string "policy", default: "solo", null: false, comment: "Explicitly selected evaluation policy. Only 'solo' is UI-selectable; the team policy stays CLI/ledger-owned."
    t.bigint "project_id", null: false, comment: "Project whose corpus is evaluated; also the authorization boundary."
    t.string "purpose", default: "", null: false, comment: "Evaluation purpose key (e.g. 'rdr-067-measured-rollout') linking the originating Inbox item."
    t.jsonb "report", default: {}, null: false, comment: "Structured reproducible report (identities, labels, verdicts, confusion counts, provenance)."
    t.text "report_markdown", comment: "Rendered markdown of the reproducible report."
    t.bigint "solo_maintainer_id", comment: "The single authenticated maintainer declared for a solo evaluation; only this user labels, revises, and freezes."
    t.string "status", default: "labeling", null: false, comment: "labeling → frozen → queued → running → partial | failed | cancelled | completed (see IntentConformanceShadowEvaluation::STATUSES)."
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_intent_conformance_shadow_evaluations_on_created_by_id"
    t.index ["project_id", "purpose", "manifest_digest"], name: "idx_shadow_evaluations_one_per_evidence_generation", unique: true, comment: "Repeated Start/Resume actions reuse the same evaluation for the same evidence generation."
    t.index ["solo_maintainer_id"], name: "idx_on_solo_maintainer_id_9b501cd90c"
  end

  create_table "intent_conformance_verdicts", comment: "Independent conformance verdicts comparing a feature PR's HEAD against its approved design revision (RDR-067). One row per review run; the latest row for a given PR HEAD is authoritative for auto-merge gating.", force: :cascade do |t|
    t.string "approved_design_revision", null: false, comment: "Merged repository commit SHA of the approved RDR/LID design revision compared against."
    t.jsonb "cited_claims", default: [], null: false, comment: "Approved design claims the reviewer cited, e.g. [{design_ref:, claim_text:}]."
    t.jsonb "cited_diff_locations", default: [], null: false, comment: "PR diff locations the reviewer cited, e.g. [{file:, anchor:}]."
    t.datetime "created_at", null: false
    t.datetime "evaluated_at", null: false, comment: "When the reviewer run produced this verdict."
    t.bigint "issue_id", null: false, comment: "The pull request (Issue row) this verdict evaluates."
    t.string "outcome", null: false, comment: "within_scope, material_drift, uncertain, or not_evaluated (see IntentConformanceVerdict::OUTCOMES)."
    t.string "pr_head_sha", limit: 40, null: false, comment: "PR HEAD commit SHA this verdict was evaluated against."
    t.bigint "project_id", null: false, comment: "The project the evaluated pull request belongs to."
    t.text "reasoning_summary", comment: "Reviewer's reasoning summary, shown to a human resolving the Inbox decision."
    t.string "reviewer_model", comment: "Model identifier used by the independent reviewer run, for audit."
    t.bigint "reviewer_run_id", comment: "The independent reviewer AgentRun that produced this verdict, when available."
    t.datetime "updated_at", null: false
    t.index ["issue_id", "pr_head_sha", "evaluated_at"], name: "index_intent_conformance_verdicts_on_issue_head_evaluated_at"
    t.index ["outcome"], name: "index_intent_conformance_verdicts_on_outcome"
    t.index ["project_id"], name: "index_intent_conformance_verdicts_on_project_id"
    t.index ["reviewer_run_id"], name: "index_intent_conformance_verdicts_on_reviewer_run_id"
  end

  create_table "issue_continuation_requests", comment: "Scoped authorizations to deliberately continue an issue past prior terminal closeout evidence (merged PR / no-code).", force: :cascade do |t|
    t.datetime "closed_at", comment: "When the request left the open state."
    t.text "closure_reason", comment: "Why the request closed (terminal outcome or supersede reason)."
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false, comment: "Snapshot of the terminal closeout evidence the request authorizes against (merged PRs, no-code timestamp)."
    t.string "evidence_digest", null: false, comment: "SHA-256 outcome-generation identity; a changed digest supersedes the request."
    t.bigint "issue_id", null: false, comment: "The issue whose terminal evidence the request authorizes continuing past."
    t.bigint "project_id", null: false, comment: "Denormalized project for scoped admission queries; always matches issue.project_id."
    t.text "reason", null: false, comment: "Required operator/agent justification recorded with the authorization."
    t.bigint "requested_by_id", comment: "Actor who requested the deliberate continuation."
    t.string "status", default: "queued", null: false, comment: "queued (run in flight) / consumed (run terminal, guards re-armed) / superseded (authorization invalidated)."
    t.datetime "updated_at", null: false
    t.index ["issue_id"], name: "index_issue_continuation_requests_on_issue_id"
    t.index ["issue_id"], name: "index_issue_continuation_requests_open_per_issue", unique: true, where: "((status)::text = 'queued'::text)"
    t.index ["project_id"], name: "index_issue_continuation_requests_on_project_id"
    t.index ["requested_by_id"], name: "index_issue_continuation_requests_on_requested_by_id"
  end

  create_table "issue_dependencies", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "declaration_milestone", default: "acceptance", null: false, comment: "Typed prerequisite milestone required before the dependent may proceed."
    t.text "declaration_scope", comment: "Optional capability scope retained with the typed prerequisite declaration."
    t.string "declaration_source", comment: "GitHub surface containing the effective dependency declaration."
    t.string "declaration_url", comment: "GitHub URL for the effective dependency declaration when available."
    t.bigint "depends_on_issue_id"
    t.integer "depends_on_number"
    t.string "depends_on_owner"
    t.string "depends_on_repo"
    t.bigint "issue_id", null: false
    t.boolean "requires_deployment", default: false, null: false
    t.datetime "updated_at", null: false
    t.index ["depends_on_issue_id"], name: "index_issue_dependencies_on_depends_on_issue_id"
    t.index ["issue_id", "depends_on_issue_id"], name: "idx_issue_dependencies_unique", unique: true
    t.index ["issue_id", "depends_on_owner", "depends_on_repo", "depends_on_number"], name: "idx_issue_deps_external_unique", unique: true, where: "(depends_on_owner IS NOT NULL)"
    t.check_constraint "depends_on_issue_id IS NOT NULL AND depends_on_owner IS NULL AND depends_on_repo IS NULL AND depends_on_number IS NULL OR depends_on_issue_id IS NULL AND NULLIF(depends_on_owner::text, ''::text) IS NOT NULL AND NULLIF(depends_on_repo::text, ''::text) IS NOT NULL AND depends_on_number > 0", name: "issue_dependencies_depends_on_xor"
  end

  create_table "issue_merge_subscriptions", comment: "One-shot per-user subscriptions for issue completion or pull request merge notifications.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "issue_id", null: false, comment: "The synced issue row. Pull requests also use the issues table."
    t.string "subscription_type", default: "on_merge", null: false, comment: "Notification trigger type. on_merge covers PR merges and issue completion."
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false, comment: "The user who should receive the notification."
    t.index ["issue_id", "user_id", "subscription_type"], name: "index_issue_merge_subscriptions_on_dedup", unique: true
    t.index ["user_id"], name: "index_issue_merge_subscriptions_on_user_id"
  end

  create_table "issues", force: :cascade do |t|
    t.datetime "action_history_started_at", comment: "Earliest point from which Paid has durable action-history coverage for this subject."
    t.boolean "auto_continue_paused", default: false, null: false
    t.jsonb "auto_merge_blockers", comment: "Latest authoritative auto-merge blocker snapshot from the PR scanner. Stores failed blockers separately from checks that were not evaluated because an earlier gate already failed."
    t.datetime "auto_merge_evaluated_at", comment: "When the latest authoritative auto-merge blocker snapshot was recorded by the PR scanner."
    t.string "auto_merge_head_sha", limit: 40, comment: "PR HEAD commit SHA for the persisted auto-merge blocker assessment."
    t.text "auto_pick_excluded_reason", comment: "Human-provided reason this issue is excluded from automatic selection in ignored label mode."
    t.datetime "awaiting_approval_since", comment: "When the scan first observed this PR green and blocked only on owner approval; cleared whenever a non-approval blocker appears. Drives the awaiting_approval escalation ceiling."
    t.text "body"
    t.datetime "ci_action_dispatched_at"
    t.jsonb "ci_retry_receipt"
    t.datetime "ci_retry_requested_at"
    t.datetime "closed_at", comment: "When github_state first transitioned to 'closed'. Distinct from updated_at and github_updated_at so unrelated sync metadata (label edits, comments) cannot move the resolution timestamp used by epic re-audit eligibility."
    t.datetime "closeout_closing_at", comment: "When a remote GitHub close is in flight and continuation admission is revoked"
    t.string "closeout_resolution_digest", comment: "Evidence generation the closeout resolution was recorded against; a new generation re-surfaces the lane entry."
    t.datetime "closeout_resolved_at", comment: "When an operator resolved this issue as complete against the recorded closeout evidence."
    t.bigint "closeout_resolved_by_id", comment: "Operator (users.id) who recorded the closeout resolution."
    t.string "code_scanning_disposition", comment: "Latest explicit upstream code-scanning disposition (for example fixed or dismissed)."
    t.jsonb "code_scanning_disposition_evidence", comment: "Bounded upstream evidence supporting the latest code-scanning disposition."
    t.text "code_scanning_disposition_reason", comment: "Reason GitHub supplied for the latest code-scanning disposition."
    t.string "control_priority", comment: "Local P1/P2/P3 priority used in ignored label mode."
    t.datetime "created_at", null: false
    t.text "dependency_declaration_error"
    t.datetime "deployed_at"
    t.integer "draft_review_count", default: 0, null: false
    t.integer "enhance_issue_rounds", default: 0, null: false
    t.datetime "github_created_at", null: false
    t.string "github_creator_login"
    t.string "github_html_url", comment: "Canonical GitHub HTML URL captured from the sync payload; stable across repository retargeting"
    t.bigint "github_issue_id", null: false
    t.integer "github_number", null: false
    t.string "github_state", null: false
    t.datetime "github_updated_at", null: false
    t.boolean "hold_for_review", default: false, null: false, comment: "Local per-PR human-review hold used in ignored label mode."
    t.string "inherited_priority_label"
    t.boolean "is_pull_request", default: false, null: false
    t.datetime "issue_analysis_backoff_set_at", comment: "When the current automatic analyze_issue provider-exhaustion backoff window was recorded."
    t.datetime "issue_analysis_next_attempt_at", comment: "When automatic analyze_issue retries become eligible again after provider exhaustion."
    t.jsonb "labels", default: [], null: false
    t.datetime "last_analyzed_at", comment: "Timestamp of the most recent analyze_issue verdict. Distinct from issue_analysis_next_attempt_at (which gates automatic retries) so the inbox can surface recency. NOTE: not updated by enhance_issue, so it can be older than last_analyzer_sufficient_context when a later enhance_issue run rewrites the flag."
    t.jsonb "last_analyzer_missing_context_areas", default: [], null: false, comment: "Missing-context areas the prior analyzer flagged. Threaded into the next analyzer prompt as cycle state so the next verdict is a delta against the previous one."
    t.text "last_analyzer_reasoning", comment: "Reasoning accompanying last_analyzer_sufficient_context, surfaced in the operator inbox so a lane stuck in manual_review can be diagnosed without re-reading the analyzer run's stdout."
    t.boolean "last_analyzer_sufficient_context", comment: "Most recent analyze_issue/enhance_issue readiness verdict — whether the issue had enough context to start a create_pr run. Drives the analyzer's cycle-state prompt and completed-issue auto-pick recovery (#3851)."
    t.datetime "last_pr_scan_at"
    t.string "last_scanned_head_sha", limit: 40, comment: "PR HEAD commit SHA recorded by the most recent PR scan pass. Lets scan-time and Inbox-time consumers (e.g. intent-conformance verdict lookups) identify the current HEAD without an extra GitHub API call outside the scan cycle."
    t.datetime "last_scanner_reconciled_at", comment: "Timestamp of the most recent SecurityAlerts::ProcessCodeScanningAlerts pass that reconciled this synthetic code-scanning issue against the live alert list. Used to tell a merged remediation PR (not yet verified) from a scanner-confirmed still-open/recurrent alert (#4052)."
    t.text "manual_review_reason", comment: "Why automation stopped and parked this issue in manual_review, surfaced in the operator inbox."
    t.datetime "manual_review_started_at", comment: "Timestamp when this issue entered paid_state: manual_review. Falls back to updated_at for legacy rows predating this column."
    t.datetime "merge_permission_rejected_at", comment: "When non-null, the most recent auto-merge attempt was rejected by GitHub because the App installation token lacks a required permission (e.g. `workflows` for a change under .github/workflows/). Such rejections are permanent until the App's permissions change, so this timestamp gates a retry cooldown instead of re-attempting every poll cycle."
    t.text "merge_permission_rejection_reason", comment: "Raw error message from the most recent merge-time GitHub App permission rejection, for operator visibility."
    t.string "merged_commit_sha", limit: 40, comment: "Authoritatively observed source PR merge revision for closeout verification admission."
    t.jsonb "needs_input_questions", comment: "Parsed clarifying questions persisted when a needs-input comment is posted, so the dashboard queue can render without a per-issue GitHub API round-trip"
    t.datetime "needs_input_since", comment: "When this issue entered paid_state \"needs_input\". Cleared when it leaves. Used by Inbox::Queue to order oldest-waiting-first and to render \"waiting Xh\" labels."
    t.datetime "no_code_required_at", comment: "When non-null, an agent explicitly declared this issue's work complete without a code change (no_code_required outcome). Permanently excludes the issue from auto-pick's completed-issue recovery path even though paid_state is 'completed', so it does not loop back into the queue on its own; only a manually triggered run can pick it up again."
    t.datetime "operational_failure_reset_at"
    t.datetime "orphaned_needs_input_label_evaluated_at", comment: "When the historical questionless needs-input label reconciliation last evaluated this issue. Cleared labels do not need a later backfill scan; labels added after the evaluation are handled directly by the GitHub sync delta."
    t.string "owner_review_requested_sha", limit: 40, comment: "PR HEAD commit SHA the last owner re-review request was issued for. Prevents re-requesting review from the owner on every poll cycle once auto-merge is blocked only by a stale owner approval for the same commit."
    t.datetime "paid_activated_at", comment: "Timestamp this issue/PR was most recently marked paid-activated. Distinct from updated_at so unrelated sync metadata cannot clear the activation signal."
    t.string "paid_activation_state", comment: "Paid-local per-item activation state for ignored label mode. Set to 'activated' when a user marks this issue/PR as Paid's to work on; auto-pick, auto-enhance, and PR-scan scope read this column instead of GitHub labels in ignored mode."
    t.string "paid_state", default: "new", null: false
    t.bigint "parent_issue_id"
    t.datetime "parent_issue_linked_at", comment: "When this issue was most recently linked to its current parent issue. Distinct from updated_at so unrelated sync metadata cannot re-arm an epic acceptance audit."
    t.datetime "partial_completion_at", comment: "When an evidence-backed assessment recorded that a merged implementation PR left this source issue incomplete."
    t.integer "partial_completion_pr_number", comment: "Merged pull request correlated with the latest partial-completion assessment."
    t.text "partial_completion_reason", comment: "Operator-visible evidence for the latest partial-completion assessment."
    t.boolean "paused", default: false, null: false, comment: "Mirrors the paid-paused GitHub label; blocks issue auto-pick, PR scans and unclaimed automatic PR repairs."
    t.datetime "paused_at", comment: "Sync epoch: records when the pause state last transitioned (from UI or GitHub) to resolve bidirectional sync ordering."
    t.datetime "pr_auto_continue_token_limit_overridden_at", comment: "When the owner last dismissed a PR token-cap escalation; timestamp-only legacy records grant no allowance."
    t.bigint "pr_auto_continue_token_limit_override_allowance", comment: "Additional automatic PR token allowance granted by the owner's latest token-cap dismissal."
    t.bigint "pr_auto_continue_token_limit_override_usage", comment: "Recorded automatic PR token usage when the owner granted the current bounded override."
    t.string "pr_escalation_head_sha", limit: 40, comment: "PR HEAD SHA at escalation. A draft restart requires trusted transition evidence for this escalation revision."
    t.string "pr_escalation_reason", comment: "Machine-readable cause for the current PR escalation so only operational outages can auto-dismiss."
    t.datetime "pr_escalation_started_at", comment: "Timestamp when this PR entered the escalated phase. Bounds the paid-escalated label-event replay so an unlabeled event from a prior escalation cycle cannot read as a fresh owner dismissal."
    t.integer "pr_followup_count", default: 0, null: false
    t.string "pr_ready_cycle_head_sha", limit: 40, comment: "PR head observed ready; ordinary scans do not renew owner authority"
    t.datetime "pr_ready_cycle_started_at", comment: "First provider-ready observation for the current PR head"
    t.string "pr_review_phase", default: "draft", null: false
    t.datetime "prerequisite_merge_checked_at", comment: "Last historical prerequisite PR merge observation attempt; bounds retries and orders reconciliation batches."
    t.bigint "project_id", null: false
    t.datetime "reconciled_at", comment: "When this issue was last verified via reconciliation; null = never reconciled"
    t.datetime "relationships_parsed_at"
    t.text "reopen_reason", comment: "Reason supplied when this closed issue was last reopened through chat."
    t.datetime "reopened_at", comment: "When a closed issue was last reopened through chat."
    t.bigint "reopened_by_id", comment: "Paid user who last reopened this issue through chat."
    t.integer "review_goal_retry_count", default: 0, null: false
    t.datetime "review_goal_retry_reset_at"
    t.text "runner_retry_abandon_reason", comment: "Human-readable reason the issue was abandoned due to the retry cap."
    t.datetime "runner_retry_abandoned_at", comment: "When non-null, the issue was abandoned because every available provider reached the per-issue retry cap. Excluded from auto-pick until cleared (e.g. by a successful run)."
    t.integer "runner_retry_abandonment_count", default: 0, null: false, comment: "Number of times this item has entered retry-limited abandonment."
    t.datetime "runner_retry_failure_window_reset_at", comment: "Lower bound for per-provider failure-count windowing (IssueRunnerFailureHistory). Set to the current time whenever clear_runner_retry_abandonment! runs, so agent runs created before the most recent clear are excluded from the retry-cap failure counts and the issue-aware runner ordering. Without this, lifting the retry cap (including an operator's explicit clear) would be immediately undone by stale failures re-tripping the cap on the next dispatch."
    t.boolean "skip_auto_merge", default: false, null: false, comment: "Local per-PR automatic-merge exclusion used in ignored label mode."
    t.string "source", default: "github", null: false
    t.integer "stuck_confirmation_count", default: 0, null: false, comment: "Number of consecutive scans that observed this PR in an escalation-eligible stuck state. Replaces the wall-clock no-progress window so Paid downtime (which produces no scans) cannot drive false escalations."
    t.datetime "tdd_review_approved_at", comment: "Time the local TDD test-review gate was most recently approved in ignored label mode."
    t.string "tdd_review_head_sha", limit: 40, comment: "PR head SHA bound to the latest persisted TDD test-review verdict."
    t.string "tdd_review_state", comment: "Local TDD test-review gate state used in ignored label mode."
    t.jsonb "technical_merge_blockers", default: [], null: false, comment: "Bounded internal technical merge stops; independent of human-intervention labels."
    t.string "title", limit: 1000, null: false
    t.datetime "updated_at", null: false
    t.index ["closeout_resolved_by_id"], name: "index_issues_on_closeout_resolved_by_id", where: "(closeout_resolved_by_id IS NOT NULL)"
    t.index ["deployed_at"], name: "idx_issues_deployed_at_on_prs", where: "(is_pull_request = true)"
    t.index ["github_creator_login"], name: "index_issues_on_github_creator_login"
    t.index ["labels"], name: "index_issues_on_labels_gin_open_issues", where: "((is_pull_request = false) AND ((github_state)::text = 'open'::text))", using: :gin
    t.index ["labels"], name: "index_issues_on_labels_gin_open_prs", where: "((is_pull_request = true) AND ((github_state)::text = 'open'::text))", using: :gin
    t.index ["needs_input_since"], name: "index_issues_needs_input_since_active", where: "((paid_state)::text = 'needs_input'::text)"
    t.index ["parent_issue_id"], name: "index_issues_on_parent_issue_id"
    t.index ["partial_completion_at"], name: "index_issues_on_partial_completion_at", where: "(partial_completion_at IS NOT NULL)"
    t.index ["project_id", "auto_pick_excluded_reason"], name: "index_issues_on_auto_pick_exclusion", where: "(auto_pick_excluded_reason IS NOT NULL)"
    t.index ["project_id", "control_priority"], name: "index_issues_on_project_id_and_control_priority"
    t.index ["project_id", "github_issue_id"], name: "index_issues_on_project_id_and_github_issue_id", unique: true
    t.index ["project_id", "github_number"], name: "index_issues_on_project_id_and_github_number"
    t.index ["project_id", "is_pull_request", "pr_review_phase", "github_updated_at"], name: "idx_issues_project_pr_phase_updated_at_desc", order: { github_updated_at: :desc }
    t.index ["project_id", "orphaned_needs_input_label_evaluated_at"], name: "index_issues_pending_orphaned_needs_input_label_evaluation", where: "(orphaned_needs_input_label_evaluated_at IS NULL)"
    t.index ["project_id", "paid_activation_state"], name: "index_issues_on_project_id_and_paid_activation_state"
    t.index ["project_id", "paid_state"], name: "index_issues_on_project_id_and_paid_state"
    t.index ["project_id", "paused"], name: "index_issues_on_project_id_and_paused"
    t.index ["project_id", "pr_review_phase"], name: "idx_issues_pr_review_phase", where: "((is_pull_request = true) AND ((github_state)::text = 'open'::text))"
    t.index ["project_id", "source", "github_state"], name: "idx_issues_on_project_source_state"
    t.index ["relationships_parsed_at"], name: "index_issues_on_relationships_parsed_at"
    t.index ["reopened_by_id"], name: "index_issues_on_reopened_by_id"
    t.index ["source"], name: "index_issues_on_source"
  end

  create_table "knowledge_artifacts", force: :cascade do |t|
    t.string "artifact_type", limit: 100, null: false
    t.bigint "collector_run_id", null: false
    t.string "collector_type", limit: 100, null: false
    t.text "content"
    t.string "content_hash", limit: 64, null: false
    t.datetime "created_at", null: false
    t.string "identifier", limit: 500
    t.jsonb "metadata", default: {}
    t.bigint "project_id", null: false
    t.string "scope_path", limit: 1000
    t.string "status", limit: 50, default: "active", null: false
    t.datetime "updated_at", null: false
    t.index ["collector_run_id", "content_hash"], name: "index_knowledge_artifacts_on_collector_run_id_and_content_hash", unique: true
    t.index ["identifier"], name: "index_knowledge_artifacts_on_identifier_trgm", opclass: :gin_trgm_ops, using: :gin
    t.index ["project_id", "artifact_type", "scope_path", "identifier", "collector_type", "status"], name: "idx_knowledge_artifacts_on_project_type_scope_id_ctype_status"
    t.index ["project_id", "artifact_type", "scope_path", "identifier", "collector_type"], name: "idx_knowledge_artifacts_active_unique", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["project_id", "status", "artifact_type"], name: "idx_knowledge_artifacts_on_project_status_type", comment: "Covers GROUP BY artifact_type WHERE project_id AND status for project show page artifact counts"
    t.index ["project_id", "status", "identifier"], name: "idx_knowledge_artifacts_project_status_identifier"
    t.index ["status"], name: "index_knowledge_artifacts_on_status"
  end

  create_table "knowledge_audit_events", force: :cascade do |t|
    t.string "actor_id", limit: 100
    t.string "actor_type", limit: 50
    t.datetime "created_at", null: false
    t.jsonb "details", default: {}
    t.string "event_type", limit: 100, null: false
    t.bigint "project_id", null: false
    t.string "target_id", limit: 100
    t.string "target_type", limit: 100
    t.index ["created_at"], name: "idx_knowledge_audit_events_on_created_at", using: :brin
    t.index ["event_type"], name: "index_knowledge_audit_events_on_event_type"
    t.index ["project_id", "created_at", "id"], name: "idx_knowledge_audit_events_on_project_created_at_id", order: { created_at: :desc, id: :desc }
    t.index ["target_type", "target_id"], name: "index_knowledge_audit_events_on_target_type_and_target_id"
  end

  create_table "knowledge_chunks", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.string "chunk_type", limit: 50, null: false
    t.text "content", null: false
    t.string "content_hash", limit: 64, null: false
    t.tsvector "content_tsvector"
    t.datetime "created_at", null: false
    t.string "embedding_model", limit: 100
    t.bigint "knowledge_artifact_id", null: false
    t.bigint "project_id", null: false
    t.datetime "redaction_scanned_at"
    t.jsonb "scope_tags", default: []
    t.integer "sequence", default: 0
    t.string "status", limit: 50, default: "active", null: false
    t.datetime "updated_at", null: false
    t.index ["content_hash"], name: "index_knowledge_chunks_on_content_hash"
    t.index ["content_tsvector"], name: "index_knowledge_chunks_on_content_tsvector", using: :gin
    t.index ["knowledge_artifact_id"], name: "index_knowledge_chunks_on_knowledge_artifact_id"
    t.index ["project_id", "status", "knowledge_artifact_id", "sequence"], name: "idx_knowledge_chunks_project_status_artifact_sequence"
  end

  create_table "knowledge_links", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "link_type", limit: 50, null: false
    t.jsonb "metadata", default: {}
    t.uuid "source_chunk_id", null: false
    t.uuid "target_chunk_id", null: false
    t.decimal "weight", precision: 5, scale: 3, default: "1.0"
    t.index ["link_type"], name: "index_knowledge_links_on_link_type"
    t.index ["source_chunk_id", "target_chunk_id", "link_type"], name: "idx_knowledge_links_uniqueness", unique: true
    t.index ["target_chunk_id"], name: "index_knowledge_links_on_target_chunk_id"
  end

  create_table "knowledge_recommendations", comment: "Actionable recommendations generated from knowledge-base usage patterns to improve repository context collection.", force: :cascade do |t|
    t.string "collector_type", limit: 100, comment: "Collector implicated by the recommendation when the action targets a specific collector."
    t.datetime "created_at", null: false
    t.text "description"
    t.text "dismissal_reason", comment: "Reason recorded when a recommendation is dismissed."
    t.datetime "dismissed_at", comment: "When the recommendation was dismissed."
    t.jsonb "evidence", default: {}, null: false, comment: "Structured supporting evidence explaining why the recommendation was generated."
    t.string "priority", limit: 20, default: "medium", null: false
    t.bigint "project_id", null: false
    t.string "recommendation_type", limit: 50, null: false, comment: "Recommendation category such as add_collector, remove_collector, improve_collector, or knowledge_gap."
    t.string "status", limit: 20, default: "pending", null: false, comment: "Recommendation workflow state: pending, accepted, dismissed, or implemented."
    t.datetime "updated_at", null: false
    t.index ["project_id", "recommendation_type"], name: "idx_on_project_id_recommendation_type_333faaed2e"
    t.index ["project_id", "status"], name: "index_knowledge_recommendations_on_project_id_and_status"
  end

  create_table "knowledge_runs", force: :cascade do |t|
    t.datetime "completed_at", comment: "When the run finished (completed or failed). Distinct from updated_at, which is touched by unrelated writes."
    t.datetime "created_at", null: false
    t.string "error_class", limit: 150, comment: "Ruby class name of the terminating error for a failed run, when one was raised (e.g. 'AgentHarness::ProviderError')."
    t.text "error_message", comment: "Human-readable message of the terminating error for a failed run."
    t.string "failure_reason", limit: 100, comment: "Structured reason a failed run ended in failure (e.g. 'in_process_providers_failed', 'containerized_providers_failed', 'no_supported_container_providers'). Nullable on successful runs."
    t.string "final_provider", limit: 50
    t.integer "max_tokens"
    t.string "operation_type", limit: 50, null: false
    t.bigint "project_id", null: false
    t.jsonb "provider_attempts", default: [], null: false
    t.string "proxy_token", limit: 64
    t.string "status", limit: 50, default: "pending", null: false
    t.string "token_limit_status", limit: 50
    t.integer "total_tokens", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["operation_type", "status", "failure_reason"], name: "index_knowledge_runs_on_failure_diagnostics"
    t.index ["project_id", "status", "completed_at"], name: "index_knowledge_runs_on_project_id_and_status"
    t.index ["proxy_token"], name: "index_knowledge_runs_on_proxy_token", unique: true
  end

  create_table "knowledge_usage_stats", comment: "Aggregates how an agent run consumed retrieved knowledge so search/bundle context effectiveness can be analyzed.", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.integer "artifact_count", default: 0, null: false, comment: "Number of distinct artifacts included in the retrieved context."
    t.string "artifact_type", limit: 100, null: false, comment: "Knowledge artifact category consumed by the run, such as code, docs, or decision records."
    t.integer "chunk_count", default: 0, null: false, comment: "Number of knowledge chunks included in the retrieved context."
    t.string "context_type", limit: 50, null: false, comment: "Retrieval mode used to supply context. Currently search or bundle."
    t.datetime "created_at", null: false
    t.string "goal", limit: 50, null: false, comment: "Agent run goal associated with the usage record, such as create_pr or review."
    t.jsonb "metadata", default: {}, null: false, comment: "Additional retrieval details used for reporting or debugging."
    t.bigint "project_id", null: false
    t.integer "token_count", default: 0, null: false, comment: "Approximate token cost of the retrieved knowledge context."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "artifact_type", "context_type"], name: "idx_knowledge_usage_stats_unique", unique: true
    t.index ["artifact_type", "goal"], name: "index_knowledge_usage_stats_on_artifact_type_and_goal"
    t.index ["project_id", "created_at"], name: "index_knowledge_usage_stats_on_project_id_and_created_at"
  end

  create_table "layered_verification_check_results", force: :cascade do |t|
    t.jsonb "agent_reported", default: {}, null: false
    t.bigint "agent_run_id"
    t.string "cause_signature", comment: "Stable detector-provided identity for the underlying discrepancy; evidence locations are observation-specific."
    t.bigint "correspondence_claim_id"
    t.jsonb "cost", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "evidence_ref"
    t.jsonb "evidence_summary", default: {}, null: false
    t.string "execution_state", null: false
    t.jsonb "input_revision", default: {}, null: false
    t.text "limitations", null: false
    t.string "obligation_coverage", null: false
    t.bigint "obligation_id", null: false
    t.string "producer", null: false
    t.jsonb "recorder_verified", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_layered_verification_check_results_on_agent_run_id"
    t.index ["correspondence_claim_id"], name: "idx_on_correspondence_claim_id_48bce69857"
    t.index ["obligation_id"], name: "index_layered_verification_check_results_on_obligation_id"
  end

  create_table "layered_verification_correspondence_claims", force: :cascade do |t|
    t.text "abstraction_boundaries", null: false
    t.text "assumptions", null: false
    t.string "claim_type", null: false
    t.datetime "created_at", null: false
    t.bigint "obligation_id", null: false
    t.text "source_reference", null: false
    t.text "target_reference", null: false
    t.datetime "updated_at", null: false
    t.index ["obligation_id"], name: "idx_on_obligation_id_495e991968"
  end

  create_table "layered_verification_findings", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.string "cause_signature", null: false
    t.jsonb "check_limitations", default: [], null: false
    t.string "correspondence_claim_type", null: false
    t.datetime "created_at", null: false
    t.jsonb "decision", default: {}, null: false
    t.string "obligation_external_identity", null: false
    t.bigint "obligation_id", null: false
    t.jsonb "observations", default: [], null: false
    t.jsonb "observed_behavior", default: {}, null: false
    t.bigint "project_id", null: false
    t.jsonb "source_passages", default: [], null: false
    t.string "status", default: "open", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_layered_verification_findings_on_agent_run_id"
    t.index ["obligation_id"], name: "index_layered_verification_findings_on_obligation_id"
    t.index ["project_id", "obligation_external_identity", "correspondence_claim_type", "cause_signature"], name: "index_layered_verification_findings_identity", unique: true
  end

  create_table "layered_verification_obligations", force: :cascade do |t|
    t.string "approval_state", default: "unresolved", null: false
    t.string "approved_revision_reference"
    t.string "canonical_source_path"
    t.bigint "change_intent_id"
    t.datetime "created_at", null: false
    t.string "external_identity", null: false
    t.string "external_revision"
    t.string "framework", null: false
    t.bigint "project_id", null: false
    t.text "scope_description", null: false
    t.bigint "superseded_by_id"
    t.datetime "synced_at"
    t.datetime "updated_at", null: false
    t.index ["change_intent_id"], name: "index_layered_verification_obligations_on_change_intent_id"
    t.index ["project_id", "framework", "external_identity"], name: "index_layered_verification_obligations_identity", unique: true
    t.index ["superseded_by_id"], name: "index_layered_verification_obligations_on_superseded_by_id"
  end

  create_table "layered_verification_review_approvals", force: :cascade do |t|
    t.datetime "approved_at", null: false
    t.bigint "approved_by_id", null: false
    t.datetime "created_at", null: false
    t.bigint "package_id", null: false
    t.jsonb "provenance", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["approved_by_id"], name: "index_layered_verification_review_approvals_on_approved_by_id"
    t.index ["package_id"], name: "index_layered_verification_review_approvals_on_package_id"
  end

  create_table "layered_verification_review_packages", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.jsonb "bound_inputs", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "package_digest", null: false
    t.bigint "project_id", null: false
    t.integer "revision_number", default: 1, null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "revision_number"], name: "index_layered_verification_review_packages_revision", unique: true
    t.index ["project_id", "package_digest"], name: "index_layered_verification_review_packages_identity"
  end

  create_table "linear_tokens", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "expires_at"
    t.datetime "last_used_at"
    t.string "name", null: false
    t.datetime "revoked_at"
    t.text "token", null: false
    t.datetime "updated_at", null: false
    t.string "validation_error"
    t.string "validation_status", default: "pending", null: false
    t.index ["account_id", "name"], name: "index_linear_tokens_on_account_id_and_name", unique: true
    t.index ["created_by_id"], name: "index_linear_tokens_on_created_by_id"
    t.index ["revoked_at"], name: "index_linear_tokens_on_revoked_at"
  end

  create_table "llm_model_aliases", comment: "Dated alias-to-target mappings. An alias resolves to the target effective at a given as-of time, so historical resolutions stay reproducible.", force: :cascade do |t|
    t.string "alias_name", limit: 200, null: false
    t.datetime "created_at", null: false
    t.datetime "effective_from", null: false, comment: "When this alias started pointing at this target."
    t.datetime "effective_to", comment: "When this mapping stopped applying. NULL means open-ended."
    t.bigint "llm_model_id", null: false
    t.string "source", limit: 40, null: false
    t.datetime "updated_at", null: false
    t.index ["alias_name", "effective_from"], name: "index_llm_model_aliases_on_alias_and_effective_from", unique: true
    t.index ["llm_model_id"], name: "index_llm_model_aliases_on_llm_model_id"
    t.check_constraint "effective_to IS NULL OR effective_to > effective_from", name: "llm_model_aliases_effective_window"
  end

  create_table "llm_model_prices", comment: "Versioned model price observations. One row per model, route, source, and observation time; historical rows are never rewritten.", force: :cascade do |t|
    t.string "billing_kind", limit: 30, null: false, comment: "api, free, subscription_quota, or overage."
    t.decimal "cached_input_price", precision: 12, scale: 6, comment: "Price for cached input tokens under the same conditions."
    t.datetime "created_at", null: false
    t.string "currency", limit: 10, default: "USD", null: false
    t.datetime "expires_at", comment: "Optional expiry carried from the upstream publication."
    t.decimal "input_price", precision: 12, scale: 6, comment: "NIL means the component price is missing (unknown); 0 is an observed zero."
    t.bigint "llm_model_id", null: false
    t.datetime "observed_at", null: false, comment: "When the price was observed/synced."
    t.boolean "operator_override", default: false, null: false, comment: "When true, scheduled sync must not update this row."
    t.decimal "output_price", precision: 12, scale: 6
    t.jsonb "pricing_conditions", default: {}, null: false, comment: "Published conditions the prices apply under (e.g. the raw upstream pricing fragment)."
    t.string "retention_restriction", limit: 60, comment: "Data-retention constraint the price's route is subject to, e.g. zero_data_retention."
    t.string "route", limit: 20, null: false, comment: "Where the price applies: openrouter, direct, or subscription."
    t.string "source", limit: 40, null: false, comment: "Where the observation came from: openrouter_sync, sample_import, operator, ..."
    t.string "units", limit: 40, default: "per_million_tokens", null: false, comment: "What the price columns are denominated in."
    t.datetime "updated_at", null: false
    t.index ["llm_model_id", "route", "observed_at"], name: "index_llm_model_prices_on_model_route_observed_at"
    t.index ["llm_model_id", "route", "source", "observed_at"], name: "index_llm_model_prices_evidence_identity", unique: true
    t.index ["llm_model_id"], name: "index_llm_model_prices_on_llm_model_id"
    t.check_constraint "(input_price IS NULL OR input_price >= 0::numeric) AND (cached_input_price IS NULL OR cached_input_price >= 0::numeric) AND (output_price IS NULL OR output_price >= 0::numeric)", name: "llm_model_prices_nonnegative"
    t.check_constraint "billing_kind::text = ANY (ARRAY['api'::character varying::text, 'free'::character varying::text, 'subscription_quota'::character varying::text, 'overage'::character varying::text])", name: "llm_model_prices_billing_kind"
    t.check_constraint "route::text = ANY (ARRAY['openrouter'::character varying::text, 'direct'::character varying::text, 'subscription'::character varying::text])", name: "llm_model_prices_route"
  end

  create_table "llm_models", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.decimal "capability_score", precision: 4, scale: 2
    t.string "catalog_source", default: "seeded", null: false, comment: "How this model entered the catalog: seeded, openrouter_sync, or manual."
    t.string "category", limit: 50, default: "general", null: false
    t.integer "context_window"
    t.datetime "created_at", null: false
    t.string "data_training_risk", comment: "Whether provider terms indicate prompts may be used for training."
    t.string "display_name", null: false
    t.datetime "expires_at", comment: "Optional expiration time for temporary catalog entries."
    t.string "family", limit: 100
    t.bigint "free_variant_of_id", comment: "Paid model that this free model variant corresponds to."
    t.decimal "input_cost_per_million", precision: 10, scale: 4
    t.jsonb "log_data"
    t.integer "max_output_tokens"
    t.jsonb "metadata", default: {}, null: false
    t.string "model_id", null: false
    t.boolean "operator_active_override", comment: "Explicit operator active/inactive decision. When set, scheduled catalog sync must preserve this value instead of reapplying the snapshot default."
    t.decimal "output_cost_per_million", precision: 10, scale: 4
    t.string "pricing_tier", default: "paid", null: false, comment: "Pricing availability for this model: paid, free, or freemium."
    t.string "provider", limit: 50, null: false
    t.boolean "supports_json_output", default: false, null: false
    t.boolean "supports_tools", default: false, null: false
    t.boolean "supports_vision", default: false, null: false
    t.string "tier", limit: 10
    t.datetime "updated_at", null: false
    t.index ["active"], name: "index_llm_models_on_active"
    t.index ["category"], name: "index_llm_models_on_category"
    t.index ["free_variant_of_id"], name: "index_llm_models_on_free_variant_of_id"
    t.index ["model_id"], name: "index_llm_models_on_model_id", unique: true
    t.index ["provider", "active"], name: "index_llm_models_on_provider_and_active"
    t.index ["tier"], name: "index_llm_models_on_tier"
    t.check_constraint "tier IS NULL OR (tier::text = ANY (ARRAY['low'::character varying::text, 'mid'::character varying::text, 'high'::character varying::text]))", name: "llm_models_tier_check"
  end

  create_table "llm_output_metrics", comment: "Stores scored quality signals for specific LLM-generated artifacts so prompt and output quality can be tracked over time.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.decimal "composite_score", precision: 5, scale: 4, comment: "Weighted aggregate quality score derived from the scores payload."
    t.datetime "created_at", null: false
    t.jsonb "metadata", default: {}, null: false, comment: "Additional scoring context used for reporting or troubleshooting."
    t.string "output_type", limit: 30, null: false, comment: "Artifact category being scored, such as pr_description, issue_title, or decision_record."
    t.bigint "project_id", null: false
    t.string "prompt_slug", limit: 100, null: false, comment: "Logical prompt identifier associated with the generated output."
    t.bigint "prompt_version_id"
    t.jsonb "scores", default: {}, null: false, comment: "Named metric scores used to evaluate the output before calculating any composite score."
    t.bigint "source_id", null: false, comment: "Primary key of the application record whose generated output was scored."
    t.string "source_type", limit: 30, null: false, comment: "Application record type referenced by source_id, such as PullRequest, Issue, or DecisionRecord."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_llm_output_metrics_on_account_id"
    t.index ["output_type"], name: "index_llm_output_metrics_on_output_type"
    t.index ["project_id", "output_type", "created_at"], name: "idx_llm_output_metrics_project_type_time"
    t.index ["project_id", "output_type", "source_type", "source_id"], name: "idx_llm_output_metrics_unique_source", unique: true
    t.index ["prompt_slug", "prompt_version_id"], name: "idx_llm_output_metrics_slug_version"
    t.index ["prompt_version_id"], name: "index_llm_output_metrics_on_prompt_version_id"
    t.index ["source_type", "source_id"], name: "index_llm_output_metrics_on_source_type_and_source_id"
  end

  create_table "login_sessions", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account that owns this login session."
    t.datetime "completed_at"
    t.string "container_id", comment: "Container ID (Claude only)."
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false, comment: "User who initiated the login."
    t.string "credential_name", null: false, comment: "Credential name to create or replace on successful capture."
    t.text "device_code", comment: "Encrypted device_code (Codex only)."
    t.text "error_message"
    t.datetime "expires_at", comment: "Session/device-code expiry."
    t.uuid "external_id", null: false, comment: "Opaque public identifier used in user-facing URLs."
    t.datetime "failed_at"
    t.bigint "integration_credential_id", comment: "Managed credential (Claude only)."
    t.jsonb "metadata", default: {}, null: false, comment: "Structured runtime details."
    t.text "oauth_url", comment: "OAuth URL (Claude only)."
    t.integer "poll_interval", comment: "Seconds between token-endpoint polls (Codex only)."
    t.string "provider", null: false, comment: "Provider: claude or codex."
    t.bigint "runner_credential_id", comment: "Managed credential (Codex only)."
    t.string "session_token", null: false, comment: "Time-boxed shared secret."
    t.string "status", default: "starting", null: false, comment: "Login lifecycle state."
    t.datetime "submitted_at", comment: "When code was submitted (Claude only)."
    t.datetime "updated_at", null: false
    t.string "user_code", comment: "Short code the user enters (Codex only)."
    t.text "verification_uri", comment: "URI the user visits to authorize (Codex only)."
    t.index ["account_id"], name: "index_login_sessions_on_account_id"
    t.index ["created_by_id"], name: "index_login_sessions_on_created_by_id"
    t.index ["external_id"], name: "index_login_sessions_on_external_id", unique: true
    t.index ["integration_credential_id"], name: "index_login_sessions_on_integration_credential_id"
    t.index ["runner_credential_id"], name: "index_login_sessions_on_runner_credential_id"
    t.index ["session_token"], name: "index_login_sessions_on_session_token", unique: true
  end

  create_table "main_ci_states", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.integer "dispatch_count", default: 0, null: false
    t.datetime "dispatched_at"
    t.string "episode_key", limit: 36
    t.jsonb "evidence", default: {}, null: false, comment: "Redacted main-CI failure and complete verified-baseline provenance."
    t.datetime "failed_at"
    t.string "failed_sha", limit: 40
    t.string "observed_sha", limit: 40
    t.bigint "project_id", null: false
    t.bigint "repair_run_id"
    t.string "status", default: "unverified", null: false
    t.datetime "updated_at", null: false
    t.datetime "verified_at"
    t.string "verified_sha", limit: 40
    t.index ["account_id"], name: "index_main_ci_states_on_account_id"
    t.index ["project_id"], name: "index_main_ci_states_on_project_id", unique: true
    t.index ["repair_run_id"], name: "index_main_ci_states_on_repair_run_id"
  end

  create_table "maintenance_finding_occurrences", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "agent_assessment", limit: 32
    t.jsonb "analyzer_provenance", default: {}, null: false
    t.string "category", limit: 100, null: false
    t.text "claim", null: false
    t.jsonb "contrary_evidence", default: [], null: false
    t.datetime "created_at", null: false
    t.string "evidence_source", limit: 16, null: false
    t.jsonb "locations", default: [], null: false
    t.bigint "maintenance_finding_id", null: false
    t.bigint "maintenance_report_id", null: false
    t.string "observed_status", limit: 32, null: false
    t.text "proposed_action"
    t.decimal "raw_tool_confidence", precision: 5, scale: 4
    t.jsonb "supporting_evidence", default: [], null: false
    t.jsonb "symbols", default: [], null: false
    t.datetime "updated_at", null: false
    t.text "validation_plan"
    t.string "verification_disposition", limit: 32, null: false
    t.index ["account_id"], name: "index_maintenance_finding_occurrences_on_account_id"
    t.index ["maintenance_finding_id"], name: "idx_on_maintenance_finding_id_3dbd81edcc"
    t.index ["maintenance_report_id", "maintenance_finding_id"], name: "index_maintenance_occurrences_on_report_and_finding", unique: true
  end

  create_table "maintenance_findings", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "category", limit: 100, null: false
    t.text "claim", null: false
    t.datetime "created_at", null: false
    t.text "dismissal_reason"
    t.string "identity_digest", limit: 64, null: false
    t.jsonb "locations", default: [], null: false
    t.bigint "project_id", null: false
    t.boolean "reassessment_required", default: false, null: false
    t.string "recipe_key", limit: 100, default: "custom", null: false
    t.string "status", limit: 32, default: "open", null: false
    t.string "supporting_evidence_digest", limit: 64
    t.jsonb "symbols", default: [], null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_maintenance_findings_on_account_id"
    t.index ["project_id", "recipe_key", "identity_digest"], name: "index_maintenance_findings_on_recurring_identity", unique: true
  end

  create_table "maintenance_reports", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id", null: false
    t.jsonb "completed_checks", default: [], null: false
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false
    t.jsonb "exclusions", default: [], null: false
    t.jsonb "incomplete_checks", default: [], null: false
    t.string "outcome", limit: 32, null: false
    t.bigint "project_id", null: false
    t.text "resolved_scope"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_maintenance_reports_on_account_id"
    t.index ["agent_run_id"], name: "index_maintenance_reports_on_agent_run_id", unique: true
    t.index ["project_id"], name: "index_maintenance_reports_on_project_id"
  end

  create_table "marketplace_entries", comment: "Team-shareable agent enhancements that can be attached to agent runs", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "added_by_email", limit: 255, null: false
    t.string "added_by_name", limit: 255, null: false
    t.text "certification_notes", comment: "Operator-facing notes describing certification scope, evidence, or gaps."
    t.string "certification_status", limit: 50, default: "uncertified", null: false, comment: "Certification state used to communicate ecosystem support expectations."
    t.datetime "created_at", null: false
    t.bigint "current_version_id", comment: "Current active content snapshot for this marketplace entry."
    t.text "description"
    t.string "documentation_url", limit: 500, comment: "Primary documentation URL for installation and lifecycle guidance."
    t.string "entry_type", limit: 50, null: false, comment: "Logical enhancement category such as skill, plugin, or MCP server."
    t.jsonb "extension_points", default: [], null: false, comment: "Stable Paid extension points this entry targets, such as collectors or workflow strategies."
    t.string "name", limit: 255, null: false
    t.string "provider", limit: 100, comment: "Primary target runtime or provider family for this entry."
    t.string "provider_format", limit: 100, default: "canonical_v1", null: false, comment: "Default artifact schema or provider-native format identifier."
    t.string "source_code_url", limit: 500, comment: "Source repository or package URL for the extension payload."
    t.string "status", limit: 50, default: "draft", null: false, comment: "Lifecycle state for safe rollout and deprecation."
    t.string "support_tier", limit: 50, default: "community", null: false, comment: "Who supports the entry operationally: community, partner, or first-party."
    t.jsonb "tags", default: [], null: false, comment: "Searchable labels for browsing and matching."
    t.string "team_scope", limit: 50, default: "account", null: false, comment: "Marketplace visibility scope within the tenant."
    t.datetime "updated_at", null: false
    t.text "usage_guidance", comment: "Human guidance describing when the entry should be used."
    t.index ["account_id", "certification_status"], name: "idx_marketplace_entries_account_certification"
    t.index ["account_id", "entry_type", "status"], name: "idx_marketplace_entries_lookup"
    t.index ["account_id", "team_scope", "status"], name: "idx_marketplace_entries_scope"
    t.index ["current_version_id"], name: "index_marketplace_entries_on_current_version_id"
    t.index ["extension_points"], name: "index_marketplace_entries_on_extension_points", using: :gin
    t.index ["tags"], name: "index_marketplace_entries_on_tags", using: :gin
  end

  create_table "marketplace_entry_rules", comment: "Account-scoped rules for auto-attaching or defaulting marketplace entries", force: :cascade do |t|
    t.jsonb "conditions", default: {}, null: false, comment: "Run-context conditions that must match before the entry attaches."
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false
    t.bigint "marketplace_entry_id", null: false
    t.string "mode", limit: 50, null: false, comment: "Whether the rule is automatic matching or a team default."
    t.integer "position", default: 0, null: false
    t.text "rationale"
    t.datetime "updated_at", null: false
    t.index ["marketplace_entry_id", "mode", "position"], name: "index_marketplace_entry_rules_on_entry_mode_position"
    t.index ["marketplace_entry_id", "mode"], name: "index_marketplace_entry_rules_unique_mode", unique: true
  end

  create_table "marketplace_entry_versions", comment: "Immutable provider-content snapshots for marketplace entries", force: :cascade do |t|
    t.jsonb "canonical_artifact", default: {}, null: false, comment: "Canonical runtime artifact preserved for rendering into provider-specific payloads."
    t.text "changelog"
    t.jsonb "compatibility_constraints", default: {}, null: false, comment: "Provider, model, runtime, or tool constraints for attachment."
    t.datetime "created_at", null: false
    t.bigint "marketplace_entry_id", null: false
    t.jsonb "renderers", default: {}, null: false, comment: "Provider-specific renderers or native payload snapshots keyed by provider."
    t.jsonb "review_metadata", default: {}, null: false, comment: "Optional approval and review metadata for the version."
    t.datetime "updated_at", null: false
    t.integer "version", default: 1, null: false
    t.index ["marketplace_entry_id", "version"], name: "index_marketplace_entry_versions_unique_version", unique: true
  end

  create_table "mcp_server_definitions", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.jsonb "args", default: [], null: false
    t.string "command", limit: 500
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false
    t.jsonb "env", default: {}, null: false
    t.string "image", limit: 500
    t.string "install_type", limit: 50, null: false
    t.jsonb "log_data"
    t.jsonb "metadata", default: {}, null: false
    t.string "name", limit: 255, null: false
    t.string "transport", limit: 50, null: false
    t.datetime "updated_at", null: false
    t.string "url", limit: 2048
    t.index ["account_id", "enabled"], name: "index_mcp_server_definitions_on_account_id_and_enabled"
    t.index ["account_id", "name"], name: "index_mcp_server_definitions_on_account_id_and_name", unique: true
  end

  create_table "model_availability_checks", comment: "Per (model, runner, auth, account) availability evidence from reconciliation, kept distinct from the global LlmModel catalog so a scheduled sync cannot silently undo a validated availability change or a structured runtime rejection.", force: :cascade do |t|
    t.bigint "account_id", comment: "Null means an account-agnostic (global) reconciliation context."
    t.string "attempted_model_id", comment: "The model id actually attempted, which may differ from llm_model_id's model_id."
    t.string "auth_type", null: false
    t.datetime "checked_at", null: false
    t.datetime "created_at", null: false
    t.datetime "expires_at", comment: "Bounds how long this evidence is trusted before reconciliation must refresh it."
    t.string "incompatibility_type"
    t.bigint "llm_model_id", null: false
    t.text "reason"
    t.string "replacement_model_id", comment: "Policy-eligible candidate suggested at the time of a rejection, never a hardcoded universal fallback."
    t.integer "retry_count", default: 0, null: false
    t.string "runner_key", null: false
    t.string "source", null: false, comment: "What produced this evidence, e.g. agent_harness_compat or runtime_rejection."
    t.string "status", null: false, comment: "available or unavailable, as of checked_at."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_model_availability_checks_on_account_id"
    t.index ["llm_model_id", "runner_key", "auth_type", "account_id"], name: "idx_availability_checks_unique_scoped", unique: true, where: "(account_id IS NOT NULL)"
    t.index ["llm_model_id", "runner_key", "auth_type"], name: "idx_availability_checks_unique_global", unique: true, where: "(account_id IS NULL)"
    t.index ["llm_model_id"], name: "index_model_availability_checks_on_llm_model_id"
    t.index ["status"], name: "index_model_availability_checks_on_status"
  end

  create_table "model_benchmark_results", comment: "Comparable coding-benchmark evidence. A percentage on one named benchmark at one version and effort; never interchangeable with LlmModel.capability_score.", force: :cascade do |t|
    t.string "benchmark_name", limit: 100, null: false, comment: "e.g. Terminal-Bench."
    t.string "benchmark_version", limit: 40, null: false, comment: "e.g. 4.1."
    t.datetime "created_at", null: false
    t.string "effort", comment: "Reasoning effort the score was measured at, e.g. high or medium. NULL when the benchmark has no effort dimension."
    t.datetime "evaluated_at", null: false, comment: "When the benchmark evaluation is dated."
    t.string "evaluated_model", limit: 200, null: false, comment: "The exact model identifier the benchmark evaluated, as reported by the source."
    t.bigint "llm_model_id", null: false
    t.datetime "reviewed_at", comment: "When the import was reviewed."
    t.bigint "reviewed_by_id", comment: "User who reviewed the imported row."
    t.decimal "score", precision: 6, scale: 3, null: false, comment: "Percentage on this benchmark."
    t.string "source", limit: 60, null: false, comment: "e.g. artificial_analysis."
    t.string "test_conditions", comment: "Test conditions the score applies under (harness, scaffolding, attempts)."
    t.datetime "updated_at", null: false
    t.index "llm_model_id, benchmark_name, evaluated_model, COALESCE(effort, ''::character varying), source, benchmark_version, evaluated_at", name: "index_model_benchmark_results_evidence_identity", unique: true
    t.index ["llm_model_id", "evaluated_at"], name: "index_model_benchmark_results_on_model_evaluated_at"
    t.index ["reviewed_by_id"], name: "index_model_benchmark_results_on_reviewed_by_id"
    t.check_constraint "score >= 0::numeric AND score <= 100::numeric", name: "model_benchmark_results_score_range"
  end

  create_table "model_selections", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.integer "budget_limit_cents"
    t.jsonb "candidates", default: [], null: false
    t.decimal "complexity_score", precision: 4, scale: 2
    t.datetime "created_at", null: false
    t.string "escalated_from_tier", limit: 10
    t.string "escalated_reason", limit: 255
    t.bigint "llm_model_id"
    t.text "reasoning"
    t.integer "selection_duration_ms"
    t.string "selector_type", limit: 50, null: false
    t.string "tier", limit: 10, null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_model_selections_on_agent_run_id", unique: true
    t.index ["llm_model_id"], name: "index_model_selections_on_llm_model_id"
    t.index ["selector_type"], name: "index_model_selections_on_selector_type"
    t.index ["tier"], name: "index_model_selections_on_tier"
    t.check_constraint "escalated_from_tier IS NULL OR (escalated_from_tier::text = ANY (ARRAY['low'::character varying::text, 'mid'::character varying::text, 'high'::character varying::text]))", name: "model_selections_escalated_from_tier_check"
    t.check_constraint "tier IS NULL OR (tier::text = ANY (ARRAY['low'::character varying::text, 'mid'::character varying::text, 'high'::character varying::text]))", name: "model_selections_tier_check"
  end

  create_table "notification_rule_states", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.datetime "first_seen_at"
    t.datetime "last_seen_at"
    t.jsonb "metadata", default: {}, null: false
    t.string "source", null: false
    t.bigint "subject_id", null: false
    t.string "subject_type", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "source", "subject_type", "subject_id"], name: "index_notification_rule_states_on_dedup", unique: true
    t.index ["subject_type", "subject_id"], name: "index_notification_rule_states_on_subject"
  end

  create_table "notifications", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "action_url"
    t.boolean "blocking", default: false, null: false, comment: "True when the notification's error state cannot self-resolve and requires human action to resume work."
    t.datetime "created_at", null: false
    t.text "description"
    t.datetime "dismissed_at"
    t.jsonb "metadata", default: {}, null: false
    t.string "nav_section"
    t.datetime "read_at"
    t.datetime "resolved_at"
    t.integer "severity", default: 0, null: false
    t.string "source", null: false
    t.bigint "subject_id"
    t.string "subject_type"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["account_id", "blocking", "read_at"], name: "index_notifications_on_badge", where: "((dismissed_at IS NULL) AND (resolved_at IS NULL))"
    t.index ["account_id", "read_at", "dismissed_at"], name: "index_notifications_on_unread"
    t.index ["account_id", "source", "subject_type", "subject_id"], name: "index_notifications_on_dedup_account_wide", unique: true, where: "(user_id IS NULL)"
    t.index ["account_id", "user_id", "source", "subject_type", "subject_id"], name: "index_notifications_on_dedup", unique: true
    t.index ["subject_type", "subject_id"], name: "index_notifications_on_subject"
    t.index ["user_id"], name: "index_notifications_on_user_id"
  end

  create_table "onboarding_steps", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.jsonb "metadata", default: {}
    t.integer "position", null: false
    t.string "status", default: "pending", null: false
    t.string "step", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "position"], name: "index_onboarding_steps_on_account_id_and_position"
    t.index ["account_id", "step"], name: "index_onboarding_steps_on_account_id_and_step", unique: true
  end

  create_table "openrouter_zdr_catalogs", force: :cascade do |t|
    t.string "catalog_key", null: false
    t.datetime "created_at", null: false
    t.datetime "last_attempted_at"
    t.datetime "last_successful_at"
    t.string "unavailability_reason"
    t.datetime "unavailable_at"
    t.datetime "updated_at", null: false
    t.index ["catalog_key"], name: "index_openrouter_zdr_catalogs_on_catalog_key", unique: true
  end

  create_table "openrouter_zdr_models", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "endpoint_count", default: 0, null: false
    t.jsonb "endpoint_payloads", default: [], null: false
    t.datetime "last_seen_at", null: false
    t.string "model_id", null: false
    t.datetime "updated_at", null: false
    t.index ["model_id"], name: "index_openrouter_zdr_models_on_model_id", unique: true
  end

  create_table "orchestration_decisions", comment: "Structured log of orchestration decisions for later workflow analysis and learning.", force: :cascade do |t|
    t.string "actor", limit: 100, null: false, comment: "Component or role that made the decision, such as workflow, planner, scheduler, or human."
    t.bigint "agent_run_id", comment: "Agent run whose workflow emitted the decision when a specific run exists."
    t.jsonb "context", default: {}, null: false, comment: "Context snapshot used to make the decision, typically issue, project, and workflow features."
    t.datetime "created_at", null: false
    t.string "decision_type", limit: 100, null: false, comment: "Decision category such as decompose, select_agent, parallelize, retry, or escalate."
    t.jsonb "inputs", default: {}, null: false, comment: "Structured inputs or options considered before the decision."
    t.jsonb "outcome_references", default: [], null: false, comment: "References to later runs, metrics, or artifacts used to attribute outcomes back to this decision."
    t.jsonb "outputs", default: {}, null: false, comment: "Structured payload describing what the workflow decided."
    t.bigint "project_id", null: false, comment: "Owning project for tenant isolation and project-level analysis."
    t.bigint "strategy_version_id"
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "created_at", "id"], name: "idx_orchestration_decisions_run_recent"
    t.index ["agent_run_id", "decision_type", "created_at"], name: "idx_orchestration_decisions_run_type_created"
    t.index ["project_id", "actor", "created_at"], name: "idx_orchestration_decisions_project_actor_created"
    t.index ["project_id", "created_at", "id"], name: "idx_orchestration_decisions_project_recent"
    t.index ["project_id", "decision_type", "created_at"], name: "idx_orchestration_decisions_project_type_created"
    t.index ["strategy_version_id"], name: "index_orchestration_decisions_on_strategy_version_id"
  end

  create_table "orchestration_strategies", comment: "Persisted orchestration workflow configurations extracted from hardcoded defaults", force: :cascade do |t|
    t.bigint "account_id", comment: "NULL = system-wide default; set = account-level override"
    t.boolean "active", default: true, null: false, comment: "Whether this strategy is currently in effect"
    t.jsonb "configuration", default: {}, null: false, comment: "Strategy-specific configuration data"
    t.datetime "created_at", null: false
    t.string "idempotency_key"
    t.jsonb "log_data"
    t.string "name", null: false, comment: "Human-readable name for this strategy"
    t.string "strategy_type", null: false, comment: "Category: review_settings, quality_gate, execution_timeouts, retry_policies, agent_settings, feature_orchestration, provider_resolution"
    t.datetime "updated_at", null: false
    t.integer "version", default: 1, null: false, comment: "Monotonically increasing version for audit trail"
    t.index ["account_id", "strategy_type", "idempotency_key"], name: "index_orchestration_strategies_on_idempotency_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["account_id"], name: "index_orchestration_strategies_on_account_id"
    t.index ["active"], name: "index_orchestration_strategies_on_active"
    t.index ["strategy_type", "account_id"], name: "idx_orchestration_strategies_active_type_account", unique: true, where: "(active = true)", nulls_not_distinct: true
    t.index ["strategy_type"], name: "index_orchestration_strategies_on_strategy_type"
  end

  create_table "outcome_feedback_histories", comment: "Append-only history of outcome-feedback submissions, changes, and withdrawals.", force: :cascade do |t|
    t.string "acceptance_revision"
    t.bigint "account_id", null: false
    t.bigint "actor_id", null: false
    t.datetime "created_at", null: false
    t.string "event", limit: 20, null: false
    t.text "expected_behavior"
    t.string "implementation_revision"
    t.text "observed_behavior"
    t.datetime "occurred_at", null: false
    t.bigint "outcome_feedback_id", null: false
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.string "vote"
    t.index ["account_id"], name: "index_outcome_feedback_histories_on_account_id"
    t.index ["actor_id"], name: "index_outcome_feedback_histories_on_actor_id"
    t.index ["outcome_feedback_id", "occurred_at"], name: "idx_on_outcome_feedback_id_occurred_at_22471f19a2"
    t.index ["project_id"], name: "index_outcome_feedback_histories_on_project_id"
    t.check_constraint "event::text = ANY (ARRAY['submitted'::character varying::text, 'withdrawn'::character varying::text])", name: "outcome_feedback_history_event"
  end

  create_table "outcome_feedbacks", comment: "Revision-bound human feedback. It is distinct from recorder-owned quality metrics.", force: :cascade do |t|
    t.string "acceptance_revision"
    t.bigint "account_id", null: false
    t.bigint "author_id", null: false
    t.datetime "created_at", null: false
    t.string "criterion_key"
    t.string "criterion_revision"
    t.text "expected_behavior"
    t.bigint "feature_intent_id"
    t.integer "generation", default: 1, null: false
    t.string "implementation_revision"
    t.text "observed_behavior"
    t.bigint "project_id", null: false
    t.uuid "public_id", default: -> { "gen_random_uuid()" }, null: false
    t.string "state", limit: 12, default: "active", null: false
    t.datetime "submitted_at", null: false
    t.string "target_key", null: false
    t.string "target_kind", limit: 20, null: false
    t.datetime "updated_at", null: false
    t.string "vote", limit: 12, null: false
    t.datetime "withdrawn_at"
    t.index ["account_id"], name: "index_outcome_feedbacks_on_account_id"
    t.index ["author_id"], name: "index_outcome_feedbacks_on_author_id"
    t.index ["feature_intent_id"], name: "index_outcome_feedbacks_on_feature_intent_id"
    t.index ["id", "project_id", "account_id"], name: "idx_outcome_feedback_parent_scope", unique: true
    t.index ["project_id", "author_id", "target_kind", "target_key"], name: "index_outcome_feedback_active_author_target", unique: true, where: "((state)::text = 'active'::text)"
    t.index ["project_id", "submitted_at"], name: "index_outcome_feedbacks_on_project_id_and_submitted_at"
    t.index ["public_id"], name: "index_outcome_feedbacks_on_public_id", unique: true
    t.check_constraint "generation > 0", name: "outcome_feedback_generation"
    t.check_constraint "state::text = ANY (ARRAY['active'::character varying::text, 'withdrawn'::character varying::text])", name: "outcome_feedback_state"
    t.check_constraint "target_kind::text = ANY (ARRAY['project'::character varying::text, 'feature'::character varying::text, 'criterion'::character varying::text])", name: "outcome_feedback_target_kind"
    t.check_constraint "vote::text = ANY (ARRAY['positive'::character varying::text, 'negative'::character varying::text])", name: "outcome_feedback_vote"
  end

  create_table "page_load_measurements", comment: "Page load timings captured while screenshotting a pull request's changed routes. One row per route per capture; the durable source of truth behind the per-project page-load ledger export.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id", comment: "The capture run that produced the measurement; nullified when the run is pruned."
    t.datetime "captured_at", null: false
    t.string "commit_sha", limit: 64, null: false
    t.datetime "created_at", null: false
    t.integer "dcl_ms", comment: "Median DOMContentLoaded, milliseconds from navigation start."
    t.integer "fcp_ms", comment: "Median first contentful paint; null when the page produced no qualifying paint."
    t.integer "http_status", comment: "Status of the measured navigation. A change here disqualifies comparison."
    t.integer "lcp_ms", comment: "Median largest contentful paint; null when no LCP entry was observed."
    t.integer "load_ms", comment: "Median load event end, milliseconds from navigation start."
    t.bigint "project_id", null: false
    t.integer "pull_request_number", null: false
    t.string "route_name", limit: 255, null: false, comment: "Screenshot route name; the series key for trend and regression comparison."
    t.string "route_path", limit: 2048, comment: "Path the route resolved to. A change here disqualifies comparison against an earlier capture."
    t.integer "sample_count", default: 1, null: false
    t.jsonb "samples", default: {}, null: false, comment: "Per-metric raw sample values with min/max, so measurement noise stays inspectable."
    t.string "source", limit: 40, default: "screenshot_capture", null: false, comment: "Which pipeline measured this: screenshot_capture today."
    t.integer "ttfb_ms", comment: "Median time to first byte, milliseconds from navigation start."
    t.datetime "updated_at", null: false
    t.integer "viewport_height"
    t.integer "viewport_width"
    t.index ["account_id"], name: "index_page_load_measurements_on_account_id"
    t.index ["agent_run_id"], name: "index_page_load_measurements_on_agent_run_id"
    t.index ["captured_at"], name: "idx_page_load_measurements_captured_at"
    t.index ["project_id", "pull_request_number", "commit_sha", "route_name"], name: "idx_page_load_measurements_capture_route", unique: true
    t.index ["project_id", "pull_request_number", "route_name"], name: "idx_page_load_measurements_pr_route"
    t.index ["project_id", "route_name", "captured_at"], name: "idx_page_load_measurements_route_recent", order: { captured_at: :desc }
    t.check_constraint "sample_count >= 1", name: "chk_page_load_measurements_sample_count"
    t.check_constraint "source::text = 'screenshot_capture'::text", name: "chk_page_load_measurements_source_valid"
  end

  create_table "page_load_regression_findings", comment: "Confirmed page load regressions on a pull request. At most one open finding per pull request and route; actionable findings drive the performance_regression follow-up run.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.boolean "actionable", default: false, null: false, comment: "True when the route was in the capture's screenshot hints — a page this pull request actually touched."
    t.bigint "agent_run_id", comment: "The capture run that raised the finding."
    t.string "baseline_commit_sha", limit: 64, null: false
    t.integer "baseline_ms", null: false
    t.jsonb "changed_files", default: [], null: false, comment: "The pull request's changed files at the time of the finding, carried into the follow-up run's prompt."
    t.string "commit_sha", limit: 64, null: false
    t.string "comparison_metric", limit: 20, null: false, comment: "Metric the comparison used: lcp_ms or the load_ms fallback."
    t.datetime "created_at", null: false
    t.integer "current_ms", null: false
    t.integer "delta_ms", null: false
    t.decimal "delta_ratio", precision: 8, scale: 4, null: false
    t.integer "followup_attempts", default: 0, null: false, comment: "Follow-up runs queued for this finding. Caps automated retries so a regression the agent cannot fix stops consuming runner budget."
    t.bigint "project_id", null: false
    t.integer "pull_request_number", null: false
    t.datetime "resolved_at"
    t.string "route_name", limit: 255, null: false
    t.string "route_path", limit: 2048, comment: "Path the regressed route resolved to when the finding was raised; copied into the follow-up run's prompt so the agent can reproduce and diagnose the regression."
    t.jsonb "sample_spread", default: {}, null: false, comment: "Min/max of the samples behind each side of the comparison."
    t.string "status", limit: 20, default: "open", null: false, comment: "open, resolved (back within threshold), or superseded (route no longer measured)."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_page_load_regression_findings_on_account_id"
    t.index ["agent_run_id"], name: "index_page_load_regression_findings_on_agent_run_id"
    t.index ["project_id", "pull_request_number", "route_name"], name: "idx_page_load_findings_one_open_per_route", unique: true, where: "((status)::text = 'open'::text)"
    t.index ["project_id", "pull_request_number", "status"], name: "idx_page_load_findings_pr_status"
    t.check_constraint "followup_attempts >= 0", name: "chk_page_load_findings_attempts_non_negative"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying::text, 'resolved'::character varying::text, 'superseded'::character varying::text])", name: "chk_page_load_findings_status_valid"
  end

  create_table "partial_closeout_projection_entries", force: :cascade do |t|
    t.jsonb "blockers", default: [], null: false, comment: "Structured live-admission diagnostics."
    t.datetime "created_at", null: false
    t.string "evidence_digest", null: false, comment: "Closeout evidence generation used for this stall."
    t.bigint "issue_id", null: false
    t.bigint "project_id", null: false
    t.string "projection_generation", null: false, comment: "Checkpoint generation that produced this row."
    t.jsonb "status", default: {}, null: false, comment: "Persisted closeout outcome and prerequisites."
    t.datetime "updated_at", null: false
    t.index ["issue_id"], name: "index_partial_closeout_projection_entries_on_issue_id", unique: true
    t.index ["project_id", "projection_generation"], name: "idx_partial_closeout_projection_entries_generation"
  end

  create_table "partial_closeout_projections", force: :cascade do |t|
    t.datetime "computed_at", comment: "When the last successful stall projection was committed."
    t.datetime "created_at", null: false
    t.string "generation", comment: "Identity of the last atomically replaced projection."
    t.string "input_fingerprint", limit: 64, comment: "Fingerprint of admission-input counts and latest updates."
    t.datetime "input_watermark", comment: "Newest admission input included in the projection."
    t.jsonb "last_failure", default: {}, null: false, comment: "Bounded metadata for the latest projection failure."
    t.datetime "last_failure_at", comment: "When the latest projection attempt failed."
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id"], name: "index_partial_closeout_projections_on_project_id", unique: true
  end

  create_table "pending_install_claims", comment: "Server-side claims tying a freshly-returned GitHub App installation to a Paid account, so the signed `installation` webhook can finalize the GithubInstallation row for a first-time install into a brand-new org where the existing signals (project owner match, prior installation row) cannot resolve the account.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false, comment: "When this claim becomes invalid; a stale claim must never authorize a binding"
    t.bigint "github_installation_id", null: false, comment: "GitHub installation ID returned by the post-install redirect (callback or setup_url)"
    t.string "source", null: false, comment: "How the claim was created: callback_with_state (user-initiated SaaS flow with verified CSRF state), operator_setup (self-hosted setup_url redirect, operator-authenticated)"
    t.string "state_token", comment: "Opaque CSRF state token tied to the user's session at install time; included for audit / forensic value, not used as a binding signal in itself"
    t.datetime "updated_at", null: false
    t.index ["account_id", "github_installation_id"], name: "idx_pending_install_claims_on_account_installation", unique: true
    t.index ["expires_at"], name: "index_pending_install_claims_on_expires_at"
    t.index ["github_installation_id"], name: "index_pending_install_claims_on_github_installation_id"
  end

  create_table "personal_access_tokens", id: :uuid, default: -> { "gen_random_uuid()" }, comment: "Personal access tokens for /api/v1 mobile API bearer auth. Only the SHA-256 digest of the paid_pat_ secret is persisted.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Bearer tenant (the user's account; drives tenant context on bearer resolution)."
    t.datetime "created_at", null: false
    t.datetime "expires_at", comment: "Optional expiry; blank means no expiry."
    t.datetime "last_used_at", comment: "Throttled usage stamp (written at most once per 5 minutes); feeds the revocation UI only."
    t.jsonb "log_data"
    t.string "name", null: false, comment: "User-assigned label for the revocation UI; unique per user."
    t.datetime "revoked_at", comment: "Soft revocation timestamp; blank means active."
    t.jsonb "scopes", default: ["inbox", "chat"], null: false, comment: "Token scopes; v1 ships the full default set."
    t.string "token_digest", null: false, comment: "SHA-256 base64digest of the full paid_pat_ secret; unique."
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false, comment: "Bearer subject (the user the token authenticates)."
    t.index ["account_id"], name: "index_personal_access_tokens_on_account_id"
    t.index ["revoked_at"], name: "index_personal_access_tokens_on_revoked_at"
    t.index ["token_digest"], name: "index_personal_access_tokens_on_token_digest", unique: true
    t.index ["user_id", "name"], name: "index_personal_access_tokens_on_user_id_and_name", unique: true
  end

  create_table "pghero_overview_findings", comment: "Development PgHero Overview scan state; system-wide, not tenant-owned.", force: :cascade do |t|
    t.jsonb "assessment", default: {}, null: false
    t.integer "consecutive_observations", default: 0, null: false
    t.datetime "created_at", null: false
    t.text "database", null: false
    t.text "finding_key", null: false
    t.text "finding_type", null: false
    t.datetime "first_seen_at", null: false
    t.bigint "github_issue_number"
    t.datetime "issue_last_updated_at"
    t.datetime "last_seen_at", null: false
    t.jsonb "observation", default: {}, null: false
    t.bigint "project_id", null: false
    t.jsonb "recovery_evidence", default: {}, null: false, comment: "Fresh slow-query recovery or recurrence confirmations."
    t.bigint "repair_id"
    t.datetime "resolved_at"
    t.datetime "updated_at", null: false
    t.index ["project_id", "database", "finding_key"], name: "index_pghero_overview_findings_on_project_db_finding_key", unique: true
    t.index ["repair_id"], name: "index_pghero_overview_findings_on_repair_id"
  end

  create_table "pghero_overview_repairs", comment: "Project-scoped development database repair ownership.", force: :cascade do |t|
    t.jsonb "acceptance_evidence", default: {"status" => "not_required"}, null: false, comment: "Explicit repair acceptance requirement and evidence, when required."
    t.datetime "created_at", null: false
    t.text "database", null: false
    t.bigint "github_issue_number"
    t.bigint "github_pr_number"
    t.text "instructions", default: "", null: false
    t.datetime "issue_last_updated_at"
    t.boolean "managed_issue", default: true, null: false
    t.bigint "project_id", null: false
    t.text "rationale", default: "", null: false
    t.text "repair_key", null: false
    t.datetime "resolved_at"
    t.datetime "scanner_closed_at", comment: "When this scanner last closed the managed GitHub issue."
    t.text "title", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id", "database", "repair_key"], name: "index_pghero_repairs_on_project_database_key", unique: true
  end

  create_table "pghero_queries", comment: "Normalized SQL for development database diagnostics; system-wide, not tenant-owned.", force: :cascade do |t|
    t.text "query"
    t.index ["query"], name: "index_pghero_queries_on_query", using: :hash
  end

  create_table "pghero_query_stats", comment: "Development PgHero interval samples, retained for 14 days.", force: :cascade do |t|
    t.bigint "calls"
    t.datetime "captured_at", precision: nil
    t.text "database"
    t.bigint "query_hash"
    t.bigint "query_id"
    t.float "total_time", comment: "Combined planning and execution milliseconds."
    t.text "user"
    t.index ["database", "captured_at"], name: "index_pghero_query_stats_on_database_and_captured_at"
    t.index ["query_id"], name: "index_pghero_query_stats_on_query_id"
  end

  create_table "pghero_space_stats", comment: "Development PgHero daily relation sizes, retained for 14 days.", force: :cascade do |t|
    t.datetime "captured_at", precision: nil
    t.text "database"
    t.text "relation"
    t.text "schema"
    t.bigint "size"
    t.index ["database", "captured_at"], name: "index_pghero_space_stats_on_database_and_captured_at"
  end

  create_table "pr_templates", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.boolean "enabled", default: true, null: false
    t.jsonb "log_data"
    t.string "name", limit: 255, null: false
    t.integer "position", default: 0, null: false
    t.string "pr_type", limit: 50, default: "default", null: false
    t.bigint "project_id"
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["account_id", "name"], name: "idx_pr_templates_account_name_unique", unique: true, where: "((project_id IS NULL) AND (user_id IS NULL))"
    t.index ["account_id", "position"], name: "idx_pr_templates_account_position", where: "((project_id IS NULL) AND (user_id IS NULL))"
    t.index ["account_id"], name: "index_pr_templates_on_account_id"
    t.index ["project_id", "name"], name: "idx_pr_templates_project_name_unique", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["project_id", "position"], name: "idx_pr_templates_project_position", where: "(project_id IS NOT NULL)"
    t.index ["project_id"], name: "index_pr_templates_on_project_id"
    t.index ["user_id", "name"], name: "idx_pr_templates_user_name_unique", unique: true, where: "((user_id IS NOT NULL) AND (project_id IS NULL))"
    t.index ["user_id", "position"], name: "idx_pr_templates_user_position", where: "(user_id IS NOT NULL)"
    t.index ["user_id"], name: "index_pr_templates_on_user_id"
    t.check_constraint "NOT (project_id IS NOT NULL AND user_id IS NOT NULL)", name: "pr_templates_scope_check"
  end

  create_table "pre_commit_requirements", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "check_type", limit: 50, default: "shell_command", null: false
    t.text "command", null: false
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false
    t.string "failure_behavior", limit: 50, default: "block", null: false
    t.text "fix_command"
    t.jsonb "log_data"
    t.jsonb "measurement_recipe"
    t.string "name", limit: 255, null: false
    t.integer "native_timeout_seconds", default: 300, null: false, comment: "Reviewed isolated native validation deadline; ordinary pre-commit and LLM deadlines are independent."
    t.integer "position", default: 0, null: false
    t.bigint "project_id"
    t.boolean "run_before_commit", default: true, null: false, comment: "False leaves the recipe available for authorized acceptance without ordinary commit execution."
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["account_id", "name"], name: "idx_pre_commit_requirements_account_name_unique", unique: true, where: "((project_id IS NULL) AND (user_id IS NULL))"
    t.index ["account_id", "position"], name: "idx_pre_commit_requirements_account_position", where: "((project_id IS NULL) AND (user_id IS NULL))"
    t.index ["account_id"], name: "index_pre_commit_requirements_on_account_id"
    t.index ["project_id", "name"], name: "idx_pre_commit_requirements_project_name_unique", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["project_id", "position"], name: "idx_pre_commit_requirements_project_position", where: "(project_id IS NOT NULL)"
    t.index ["project_id"], name: "index_pre_commit_requirements_on_project_id"
    t.index ["user_id", "name"], name: "idx_pre_commit_requirements_user_name_unique", unique: true, where: "((user_id IS NOT NULL) AND (project_id IS NULL))"
    t.index ["user_id", "position"], name: "idx_pre_commit_requirements_user_position", where: "(user_id IS NOT NULL)"
    t.index ["user_id"], name: "index_pre_commit_requirements_on_user_id"
    t.check_constraint "NOT (project_id IS NOT NULL AND user_id IS NOT NULL)", name: "chk_pre_commit_requirements_exclusive_scope"
    t.check_constraint "native_timeout_seconds >= 1 AND native_timeout_seconds <= 900", name: "pre_commit_requirements_native_timeout_bounds"
  end

  create_table "preview_provision_states", comment: "Shared baseline snapshots for overlapping preview/screenshot provisioning on the same agent run.", force: :cascade do |t|
    t.integer "active_count", default: 0, null: false, comment: "Number of in-flight preview provisions currently sharing this baseline snapshot."
    t.bigint "agent_run_id", null: false
    t.jsonb "baseline_service_container_ids", default: [], null: false, comment: "Agent run service container ids before the first overlapping preview mutated the run state."
    t.jsonb "baseline_service_environment", default: {}, null: false, comment: "Agent run service environment before the first overlapping preview mutated the run state."
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_preview_provision_states_on_agent_run_id", unique: true
  end

  create_table "preview_sessions", comment: "Live web app preview sessions bridging a tunnel port to the Rails reverse proxy for human review.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Owning account for tenant isolation and RLS."
    t.bigint "agent_run_id", comment: "Optional originating agent run that produced the previewed changes."
    t.string "branch_name", limit: 255, null: false, comment: "Git branch (or commit context) checked out in the preview container."
    t.string "container_id", limit: 128, comment: "Docker container id running the previewed web app behind the tunnel."
    t.datetime "created_at", null: false
    t.bigint "created_by_id", comment: "User who started the preview."
    t.text "error_message", comment: "Human-readable failure reason shown in the UI error state when status is failed."
    t.datetime "expires_at", null: false, comment: "Hard TTL after which the preview is stopped and its container/tunnel/port are reclaimed."
    t.string "framework", limit: 64, comment: "Detected web framework (rails, phoenix, django, nextjs, etc.) shown as preview metadata."
    t.datetime "last_accessed_at", comment: "Last time the proxy served a request for this session; used for idle-based expiry."
    t.datetime "last_active_at", comment: "Most recent time the preview was confirmed reachable/interacted with."
    t.bigint "project_id", null: false, comment: "Project the preview belongs to; drives account-scoped authorization."
    t.string "status", limit: 50, default: "pending", null: false, comment: "Lifecycle state: provisioning, starting, ready, active, expiring, stopped, failed."
    t.string "token", limit: 64, null: false, comment: "Opaque, random secret embedded in the proxy path /previews/:token/*. Acts as the proxy credential."
    t.integer "tunnel_port", comment: "Allocated localhost port on the Rails host that the rathole tunnel bridges to the container app."
    t.datetime "updated_at", null: false
    t.index ["account_id", "status", "expires_at"], name: "idx_preview_sessions_on_account_status_expires"
    t.index ["agent_run_id"], name: "index_preview_sessions_on_agent_run_id"
    t.index ["project_id", "created_at"], name: "index_preview_sessions_on_project_id_and_created_at", order: { created_at: :desc }
    t.index ["project_id", "status"], name: "index_preview_sessions_on_project_and_status"
    t.index ["status", "expires_at"], name: "index_preview_sessions_on_status_and_expires_at"
    t.index ["token"], name: "index_preview_sessions_on_token", unique: true
    t.index ["tunnel_port"], name: "index_preview_sessions_on_tunnel_port_active", unique: true, where: "((status)::text = ANY (ARRAY[('pending'::character varying)::text, ('provisioning'::character varying)::text, ('starting'::character varying)::text, ('ready'::character varying)::text]))"
  end

  create_table "preview_tunnel_port_reservations", comment: "Shared preview tunnel port reservations across Rails processes", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "reservation_key", null: false, comment: "Stable preview session key that owns the reserved port"
    t.integer "tunnel_port", null: false, comment: "Host-side TCP port reserved for the preview tunnel"
    t.datetime "updated_at", null: false
    t.index ["reservation_key"], name: "index_preview_tunnel_port_reservations_on_reservation_key", unique: true
    t.index ["tunnel_port"], name: "index_preview_tunnel_port_reservations_on_tunnel_port", unique: true
  end

  create_table "preview_tunnel_reservations", comment: "Tracks preview tunnel ports reserved across Ruby processes so concurrent preview boots cannot allocate the same port.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "owner_key", comment: "Logical owner identifier for the process/session that reserved the preview tunnel port."
    t.integer "owner_pid", comment: "PID of the worker process that created the reservation so dead-worker leases can be reclaimed."
    t.integer "port", null: false, comment: "TCP port reserved for a preview tunnel listener on the control-plane host."
    t.datetime "updated_at", null: false
    t.index ["port"], name: "index_preview_tunnel_reservations_on_port", unique: true
  end

  create_table "project_baselines", comment: "Stores per-project historical baselines for run metrics so anomalies can be detected against recent norms.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "last_calculated_at", comment: "When the baseline values were last recomputed."
    t.float "mean", default: 0.0, null: false, comment: "Historical mean value for the tracked metric."
    t.string "metric_name", limit: 50, null: false, comment: "Tracked agent run metric summarized by this baseline, such as tokens_total, duration_seconds, iterations, or cost_cents."
    t.float "p95", default: 0.0, null: false, comment: "Ninety-fifth percentile for the tracked metric."
    t.bigint "project_id", null: false
    t.integer "sample_count", default: 0, null: false, comment: "Number of runs contributing to the baseline calculation."
    t.float "standard_deviation", default: 0.0, null: false, comment: "Historical standard deviation for the tracked metric."
    t.datetime "updated_at", null: false
    t.index ["project_id", "metric_name"], name: "index_project_baselines_on_project_id_and_metric_name", unique: true
  end

  create_table "project_convention_detections", comment: "Repository-derived convention detections captured for a specific project version.", force: :cascade do |t|
    t.string "category", comment: "Typed convention category, such as commit_convention_policy or hook_system."
    t.decimal "confidence", precision: 4, scale: 3, default: "1.0", null: false, comment: "Detector confidence from 0.0 to 1.0."
    t.datetime "created_at", null: false
    t.datetime "detected_at", null: false, comment: "Timestamp when the repository scan produced this detection."
    t.string "detector_key", null: false, comment: "Detector responsible for producing this normalized convention record."
    t.jsonb "evidence", default: {}, null: false, comment: "Structured supporting evidence with source files and matched signals."
    t.string "key", null: false, comment: "Convention key detected from repository evidence."
    t.bigint "project_id", null: false, comment: "Project whose repository conventions were detected."
    t.bigint "project_version_id", null: false, comment: "Project version whose tree was scanned."
    t.datetime "updated_at", null: false
    t.jsonb "value", default: {}, null: false, comment: "Normalized detected convention payload."
    t.index ["project_id", "key"], name: "index_project_convention_detections_on_project_id_and_key"
    t.index ["project_version_id", "key", "detector_key"], name: "idx_project_convention_detections_unique_detector", unique: true
  end

  create_table "project_convention_overrides", comment: "Explicit per-project overrides for detected repository conventions.", force: :cascade do |t|
    t.string "category", comment: "Typed convention category, such as commit_convention_policy or hook_system."
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false, comment: "Disabled overrides act as tombstones against detected defaults."
    t.string "key", null: false, comment: "Convention key being overridden, such as commit_messages."
    t.string "mode", default: "apply", null: false, comment: "Override handling policy: apply, warn, or ignore."
    t.bigint "project_id", null: false, comment: "Project receiving the explicit convention override."
    t.text "rationale", comment: "User-entered reason for overriding the detected convention."
    t.datetime "updated_at", null: false
    t.jsonb "value", default: {}, null: false, comment: "Explicit project-scoped convention override payload."
    t.index ["project_id", "key"], name: "index_project_convention_overrides_on_project_id_and_key", unique: true
  end

  create_table "project_convention_recommendations", comment: "Actionable convention-based recommendations for a project, with dismissal and audit tracking.", force: :cascade do |t|
    t.string "action_type", limit: 50, null: false, comment: "Recommended action: apply_in_paid, open_pr, apply_github_side"
    t.datetime "applied_at", comment: "When the recommendation was applied"
    t.bigint "applied_by_id", comment: "User who applied the recommendation"
    t.string "convention_key", limit: 100, null: false, comment: "Convention key this recommendation relates to (e.g. commit_style, hook_manager)"
    t.datetime "created_at", null: false
    t.text "description", null: false, comment: "Explanation of why the recommendation exists and what it does"
    t.string "dismissal_reason", comment: "User-provided reason for dismissal"
    t.datetime "dismissed_at", comment: "When the recommendation was dismissed"
    t.bigint "dismissed_by_id", comment: "User who dismissed the recommendation"
    t.jsonb "evidence", default: {}, null: false, comment: "Supporting evidence from detection that triggered this recommendation"
    t.datetime "generated_at", comment: "When the recommendation was generated from detection data"
    t.bigint "project_id", null: false, comment: "The project this recommendation belongs to"
    t.string "status", limit: 30, default: "pending", null: false, comment: "Lifecycle: pending, applied, dismissed"
    t.string "title", limit: 255, null: false, comment: "Short human-readable recommendation title"
    t.datetime "updated_at", null: false
    t.index ["applied_by_id"], name: "index_project_convention_recommendations_on_applied_by_id"
    t.index ["dismissed_by_id"], name: "index_project_convention_recommendations_on_dismissed_by_id"
    t.index ["project_id", "convention_key", "action_type"], name: "index_convention_recs_on_project_key_action", unique: true, where: "((status)::text = 'pending'::text)"
    t.index ["project_id", "status"], name: "index_convention_recs_on_project_status"
  end

  create_table "project_delegation_intent_checkpoints", comment: "Grouped material intent questions and their immutable settlement binding.", force: :cascade do |t|
    t.jsonb "affected_scope", default: {}, null: false
    t.jsonb "alternatives", default: [], null: false
    t.jsonb "consequences", default: [], null: false
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: [], null: false
    t.bigint "feature_intent_id", null: false
    t.string "proposed_acceptance_revision"
    t.string "proposed_design_revision"
    t.text "recommendation", null: false
    t.string "status", default: "open", null: false
    t.datetime "updated_at", null: false
    t.index ["feature_intent_id", "status"], name: "index_project_delegation_checkpoints_on_intent_and_status"
  end

  create_table "project_delegation_intent_settlements", comment: "Append-only human settlement bound to exact design and acceptance revisions.", force: :cascade do |t|
    t.string "acceptance_revision", null: false
    t.jsonb "answers", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "design_revision", null: false
    t.string "disposition", null: false
    t.bigint "intent_checkpoint_id", null: false
    t.datetime "settled_at", null: false
    t.bigint "settled_by_id", null: false
    t.datetime "updated_at", null: false
    t.index ["intent_checkpoint_id", "created_at"], name: "idx_pd_intent_settlements_checkpoint_created"
    t.index ["settled_by_id"], name: "index_project_delegation_intent_settlements_on_settled_by_id"
  end

  create_table "project_delegation_postures", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "enabled_action_classes", default: [], null: false
    t.string "level", default: "conservative", null: false
    t.string "policy_signature", null: false
    t.bigint "project_id", null: false
    t.integer "revision", default: 1, null: false
    t.bigint "selected_by_id"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_project_delegation_postures_on_account_id"
    t.index ["project_id"], name: "index_project_delegation_postures_on_project_id", unique: true
    t.index ["selected_by_id"], name: "index_project_delegation_postures_on_selected_by_id"
    t.check_constraint "level::text = ANY (ARRAY['conservative'::character varying::text, 'bounded_delivery'::character varying::text])", name: "chk_project_delegation_postures_level"
  end

  create_table "project_mcp_servers", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "mcp_server_definition_id", null: false
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.index ["mcp_server_definition_id"], name: "index_project_mcp_servers_on_mcp_server_definition_id"
    t.index ["project_id", "mcp_server_definition_id"], name: "idx_project_mcp_servers_unique", unique: true
  end

  create_table "project_memberships", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.jsonb "log_data"
    t.bigint "project_id", null: false
    t.integer "role", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["project_id", "role"], name: "index_project_memberships_on_project_id_and_role"
    t.index ["user_id", "project_id"], name: "index_project_memberships_on_user_id_and_project_id", unique: true
  end

  create_table "project_publication_tokens", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "expires_at"
    t.string "name", null: false
    t.bigint "project_id", null: false
    t.string "public_id", null: false, comment: "Non-secret identifier safe to show in audit history"
    t.string "repository_full_name", null: false, comment: "Repository authority snapshot at issuance"
    t.datetime "revoked_at"
    t.string "scopes", default: [], null: false, array: true
    t.string "token_digest", null: false, comment: "SHA-256 digest of the show-once bearer secret"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_project_publication_tokens_on_account_id"
    t.index ["created_by_id"], name: "index_project_publication_tokens_on_created_by_id"
    t.index ["project_id", "revoked_at"], name: "index_project_publication_tokens_on_project_id_and_revoked_at"
    t.index ["public_id"], name: "index_project_publication_tokens_on_public_id", unique: true
    t.index ["token_digest"], name: "index_project_publication_tokens_on_token_digest", unique: true
  end

  create_table "project_service_containers", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "project_id", null: false
    t.bigint "service_container_id", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id", "service_container_id"], name: "idx_project_service_containers_unique", unique: true
    t.index ["service_container_id"], name: "index_project_service_containers_on_service_container_id"
  end

  create_table "project_versions", force: :cascade do |t|
    t.string "branch", default: "main", null: false
    t.string "commit_sha", limit: 40, null: false
    t.datetime "committed_at"
    t.datetime "created_at", null: false
    t.jsonb "metadata", default: {}
    t.string "parent_sha", limit: 40
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id", "commit_sha"], name: "index_project_versions_on_project_id_and_commit_sha", unique: true
    t.index ["project_id", "committed_at"], name: "index_project_versions_on_project_id_and_committed_at", order: { committed_at: :desc }
  end

  create_table "projects", force: :cascade do |t|
    t.integer "acceptance_audit_max_attempts", comment: "Optional total acceptance-audit attempt limit per issue and closeout-evidence revision; nil uses the default of five."
    t.bigint "account_id", null: false
    t.boolean "active", default: true, null: false
    t.boolean "agent_run_lifecycle_sync_enabled", default: true, null: false, comment: "Whether agent-run-driven lifecycle writes push to the mapped provider, independent of the general lifecycle-mapping sync."
    t.integer "agent_runs_count", default: 0, null: false, comment: "Counter cache for total agent runs"
    t.boolean "allow_bot_authored_pr_auto_merge", default: false, null: false, comment: "When true, PRs authored by the project's own GitHub App bot may auto-merge without explicit owner approval"
    t.jsonb "allowed_github_usernames", default: [], null: false
    t.string "apple_verification_mode", default: "off", null: false, comment: "Apple verification scheduling mode: off, on_demand, or automatic."
    t.boolean "auto_add_labels_enabled", default: true, null: false
    t.boolean "auto_enhance_enabled", default: false, null: false
    t.boolean "auto_fix_merge_conflicts", default: true, null: false
    t.string "auto_merge_mode", default: "off", null: false
    t.boolean "auto_pick_enabled", default: false, null: false
    t.jsonb "auto_pick_skip_labels", comment: "Optional project-level override for labels that make auto-pick skip an issue. Null means inherit user, tenant, or built-in defaults."
    t.string "auto_release_granularity", default: "off", null: false
    t.boolean "auto_scan_prs", default: true, null: false
    t.boolean "auto_scan_security", default: false, null: false
    t.string "automation_label_name", default: "paid-automation", null: false
    t.boolean "automation_on_label_enabled", default: true, null: false
    t.jsonb "automation_phase_settings", default: {}, null: false, comment: "RDR-077 phase defaults: { \"phases\" => { \"coding\" => true }, \"release\" => false, \"deployment\" => false }. Empty means derive from current capability columns."
    t.integer "code_scanning_interval_hours", default: 24, null: false
    t.datetime "code_scanning_permission_error_at", comment: "Timestamp of the most recent 403 (missing security_events/code_scanning_alerts:read permission) hit while scanning for code scanning alerts. Used to back off retrying a scan that will fail identically until a human fixes the token/App permission, without waiting the full code_scanning_interval_hours window. Cleared on the next successful scan."
    t.string "code_scanning_scan_error_kind", comment: "Current code-scanning coverage failure classification: not_configured, permission, rate_limited, or transient."
    t.string "code_scanning_scan_error_reason", comment: "Sanitized explanation of the current code-scanning coverage failure."
    t.integer "completed_agent_runs_count", default: 0, null: false, comment: "Counter cache for completed agent runs"
    t.boolean "confidence_delivery_enrollment_enabled", default: false, null: false, comment: "Permits newly created features to snapshot the selected confidence-driven policy; does not release work."
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "creation_origin", default: "connected", null: false, comment: "How the project came to be: connected (existing repo) or blank (repo created by Paid)."
    t.string "data_classification", default: "internal", null: false, comment: "Sensitivity level for project data shared with model providers."
    t.string "default_branch", default: "main", null: false
    t.datetime "dependabot_fetch_error_at", comment: "Timestamp of the most recent transient Dependabot fetch failure. Used to back off retries without blocking code-scanning coverage."
    t.datetime "dependabot_permission_error_at", comment: "Timestamp of the most recent Dependabot permissions error. Used to back off identical failures until credentials or repository settings change."
    t.string "enhance_issue_enhanced_label_name", default: "paid-enhanced", null: false
    t.string "enhance_issue_needs_input_label_name", default: "paid-needs-input", null: false
    t.jsonb "feature_activation_labels", comment: "Optional project-level override for per-item activation labels. Null means inherit user, tenant, or built-in defaults."
    t.jsonb "fitness_settings", default: {}, null: false
    t.string "generated_label_name", default: "paid-generated", null: false
    t.bigint "git_push_fallback_token_id", comment: "Optional PAT (selected in project settings) used as the git push credential when git_push_pat_fallback_enabled is set and the GitHub App installation token is rejected for a missing permission (e.g. a push under .github/workflows/). The App stays the default for all other operations."
    t.boolean "git_push_pat_fallback_enabled", default: false, null: false, comment: "When true, an app-backed project retries a git push with its git_push_fallback_token PAT if the GitHub App installation token is rejected for a missing permission (e.g. a push touching .github/workflows/). Opt-in; the App remains the default credential for every other operation."
    t.bigint "github_id", null: false
    t.bigint "github_installation_id", comment: "GitHub App installation for repo auth; mutually exclusive with github_token_id"
    t.bigint "github_token_id"
    t.boolean "inherit_priority_labels", default: true, null: false
    t.integer "intent_threshold", default: 80, null: false, comment: "Minimum intent certainty (0-100) for each mapped facet prerequisite."
    t.jsonb "interop_settings", default: {}, null: false, comment: "Project-level coexistence settings for gradual adoption, imports, connectors, and external execution sources."
    t.boolean "knowledge_evolution_enabled", default: false, null: false
    t.string "knowledge_status", limit: 50, default: "pending", null: false
    t.string "label_integration_mode", default: "read_only", null: false, comment: "Whether Paid writes GitHub labels: read_write, read_only, or ignored."
    t.jsonb "label_mappings", default: {}, null: false
    t.jsonb "language_profile", default: {}, null: false, comment: "Persisted repo-derived language/framework profile. Drives polyglot test/lint command routing (e.g. { \"languages\": [...], \"test_languages\": [...] }). Populated by detection (#3207) and optional .paid.yml manifest."
    t.datetime "last_agent_run_at"
    t.datetime "last_code_scanning_scan_at"
    t.datetime "last_code_scanning_scan_attempted_at", comment: "Timestamp of the most recent request to fetch code-scanning alerts. This is distinct from the last complete successful snapshot."
    t.datetime "last_dependabot_scan_at", comment: "Timestamp of the most recent successful Dependabot alert scan. Uses code_scanning_interval_hours to limit polling."
    t.datetime "last_github_activity_at"
    t.datetime "last_issue_reconciliation_at", comment: "Timestamp of the last issue state reconciliation against GitHub"
    t.datetime "last_issue_sync_at"
    t.datetime "last_polled_at"
    t.jsonb "lid_detection", default: {}, null: false, comment: "Repository-derived LID detection metadata such as version, sources, warnings, and detection time."
    t.string "lid_mode", comment: "Effective Linked-Intent Development mode detected from the repository or forced in settings."
    t.boolean "lid_mode_overridden", default: false, null: false, comment: "True when the project owner has manually forced lid_mode from settings. Repo-driven detection during import/sync leaves lid_mode untouched while this is true, until an explicit re-detect is requested."
    t.jsonb "log_data"
    t.integer "max_draft_review_rounds", default: 10, null: false
    t.integer "max_enhance_issue_reevaluation_rounds", default: 3, null: false
    t.integer "max_execution_seconds", default: 7200, null: false
    t.integer "max_issue_runner_failures", comment: "Per-project override for the per-issue per-provider retry cap. When nil, the account-level agent setting (default 10) applies. After a provider fails this many times for a single issue it is excluded from scheduling for that issue."
    t.integer "max_pr_auto_continue_tokens", default: 50000000, null: false, comment: "Maximum recorded tokens automatic PR automation may spend on one pull request before escalation pauses follow-ups."
    t.integer "max_pr_followup_runs", default: 8, null: false
    t.integer "max_tokens_per_run"
    t.string "merge_method", default: "squash", null: false
    t.jsonb "model_preferences", default: {}, null: false
    t.string "name", null: false
    t.string "new_feature_delivery_policy", default: "approval_gated", null: false, comment: "Selected delivery policy for newly enrolled features; existing feature snapshots are unaffected."
    t.datetime "next_code_scanning_scan_at", comment: "Earliest time a failed code-scanning fetch may be retried."
    t.string "operating_mode", default: "standard", null: false, comment: "Feature operating mode (RDR-066): standard | human_led_feature_factory"
    t.string "owner", null: false
    t.string "owner_reviewer_login"
    t.boolean "paused", default: false, null: false, comment: "When true, queued automatic agent runs for this project will not be started. Manual runs are unaffected."
    t.integer "plan_review_timeout_hours", default: 24, null: false, comment: "Maximum hours to wait for plan review approval before auto-approving."
    t.integer "poll_interval_seconds", default: 60, null: false
    t.jsonb "pr_action_labels", default: [], null: false
    t.integer "pr_approval_escalation_hours", default: 24, null: false, comment: "Hours a ready PR may sit green and blocked only on owner approval before escalating; 0 disables the awaiting_approval escalation."
    t.datetime "pr_escalation_limits_suspended_until", comment: "Exclusive deadline for suspending automatic PR follow-up and cumulative token limits."
    t.string "pr_target", default: "own_repo", null: false, comment: "PR target for the project: own_repo (default) or upstream."
    t.string "preferred_docker_host_identifier", comment: "Optional project-level Docker host preference overriding the account default for manual placement."
    t.string "primary_language", comment: "Primary language of the repository as reported by GitHub (e.g. Ruby, Elixir, Swift). Used to detect and badge the project type."
    t.jsonb "priority_labels", default: {"P1" => "P1", "P2" => "P2", "P3" => "P3"}, null: false
    t.jsonb "quality_gate_settings", default: {}, null: false
    t.jsonb "quality_pause_metadata", default: {}, null: false
    t.datetime "quality_paused_at"
    t.boolean "question_exploration_enabled", default: false, null: false, comment: "RDR-069 rollout gate for question-centered exploration conversations; initially disabled for every project."
    t.boolean "quiet_mode", default: false, null: false, comment: "When true, Paid suppresses all issue/PR comment posting for this project (PR description writes are unaffected)."
    t.datetime "readiness_evaluated_at", comment: "When the current project-readiness snapshot was evaluated against a checkout."
    t.jsonb "readiness_gaps", default: [], null: false, comment: "Latest deterministic project-readiness gaps used by the operator Inbox."
    t.string "repo", null: false
    t.jsonb "repo_profile", default: {}, null: false, comment: "Persisted repo-derived language/framework profile used by prompts, hooks, and preview/runtime consumers."
    t.boolean "retry_failed_manual_runs", default: true, null: false, comment: "When true, a failed manual agent run with no issue/PR attachment and no observable work is automatically re-queued with backoff, up to AgentRun::MAX_MANUAL_RETRY_ATTEMPTS."
    t.jsonb "review_settings", default: {}, null: false
    t.string "scheduler_pause_reason"
    t.datetime "scheduler_paused_at"
    t.jsonb "screenshot_settings", default: {}, null: false, comment: "Project-level defaults and overrides for repository screenshot capture config"
    t.jsonb "screenshot_status", default: {}, null: false, comment: "Latest screenshot capture status shown in project settings."
    t.jsonb "security_alert_types", default: ["dependabot", "code_scanning"], null: false
    t.string "setup_status", comment: "Blank-project bootstrap state: pending, in_progress, or completed. Null when setup is not required."
    t.integer "source_closure_automatic_max_attempts", comment: "Optional automatic source-closure recovery claim limit per run; nil defaults to five."
    t.integer "source_closure_operator_max_attempts", comment: "Optional operator source-closure recovery claim limit per run; nil defaults to five."
    t.string "tdd_mode", default: "off", null: false, comment: "Project-level TDD mode from RDR-056: off | non_strict | strict"
    t.integer "technical_threshold", default: 80, null: false, comment: "Minimum technical confidence (0-100) for each mapped facet prerequisite."
    t.integer "token_budget_max_input_tokens", comment: "Per-run input token budget; runs exceeding it without output are terminated early (nil = defer to provider/global default)"
    t.integer "token_limit_warning_threshold", default: 80, null: false
    t.bigint "total_cost_cents", default: 0, null: false
    t.bigint "total_tokens_used", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "upstream_full_name", comment: "owner/repo of the upstream repository where PRs are opened when pr_target=upstream."
    t.text "webhook_secret"
    t.index "account_id, lower((owner)::text), lower((name)::text)", name: "index_projects_on_account_id_and_lower_owner_name"
    t.index ["account_id", "active"], name: "index_projects_on_account_id_and_active"
    t.index ["account_id", "github_id"], name: "index_projects_on_account_id_and_github_id", unique: true
    t.index ["account_id", "last_agent_run_at"], name: "index_projects_on_account_id_and_last_agent_run_at"
    t.index ["account_id", "last_github_activity_at"], name: "index_projects_on_account_id_and_last_github_activity_at"
    t.index ["created_by_id"], name: "index_projects_on_created_by_id"
    t.index ["git_push_fallback_token_id"], name: "index_projects_on_git_push_fallback_token_id"
    t.index ["github_installation_id"], name: "index_projects_on_github_installation_id"
    t.index ["github_token_id"], name: "index_projects_on_github_token_id"
    t.index ["id", "account_id"], name: "idx_projects_execution_owner_identity", unique: true
    t.index ["lid_mode"], name: "index_projects_on_lid_mode"
    t.index ["owner", "repo"], name: "index_projects_on_owner_and_repo"
    t.index ["quality_paused_at"], name: "index_projects_on_quality_paused_at", where: "(quality_paused_at IS NOT NULL)"
    t.index ["scheduler_paused_at"], name: "index_projects_on_scheduler_paused_at", where: "(scheduler_paused_at IS NOT NULL)"
    t.index ["setup_status"], name: "index_projects_on_setup_status", where: "(setup_status IS NOT NULL)"
    t.check_constraint "apple_verification_mode::text = ANY (ARRAY['off'::character varying::text, 'on_demand'::character varying::text, 'automatic'::character varying::text])", name: "chk_projects_apple_verification_mode"
    t.check_constraint "github_token_id IS NOT NULL AND github_installation_id IS NULL OR github_token_id IS NULL AND github_installation_id IS NOT NULL", name: "chk_projects_exactly_one_github_credential"
    t.check_constraint "intent_threshold >= 0 AND intent_threshold <= 100", name: "projects_intent_threshold_bounds"
    t.check_constraint "technical_threshold >= 0 AND technical_threshold <= 100", name: "projects_technical_threshold_bounds"
  end

  create_table "prompt_versions", force: :cascade do |t|
    t.decimal "avg_iterations", precision: 4, scale: 2
    t.decimal "avg_quality_score", precision: 4, scale: 2
    t.text "change_notes"
    t.datetime "created_at", null: false
    t.string "created_by", limit: 50
    t.bigint "created_by_user_id"
    t.string "idempotency_key"
    t.bigint "parent_version_id"
    t.bigint "prompt_id", null: false
    t.datetime "retired_at"
    t.text "review_notes"
    t.string "review_status", limit: 20
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_user_id"
    t.text "system_prompt"
    t.text "template", null: false
    t.integer "usage_count", default: 0, null: false
    t.jsonb "variables", default: [], null: false
    t.integer "version", null: false
    t.index ["created_by_user_id"], name: "index_prompt_versions_on_created_by_user_id"
    t.index ["parent_version_id"], name: "index_prompt_versions_on_parent_version_id"
    t.index ["prompt_id", "idempotency_key"], name: "index_prompt_versions_on_prompt_and_idempotency_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["prompt_id", "review_status"], name: "index_prompt_versions_on_prompt_and_review_status", where: "(review_status IS NOT NULL)"
    t.index ["prompt_id", "version"], name: "index_prompt_versions_on_prompt_id_and_version", unique: true
    t.index ["retired_at"], name: "index_prompt_versions_on_retired_at"
    t.index ["reviewed_by_user_id"], name: "index_prompt_versions_on_reviewed_by_user_id"
  end

  create_table "prompts", force: :cascade do |t|
    t.bigint "account_id"
    t.boolean "active", default: true, null: false
    t.string "category", limit: 50, null: false
    t.datetime "created_at", null: false
    t.bigint "current_version_id"
    t.text "description"
    t.jsonb "log_data"
    t.string "name", limit: 255, null: false
    t.bigint "project_id"
    t.boolean "requires_review", default: false, null: false
    t.string "slug", limit: 100, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_prompts_on_account_id"
    t.index ["active"], name: "index_prompts_on_active"
    t.index ["category"], name: "index_prompts_on_category"
    t.index ["current_version_id"], name: "index_prompts_on_current_version_id"
    t.index ["project_id"], name: "index_prompts_on_project_id"
    t.index ["slug", "account_id"], name: "index_prompts_on_slug_account", unique: true, where: "((account_id IS NOT NULL) AND (project_id IS NULL))"
    t.index ["slug", "project_id"], name: "index_prompts_on_slug_project", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["slug"], name: "index_prompts_on_slug_global", unique: true, where: "((account_id IS NULL) AND (project_id IS NULL))"
    t.check_constraint "project_id IS NULL OR account_id IS NOT NULL", name: "chk_prompts_scope_consistency"
  end

  create_table "provider_api_keys", force: :cascade do |t|
    t.text "api_key", null: false
    t.string "api_service_type", limit: 50, null: false
    t.datetime "created_at", null: false
    t.jsonb "log_data"
    t.string "name", limit: 100, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["user_id", "api_service_type"], name: "index_provider_api_keys_on_user_id_and_api_service_type"
    t.index ["user_id", "name"], name: "index_provider_api_keys_on_user_id_and_name", unique: true
  end

  create_table "provider_identity_mappings", comment: "Explicit Paid-to-provider (Linear, GitHub) identity mapping used for trust admission and comment authorship.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "external_id", null: false
    t.string "external_name"
    t.string "provider", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["account_id", "provider", "external_id"], name: "index_provider_identity_mappings_on_provider_identity", unique: true
    t.index ["account_id", "user_id", "provider"], name: "index_provider_identity_mappings_on_user_and_provider", unique: true
    t.index ["created_by_id"], name: "index_provider_identity_mappings_on_created_by_id"
    t.index ["user_id"], name: "index_provider_identity_mappings_on_user_id"
  end

  create_table "provisioning_intents", comment: "Execution-resource provisioning-intent ledger rows recording runner intent before provider create calls so orphaned resources remain reconcileable (RDR-060).", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Owning account (ownership tag 'account')."
    t.bigint "agent_run_id", comment: "Agent run the resource was provisioned for (ownership tag 'run')."
    t.integer "attempt", default: 0, null: false, comment: "Provision attempt ordinal for this run/resource kind (ownership tag 'attempt')."
    t.datetime "created_at", null: false
    t.string "environment", limit: 100, null: false, comment: "Paid deployment environment the resource belongs to (ownership tag 'environment')."
    t.jsonb "metadata", default: {}, null: false, comment: "Additional structured context (degradation reasons, reconciliation notes)."
    t.jsonb "ownership_tags", default: {}, null: false, comment: "Stable Paid ownership tag map (paid.* labels) applied to the live resource for reconciliation."
    t.bigint "project_id", comment: "Owning project (ownership tag 'project')."
    t.string "provider_resource_host", limit: 200, comment: "Backend host owning the provider resource (e.g. container_host)."
    t.string "provider_resource_id", limit: 200, comment: "Provider resource identifier captured once the create call succeeds (e.g. Docker container id)."
    t.datetime "reconciled_at", comment: "When a reconciliation process resolved this ledger row (e.g. reclaimed an orphan)."
    t.string "request_id", limit: 200, comment: "Caller idempotency key, unique per agent run and runner type when present."
    t.string "resource_kind", limit: 100, null: false, comment: "Kind of execution resource the runner intends to create (e.g. 'container', 'workspace_volume')."
    t.jsonb "runner_handle", comment: "Serialized ExecutionRunners::RunnerHandle linked once the runner builds the handle."
    t.string "runner_type", limit: 50, null: false, comment: "Runner type that recorded the intent (matches RunnerHandle#runner_type, e.g. 'local_docker')."
    t.string "status", limit: 50, default: "pending", null: false, comment: "Ledger lifecycle state: pending | created | linked | failed."
    t.boolean "tagging_supported", default: true, null: false, comment: "Whether the runner/provider could apply ownership tags; false records an explicit degradation."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_provisioning_intents_on_account_id"
    t.index ["agent_run_id", "resource_kind", "attempt"], name: "index_provisioning_intents_on_run_kind_attempt", unique: true
    t.index ["agent_run_id", "runner_type", "request_id"], name: "index_provisioning_intents_on_run_runner_request", unique: true, where: "(request_id IS NOT NULL)"
    t.index ["project_id"], name: "index_provisioning_intents_on_project_id"
    t.index ["provider_resource_id"], name: "index_provisioning_intents_on_provider_resource_id", where: "(provider_resource_id IS NOT NULL)"
    t.index ["status", "created_at"], name: "index_provisioning_intents_on_status_and_created_at"
  end

  create_table "pull_request_implementation_links", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "evidence", null: false
    t.bigint "issue_id", null: false
    t.bigint "pull_request_id", null: false
    t.datetime "updated_at", null: false
    t.index ["issue_id"], name: "index_pull_request_implementation_links_on_issue_id"
    t.index ["pull_request_id", "issue_id"], name: "index_pr_implementation_links_on_pr_and_issue", unique: true
  end

  create_table "quality_gate_events", comment: "Records each threshold breach and recovery observed by the quality gate system.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "event_type", limit: 20, null: false, comment: "Quality gate transition being recorded: trigger or recovery."
    t.jsonb "metadata", default: {}, null: false, comment: "Structured context about the gate evaluation and follow-up actions."
    t.bigint "project_id", null: false
    t.bigint "quality_metric_id", null: false
    t.bigint "quality_threshold_id", null: false
    t.decimal "score_value", precision: 5, scale: 4, null: false, comment: "Observed metric value that triggered the event."
    t.decimal "threshold_value", precision: 5, scale: 4, null: false, comment: "Specific threshold value that was breached or recovered."
    t.datetime "updated_at", null: false
    t.index ["project_id", "event_type", "created_at"], name: "idx_quality_gate_events_project_type_time"
    t.index ["quality_metric_id"], name: "index_quality_gate_events_on_quality_metric_id"
    t.index ["quality_threshold_id"], name: "index_quality_gate_events_on_quality_threshold_id"
  end

  create_table "quality_metrics", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.decimal "composite_score", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.string "feedback_source", limit: 50
    t.jsonb "metadata", default: {}, null: false
    t.string "metric_type", limit: 20, null: false
    t.decimal "mutation_kill_rate", precision: 5, scale: 4, comment: "Mutant kill rate for the agent run when mutation testing executed; nil means mutant did not run or produced no score."
    t.bigint "prompt_version_id"
    t.jsonb "scores", default: {}, null: false
    t.string "source", default: "agent_run", null: false, comment: "Origin of the metric row so scheduled mutation sweeps stay distinct from per-agent-run quality metrics."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "metric_type"], name: "index_quality_metrics_on_agent_run_and_type", unique: true
    t.index ["composite_score"], name: "index_quality_metrics_on_composite_score"
    t.index ["created_at"], name: "index_quality_metrics_on_created_at"
    t.index ["metric_type"], name: "index_quality_metrics_on_metric_type"
    t.index ["prompt_version_id", "created_at"], name: "idx_quality_metrics_prompt_recent_composite", order: { created_at: :desc }, where: "(composite_score IS NOT NULL)"
    t.index ["prompt_version_id", "created_at"], name: "index_quality_metrics_on_prompt_version_and_created_at"
    t.index ["source"], name: "index_quality_metrics_on_source"
  end

  create_table "quality_pause_events", comment: "Audit trail for project-level automatic pauses and resumptions caused by quality gate outcomes.", force: :cascade do |t|
    t.bigint "agent_run_id"
    t.decimal "composite_score", precision: 5, scale: 4, comment: "Composite quality score observed when the pause or resume decision was made."
    t.datetime "created_at", null: false
    t.string "event_type", limit: 20, null: false, comment: "Pause lifecycle event: paused when automation is halted or resumed when it is re-enabled."
    t.jsonb "metadata", default: {}, null: false, comment: "Structured context for the pause decision, including contributing signals."
    t.bigint "project_id", null: false
    t.decimal "threshold", precision: 5, scale: 4, comment: "Composite score threshold that justified the pause or resume event."
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_quality_pause_events_on_agent_run_id"
    t.index ["project_id", "created_at"], name: "index_quality_pause_events_on_project_id_and_created_at"
  end

  create_table "quality_recovery_actions", comment: "Tracks remediation steps proposed or executed after a quality gate pause so recovery effectiveness can be measured.", force: :cascade do |t|
    t.string "action_type", limit: 50, null: false, comment: "Recovery strategy being attempted, such as prompt_rollback, model_change, or final_pause."
    t.bigint "agent_run_id"
    t.datetime "created_at", null: false
    t.jsonb "diagnosis", default: {}, null: false, comment: "Structured diagnosis explaining why this recovery action was selected."
    t.datetime "evaluated_at", comment: "When the impact of the recovery action was evaluated."
    t.datetime "executed_at", comment: "When execution of the recovery action began or completed."
    t.jsonb "parameters", default: {}, null: false, comment: "Inputs required to execute the recovery action."
    t.bigint "project_id", null: false
    t.bigint "prompt_version_id"
    t.decimal "quality_after", precision: 5, scale: 4, comment: "Quality score measured after the recovery action was evaluated."
    t.decimal "quality_before", precision: 5, scale: 4, comment: "Quality score before the recovery action was executed."
    t.jsonb "result", default: {}, null: false, comment: "Structured output and evaluation details produced by the recovery action."
    t.string "status", limit: 50, default: "pending", null: false, comment: "Execution state for the recovery action: pending, executing, executed, evaluated, or failed."
    t.datetime "updated_at", null: false
    t.index ["action_type"], name: "index_quality_recovery_actions_on_action_type"
    t.index ["agent_run_id"], name: "index_quality_recovery_actions_on_agent_run_id"
    t.index ["project_id", "created_at"], name: "index_quality_recovery_actions_on_project_id_and_created_at"
    t.index ["prompt_version_id"], name: "index_quality_recovery_actions_on_prompt_version_id"
    t.index ["status"], name: "index_quality_recovery_actions_on_status"
  end

  create_table "quality_thresholds", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false
    t.string "goal_type", limit: 50, null: false
    t.jsonb "log_data"
    t.decimal "max_value", precision: 5, scale: 4, comment: "Upper bound whose breach triggers the gate for metrics where too high is bad."
    t.string "metric_type", limit: 50, null: false
    t.decimal "min_value", precision: 5, scale: 4
    t.bigint "project_id"
    t.string "severity", limit: 20, default: "warning", null: false, comment: "Severity assigned when the threshold is breached: info, warning, or critical."
    t.datetime "updated_at", null: false
    t.index ["account_id", "metric_type", "goal_type"], name: "index_quality_thresholds_on_account_defaults", unique: true, where: "(project_id IS NULL)"
    t.index ["account_id"], name: "index_quality_thresholds_on_account_id"
    t.index ["project_id", "metric_type", "goal_type"], name: "index_quality_thresholds_on_project_overrides", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["project_id"], name: "index_quality_thresholds_on_project_id"
  end

  create_table "remediation_decisions", comment: "Audits self-heal diagnoses and proposed remediation actions for recurring agent-run failure fingerprints.", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Owning account for tenant isolation and auditing."
    t.string "action_target_id", comment: "Opaque target identifier for the proposed action."
    t.jsonb "action_target_metadata", default: {}, null: false, comment: "Extra target details such as a runner field name."
    t.string "action_target_type", null: false, comment: "Normalized target category such as account, project, runner, or runner_field."
    t.datetime "applied_at", comment: "When the remediation action was applied."
    t.bigint "applied_by_id", comment: "User who approved or applied the action when it was manual."
    t.decimal "confidence", precision: 4, scale: 3, default: "0.0", null: false, comment: "Model confidence score from 0.0 to 1.0 for the proposed action."
    t.datetime "created_at", null: false
    t.integer "diagnosis_attempt_count_on_day", default: 1, null: false, comment: "How many diagnosis attempts for this fingerprint consumed budget on diagnosis_attempted_on."
    t.date "diagnosis_attempted_on", comment: "UTC day when this fingerprint last consumed diagnosis budget."
    t.text "dismissal_reason", comment: "Operator rationale retained when a recurring proposal is dismissed."
    t.datetime "dismissed_at", comment: "When the operator dismissed this proposal."
    t.jsonb "evidence_pointers", default: [], null: false, comment: "Pointers into the sanitized evidence bundle that support the diagnosis."
    t.string "fingerprint", null: false, comment: "Stable pattern fingerprint used to dedupe recurring diagnoses."
    t.datetime "last_diagnosis_attempt_at", comment: "Timestamp of the most recent diagnosis attempt recorded for this audit row."
    t.string "obstacle_kind", default: "unknown", null: false, comment: "Semantic classification: infrastructure_configuration, implementation, or unknown."
    t.integer "occurrence_count", default: 1, null: false, comment: "How many detections collapsed into this deduped decision row."
    t.string "outcome", comment: "Evaluation result for the remediation: improved, unchanged, or regressed."
    t.integer "post_remediation_exposure_count", comment: "Comparable run exposure after an accepted correction."
    t.integer "post_remediation_failure_count", comment: "Observed failure count for the fingerprint after remediation evaluation."
    t.integer "pre_remediation_exposure_count", comment: "Comparable run exposure in the detector window before a correction."
    t.integer "pre_remediation_failure_count", comment: "Observed failure count for the fingerprint before remediation was proposed."
    t.jsonb "proposal_context", default: {}, null: false, comment: "Bounded affected scope, evidence snapshot, validation plan, and uncertainty."
    t.string "proposed_action", null: false, comment: "Frozen action enum proposed by the diagnosis pipeline."
    t.jsonb "revert_data", default: {}, null: false, comment: "Structured data needed to reverse an applied remediation unambiguously."
    t.text "root_cause", null: false, comment: "Human-readable diagnosis summary shown in notifications and audits."
    t.string "status", default: "proposed", null: false, comment: "Lifecycle state: proposed, approved, applied, skipped, failed, or reverted."
    t.datetime "updated_at", null: false
    t.index ["account_id", "diagnosis_attempted_on"], name: "idx_remediation_decisions_budget_lookup"
    t.index ["account_id", "fingerprint", "created_at"], name: "idx_remediation_decisions_dedup_lookup"
    t.index ["account_id", "status", "created_at"], name: "idx_remediation_decisions_account_status_created"
    t.index ["applied_by_id"], name: "index_remediation_decisions_on_applied_by_id"
    t.index ["proposed_action"], name: "index_remediation_decisions_on_proposed_action"
  end

  create_table "review_dependency_builds", comment: "Single-attempt isolated review dependency image preparation receipts.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_image_id"
    t.string "base_image", null: false
    t.datetime "completed_at"
    t.string "container_host", null: false
    t.string "container_id"
    t.datetime "created_at", null: false
    t.string "dependency_key", null: false
    t.jsonb "manifest", default: {}, null: false
    t.bigint "project_id", null: false
    t.jsonb "receipt", default: {}, null: false
    t.string "source_revision", null: false
    t.datetime "started_at"
    t.string "status", default: "queued", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["account_id"], name: "index_review_dependency_builds_on_account_id"
    t.index ["agent_image_id"], name: "index_review_dependency_builds_on_agent_image_id"
    t.index ["id", "project_id", "account_id"], name: "idx_review_dependency_builds_execution_owner_identity", unique: true
    t.index ["project_id", "dependency_key"], name: "idx_review_dependency_build_identity", unique: true
    t.index ["user_id"], name: "index_review_dependency_builds_on_user_id"
  end

  create_table "roi_benchmarks", comment: "Customer-specific comparison baselines used in ROI dashboards and pilot reports.", force: :cascade do |t|
    t.integer "accepted_pr_count", default: 0, null: false, comment: "Accepted pull requests included in this benchmark window."
    t.decimal "average_cycle_time_hours", precision: 10, scale: 2, comment: "Average elapsed hours from issue intake to accepted pull request."
    t.string "benchmark_type", limit: 50, null: false, comment: "Supported comparison class: human_only or commercial_agent."
    t.integer "cost_per_accepted_pr_cents", comment: "Blended cost for each accepted pull request in cents."
    t.datetime "created_at", null: false
    t.decimal "defect_escape_rate", precision: 5, scale: 2, comment: "Share of accepted pull requests followed by post-acceptance fix work, stored as a percentage."
    t.datetime "ends_at", comment: "Inclusive end of the benchmark measurement window."
    t.decimal "merge_rate", precision: 5, scale: 2, comment: "Accepted pull requests divided by created pull requests, stored as a percentage."
    t.string "name", limit: 255, null: false, comment: "Human-readable benchmark label such as Human-only Baseline or Cursor Pilot."
    t.text "notes", comment: "Free-form implementation notes captured for stakeholder review."
    t.bigint "project_id", null: false, comment: "Owning project for tenant isolation and benchmark segmentation."
    t.decimal "rework_rate", precision: 5, scale: 2, comment: "Share of accepted pull requests requiring follow-up work, stored as a percentage."
    t.datetime "starts_at", comment: "Inclusive start of the benchmark measurement window."
    t.string "tool_name", limit: 100, comment: "Specific vendor or tool name when benchmark_type is commercial_agent."
    t.datetime "updated_at", null: false
    t.index ["project_id", "benchmark_type", "ends_at"], name: "idx_roi_benchmarks_project_type_ends_at"
    t.index ["project_id", "name"], name: "idx_roi_benchmarks_project_name"
  end

  create_table "runner_auth_attempts", comment: "Structured telemetry for runner subscription-auth attempts, used to compare managed RunnerCredential auth with legacy host-mounted local auth before remote cutover (RDR-041 / #2960).", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Owning account; denormalized for account-scoped analytics and reporting."
    t.bigint "agent_run_id", comment: "Agent run that triggered this attempt, when the attempt is bound to a run."
    t.string "attempt_stage", limit: 32, null: false, comment: "Lifecycle stage of the attempt: materialization, refresh, lease, harvest, eligibility."
    t.datetime "attempted_at", null: false, comment: "When the attempt occurred; mirrors created_at but is set explicitly so background recorders can write back-dated rows when telemetry is flushed after the real attempt."
    t.string "auth_source", limit: 32, null: false, comment: "Resolved auth source: managed, host_forwarded, api_key_proxy, none."
    t.boolean "backend_remote", comment: "Whether the resolved backend was remote at attempt time."
    t.boolean "backend_supports_host_paths", comment: "Whether the resolved backend supports host bind mounts at attempt time."
    t.string "container_host", limit: 64, comment: "Container backend identifier that the attempt was bound to."
    t.datetime "created_at", null: false
    t.integer "duration_ms", comment: "Wall-clock duration of the attempt in milliseconds, when measurable."
    t.string "failure_reason", limit: 64, comment: "UI-safe failure reason code (e.g. credential_expired, refresh_token_reused)."
    t.string "feature_flag_state", limit: 32, comment: "State of the managed_subscription_runner_auth flag: enabled, disabled, unregistered."
    t.string "lease_state", limit: 32, comment: "Lease outcome: none, acquired, waited, timeout, not_applicable."
    t.string "materialization_mode", limit: 32, comment: "Materializer mode: env, native_file, broker, host_mount, unsupported."
    t.jsonb "metadata", default: {}, null: false, comment: "Non-secret contextual fields such as feature-flag rollout and materializer rotation risk."
    t.bigint "project_id", null: false, comment: "Owning project; mirrors the agent_run linkage for tenant-isolated reporting."
    t.string "refresh_state", limit: 32, comment: "Refresh outcome: not_needed, refreshed, refresh_failed, expired, not_applicable."
    t.string "result", limit: 32, null: false, comment: "Final attempt outcome: materialized, skipped, failed, harvested, harvest_failed, refreshed, refresh_failed, expired, lease_acquired, lease_timeout."
    t.integer "retry_count", default: 0, null: false, comment: "Number of retries performed before recording this attempt outcome."
    t.bigint "runner_credential_id", comment: "RunnerCredential record the attempt used, when the attempt is managed."
    t.string "runner_key", limit: 64, null: false, comment: "Provider key (claude, codex, gemini, copilot)."
    t.datetime "updated_at", null: false
    t.index ["account_id", "attempted_at"], name: "idx_runner_auth_attempts_account_attempted"
    t.index ["agent_run_id", "attempt_stage", "attempted_at"], name: "idx_runner_auth_attempts_run_stage_attempted"
    t.index ["attempt_stage", "result", "attempted_at"], name: "idx_runner_auth_attempts_stage_result_attempted"
    t.index ["project_id", "attempted_at"], name: "idx_runner_auth_attempts_project_attempted"
    t.index ["result", "attempted_at"], name: "idx_runner_auth_attempts_result_attempted"
    t.index ["runner_credential_id"], name: "index_runner_auth_attempts_on_runner_credential_id"
    t.index ["runner_key", "auth_source", "container_host", "attempted_at"], name: "idx_runner_auth_attempts_provider_source_host_attempted"
  end

  create_table "runner_auth_materializations", comment: "Trusted per-container provenance for managed rotating runner credential materialization.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id", null: false
    t.string "auth_source", limit: 32, null: false
    t.string "container_id", limit: 128, null: false
    t.datetime "created_at", null: false
    t.datetime "credential_updated_at"
    t.datetime "materialized_at", null: false
    t.bigint "project_id", null: false
    t.bigint "runner_credential_id"
    t.string "runner_key", limit: 64, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_runner_auth_materializations_on_account_id"
    t.index ["agent_run_id", "runner_key", "container_id"], name: "idx_runner_auth_materializations_run_runner_container", unique: true
    t.index ["project_id"], name: "index_runner_auth_materializations_on_project_id"
    t.index ["runner_credential_id"], name: "index_runner_auth_materializations_on_runner_credential_id"
  end

  create_table "runner_credentials", comment: "Account-scoped encrypted credentials for subscription runners (Claude Code, Codex, Gemini, Copilot)", force: :cascade do |t|
    t.bigint "account_id", null: false, comment: "Account that owns this credential"
    t.string "auth_kind", default: "oauth_token", null: false, comment: "Authentication mechanism (oauth_token, api_key, signing_token)"
    t.datetime "created_at", null: false
    t.bigint "created_by_id", comment: "User who created the credential"
    t.datetime "expires_at", comment: "Token expiry time; nil means no expiry"
    t.datetime "last_used_at", comment: "Last time this credential was injected into a container"
    t.jsonb "log_data"
    t.boolean "long_lived", default: false, null: false, comment: "When true, skips expiry tracking and refresh (e.g. claude setup-token)"
    t.jsonb "metadata", default: {}, null: false, comment: "Arbitrary provider-specific metadata"
    t.string "name", null: false, comment: "Human-readable label for this credential"
    t.datetime "revoked_at", comment: "Set when credential is revoked; nil means active"
    t.string "runner_key", null: false, comment: "Runner provider key (e.g. claude, codex, gemini, copilot)"
    t.text "token", null: false, comment: "Encrypted credential token"
    t.datetime "updated_at", null: false
    t.index ["account_id", "revoked_at"], name: "index_runner_credentials_on_account_id_and_revoked_at"
    t.index ["account_id", "runner_key", "name"], name: "idx_runner_credentials_on_account_runner_key_name", unique: true
    t.index ["created_by_id"], name: "index_runner_credentials_on_created_by_id"
  end

  create_table "runner_states", force: :cascade do |t|
    t.datetime "availability_changed_at", comment: "When the circuit-breaker state or rate-limit window last changed. Distinct from updated_at, which also bumps on routine quota-snapshot polling; used to detect genuine availability recovery."
    t.datetime "circuit_opened_at"
    t.string "circuit_state", limit: 20, default: "closed", null: false
    t.datetime "created_at", null: false
    t.integer "failure_count", default: 0, null: false
    t.integer "half_open_failure_count", default: 0, null: false, comment: "Consecutive failures observed while the circuit is half-open."
    t.integer "half_open_success_count", default: 0, null: false, comment: "Consecutive successes observed while the circuit is half-open."
    t.datetime "last_failure_at", comment: "Timestamp of the most recent runner failure used to decay stale circuit-breaker failures."
    t.jsonb "metadata", default: {}, null: false, comment: "Free-form metadata. Currently stores per-model rate-limit windows under the 'rate_limited_models' key so the openrouter_free runner can rotate past a rate-limited model without resetting the whole runner."
    t.datetime "rate_limited_until"
    t.string "runner_name", limit: 50, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["user_id", "runner_name"], name: "index_runner_states_on_user_id_and_runner_name", unique: true
  end

  create_table "runners", force: :cascade do |t|
    t.text "agent_co_author_trailer"
    t.string "auth_type", limit: 20, default: "subscription", null: false
    t.jsonb "complexity_thresholds", default: {"low_max" => 3, "mid_max" => 7}, null: false
    t.jsonb "config", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "discarded_at", comment: "Soft-delete timestamp so historical provider names remain available for filters and run history."
    t.boolean "enabled_for_agent_runs", default: true, null: false
    t.boolean "enabled_for_chat", default: true, null: false, comment: "Whether the runner is eligible to back interactive chat sessions."
    t.boolean "enabled_for_fallback", default: true, null: false
    t.string "fallback_role", limit: 30, default: "standard", null: false
    t.bigint "integration_credential_id"
    t.jsonb "log_data"
    t.integer "monthly_token_budget", comment: "Optional per-runner monthly token budget used to auto-balance API-key runner weights. Null means unlimited or unknown."
    t.string "name", limit: 100, default: "", null: false
    t.jsonb "no_progress_thresholds", default: {"min_input_tokens" => 100000, "max_output_tokens" => 100}, null: false, comment: "Per-runner thresholds for no-progress early termination. min_input_tokens: minimum input tokens consumed before checking; max_output_tokens: maximum output tokens that qualifies as no progress."
    t.bigint "provider_api_key_id"
    t.string "provider_key", limit: 50
    t.string "runner_key", limit: 50, null: false
    t.jsonb "tier_model_ids", comment: "Per-tier model mapping for configurable runners. Nil means no explicit mapping is stored."
    t.jsonb "tier_models", default: {}, null: false, comment: "Per-tier model map shared by Runner and Provider records on this table. Shape: {\"low\":{\"model_id\":\"model-id\",\"provider_id\":123}} keyed by LlmModel tiers."
    t.jsonb "time_restrictions", comment: "Per-runner time-window usage restrictions. Null means no restrictions. Shape: { mode: block|deprioritize, timezone: IANA zone, windows: [{ start_hour, end_hour }] }"
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.integer "weight", default: 1, null: false
    t.boolean "zero_data_retention", default: false, null: false, comment: "User-selected zero data retention requirement; enforcement provenance is derived from the active runner provider and runtime."
    t.index ["auth_type"], name: "index_runners_on_auth_type"
    t.index ["discarded_at"], name: "index_runners_on_discarded_at"
    t.index ["integration_credential_id"], name: "index_runners_on_integration_credential_id"
    t.index ["provider_api_key_id"], name: "index_runners_on_provider_api_key_id"
    t.index ["tier_model_ids"], name: "index_runners_on_tier_model_ids", using: :gin
    t.index ["user_id", "provider_key", "provider_api_key_id", "name"], name: "idx_providers_unique_api_key", unique: true, where: "(((auth_type)::text = 'api_key'::text) AND (discarded_at IS NULL))"
    t.index ["user_id", "provider_key"], name: "idx_providers_unique_subscription", unique: true, where: "(((auth_type)::text = 'subscription'::text) AND (discarded_at IS NULL))"
    t.index ["user_id", "runner_key", "provider_api_key_id", "name"], name: "idx_runners_unique_api_key", unique: true, where: "(((auth_type)::text = 'api_key'::text) AND (discarded_at IS NULL))"
    t.index ["user_id", "runner_key"], name: "idx_runners_unique_subscription", unique: true, where: "(((auth_type)::text = 'subscription'::text) AND (discarded_at IS NULL))"
    t.index ["user_id"], name: "index_runners_on_user_id"
    t.check_constraint "auth_type::text <> 'api_key'::text OR provider_api_key_id IS NOT NULL OR integration_credential_id IS NOT NULL OR discarded_at IS NOT NULL", name: "runners_api_key_requires_key"
    t.check_constraint "auth_type::text <> 'subscription'::text OR provider_api_key_id IS NULL AND integration_credential_id IS NULL AND fallback_role::text = 'standard'::text", name: "runners_subscription_invariants"
    t.check_constraint "weight >= 1", name: "runners_weight_positive"
  end

  create_table "scaling_experiment_assignments", comment: "Workflow-scoped assignments and result snapshots for scaling experiments.", force: :cascade do |t|
    t.integer "assigned_value", null: false, comment: "Experiment arm chosen for the workflow, such as the requested agent count cap."
    t.datetime "created_at", null: false
    t.jsonb "execution_plan", default: {}, null: false, comment: "Structured execution plan describing how the assigned arm should be applied safely."
    t.bigint "issue_id", comment: "Parent feature issue whose orchestration workflow was assigned."
    t.string "outcome_status", limit: 50, default: "assigned", null: false, comment: "Capture state for the assignment: assigned, recorded, or skipped."
    t.jsonb "outcome_summary", default: {}, null: false, comment: "Normalized snapshot of the resulting observation for downstream analysis services."
    t.bigint "project_id", null: false, comment: "Owning project copied onto the assignment to simplify isolation and queries."
    t.bigint "scaling_experiment_id", null: false, comment: "Parent scaling experiment for this assignment."
    t.bigint "scaling_observation_id", comment: "Captured observation recorded for this assigned workflow once execution completes."
    t.datetime "updated_at", null: false
    t.string "workflow_id", limit: 255, null: false, comment: "Temporal workflow ID used as the stable experiment sample identifier."
    t.index ["project_id", "created_at"], name: "idx_scaling_experiment_assignments_project_recent"
    t.index ["project_id", "outcome_status", "created_at"], name: "idx_scaling_experiment_assignments_project_status"
    t.index ["scaling_experiment_id", "workflow_id"], name: "idx_scaling_experiment_assignments_unique", unique: true
    t.index ["scaling_observation_id"], name: "idx_scaling_experiment_assignments_observation", where: "(scaling_observation_id IS NOT NULL)"
  end

  create_table "scaling_experiments", comment: "Controlled orchestration experiments for measuring how feature outcomes change as the agent count changes.", force: :cascade do |t|
    t.jsonb "cached_summary", default: {}, null: false, comment: "Persisted descriptive summary for later analysis services and polling UIs."
    t.jsonb "cohort_settings", default: {}, null: false, comment: "Scheduling and labeling rules for experiment cohorts, such as task buckets and label templates."
    t.datetime "completed_at", comment: "Timestamp when the experiment stopped collecting data."
    t.jsonb "context_filter", default: {}, null: false, comment: "Eligibility filter for safely including only comparable workflows in the experiment."
    t.jsonb "control_definition", default: {}, null: false, comment: "Control conditions and fairness guardrails that must hold for cohort-to-cohort comparisons."
    t.integer "control_value", null: false, comment: "Baseline arm used as the control when comparing experiment results."
    t.datetime "created_at", null: false
    t.string "dimension", limit: 50, default: "agent_count", null: false, comment: "Scaling dimension under test. Agent count is the initial supported dimension."
    t.text "hypothesis", null: false, comment: "Expected scaling behavior being tested, such as diminishing returns after a certain agent count."
    t.jsonb "independent_variables", default: [], null: false, comment: "Declared primary and contextual variables for the controlled scaling plan, including the tested arm values."
    t.integer "min_samples_per_value", default: 2, null: false, comment: "Minimum number of recorded workflows required for each tested value before the experiment can complete."
    t.string "name", limit: 255, null: false, comment: "Human-readable experiment name displayed in dashboards and logs."
    t.jsonb "outcome_metrics", default: [], null: false, comment: "Outcome metrics tracked for the experiment plan, including optimization direction and primary-vs-guardrail roles."
    t.bigint "project_id", null: false, comment: "Owning project for tenant isolation and experiment segmentation."
    t.datetime "started_at", comment: "Timestamp when the experiment started assigning workflows."
    t.string "status", limit: 50, default: "draft", null: false, comment: "Lifecycle state for the experiment: draft, running, completed, or cancelled."
    t.string "summary_samples_key", comment: "Cache key derived from per-arm sample counts so summaries can be reused until data changes."
    t.integer "traffic_percentage", default: 100, null: false, comment: "Percent of eligible workflows allowed into the experiment."
    t.datetime "updated_at", null: false
    t.jsonb "values_tested", default: [], null: false, comment: "Ordered list of experiment arms, such as [1, 2, 4], for the tested dimension."
    t.index ["project_id", "dimension", "status"], name: "idx_scaling_experiments_project_dimension_status"
    t.index ["project_id", "dimension"], name: "idx_scaling_experiments_one_running_dimension", unique: true, where: "((status)::text = 'running'::text)"
  end

  create_table "scaling_observations", comment: "Run-level observations for studying orchestration scaling behavior across agent count, iterations, and parallelism.", force: :cascade do |t|
    t.integer "agent_count_blocked", default: 0, null: false, comment: "Number of planned tasks that never launched because of dependencies, deadlines, or capacity."
    t.integer "agent_count_failed", default: 0, null: false, comment: "Number of launched child agent runs that completed unsuccessfully."
    t.integer "agent_count_launched", default: 0, null: false, comment: "Number of child agent runs actually launched."
    t.integer "agent_count_planned", default: 0, null: false, comment: "Number of agents the orchestration planned to use."
    t.integer "agent_count_succeeded", default: 0, null: false, comment: "Number of launched child agent runs that completed successfully."
    t.integer "batch_count", default: 0, null: false, comment: "Number of execution batches used by the parallel workflow."
    t.datetime "created_at", null: false
    t.integer "dependency_edge_count", default: 0, null: false, comment: "Total dependency edges across planned sub-tasks."
    t.integer "duration_seconds", comment: "Elapsed wall-clock seconds for the orchestration workflow."
    t.bigint "issue_id", comment: "Parent feature issue whose orchestration emitted the observation."
    t.integer "max_iterations", default: 0, null: false, comment: "Maximum iterations observed on any launched child agent run."
    t.jsonb "metadata", default: {}, null: false, comment: "Structured detail for experiments, including batch sizes, errors, and linked child runs."
    t.string "observation_type", limit: 100, default: "feature_orchestration", null: false, comment: "Observation category used to group comparable orchestration runs."
    t.boolean "parallel_execution", default: false, null: false, comment: "Whether the workflow attempted parallel child execution."
    t.integer "parallelism_observed", default: 0, null: false, comment: "Maximum child workflow batch size actually launched concurrently."
    t.integer "parallelism_planned", default: 0, null: false, comment: "Maximum planned same-wave task count from decomposition parallel groups."
    t.integer "parallelizable_group_count", default: 0, null: false, comment: "Count of planned parallel groups containing more than one task."
    t.bigint "project_id", null: false, comment: "Owning project for tenant isolation and experiment segmentation."
    t.string "status", limit: 100, default: "completed", null: false, comment: "Terminal orchestration outcome such as completed, skipped, no_capacity, partial_failure, or failed."
    t.boolean "success", default: false, null: false, comment: "Whether the orchestration run achieved its intended terminal outcome."
    t.integer "task_count", default: 0, null: false, comment: "Number of planned sub-tasks in the decomposition."
    t.integer "total_cost_cents", default: 0, null: false, comment: "Sum of cost_cents across launched child agent runs."
    t.integer "total_input_tokens", default: 0, null: false, comment: "Sum of input tokens across launched child agent runs."
    t.integer "total_iterations", default: 0, null: false, comment: "Sum of iterations across launched child agent runs."
    t.integer "total_output_tokens", default: 0, null: false, comment: "Sum of output tokens across launched child agent runs."
    t.datetime "updated_at", null: false
    t.string "workflow_id", limit: 255, null: false, comment: "Temporal workflow ID for the orchestration run."
    t.string "workflow_name", limit: 255, null: false, comment: "Workflow class that emitted the observation."
    t.index ["issue_id", "created_at"], name: "idx_scaling_observations_issue_created"
    t.index ["project_id", "created_at", "id"], name: "idx_scaling_observations_project_recent"
    t.index ["project_id", "observation_type", "created_at"], name: "idx_scaling_observations_project_type_created"
    t.index ["project_id", "status", "created_at"], name: "idx_scaling_observations_project_status_created"
    t.index ["project_id", "workflow_id"], name: "idx_scaling_observations_project_workflow", unique: true
  end

  create_table "service_container_metrics", force: :cascade do |t|
    t.string "container_id", limit: 128, null: false
    t.float "cpu_percent", default: 0.0, null: false
    t.datetime "created_at", null: false
    t.bigint "memory_bytes", default: 0, null: false
    t.bigint "memory_limit_bytes", default: 0, null: false
    t.float "memory_percent", default: 0.0, null: false
    t.integer "pids_count"
    t.datetime "recorded_at", null: false
    t.bigint "service_container_id", null: false
    t.datetime "updated_at", null: false
    t.index ["container_id"], name: "index_service_container_metrics_on_container_id"
    t.index ["recorded_at"], name: "index_service_container_metrics_on_recorded_at"
    t.index ["service_container_id", "recorded_at"], name: "index_service_container_metrics_on_container_and_recorded"
  end

  create_table "service_containers", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.float "avg_cpu_percent"
    t.decimal "avg_memory_bytes", precision: 20, scale: 4
    t.string "container_host", limit: 64, comment: "Container backend host identifier that currently owns the running service container."
    t.integer "container_metrics_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "docker_container_id"
    t.jsonb "env", default: {}
    t.string "image", null: false
    t.jsonb "log_data"
    t.string "name", null: false
    t.float "peak_cpu_percent"
    t.bigint "peak_memory_bytes"
    t.integer "port", null: false
    t.jsonb "runner_handle", comment: "Persisted ExecutionRunners::RunnerHandle for service containers (RDR-054). Stored alongside docker_container_id."
    t.string "runtime_host", limit: 64
    t.bigint "source_service_container_id"
    t.string "status", default: "stopped", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "id"], name: "idx_service_containers_account_identity", unique: true
    t.index ["account_id", "name"], name: "index_service_containers_on_account_id_and_name", unique: true
    t.index ["source_service_container_id", "runtime_host"], name: "idx_service_containers_source_runtime_host", unique: true
    t.check_constraint "source_service_container_id IS NULL AND runtime_host IS NULL OR source_service_container_id IS NOT NULL AND runtime_host IS NOT NULL AND runtime_host::text <> ''::text AND source_service_container_id <> id", name: "service_containers_runtime_identity"
  end

  create_table "shared_delivery_evidence_associations", comment: "Operator-authorized, revision-bound use of a merged PR as delivery evidence for another issue.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "authorized_by_id"
    t.datetime "created_at", null: false
    t.bigint "issue_id", null: false
    t.bigint "project_id", null: false
    t.bigint "pull_request_id", null: false
    t.string "pull_request_url", null: false
    t.string "revision", limit: 40, null: false
    t.datetime "revoked_at"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_shared_delivery_evidence_associations_on_account_id"
    t.index ["authorized_by_id"], name: "idx_on_authorized_by_id_2cad3b4892"
    t.index ["issue_id"], name: "index_shared_delivery_evidence_active_per_issue", unique: true, where: "(revoked_at IS NULL)"
    t.index ["issue_id"], name: "index_shared_delivery_evidence_associations_on_issue_id"
    t.index ["project_id"], name: "index_shared_delivery_evidence_associations_on_project_id"
    t.index ["pull_request_id"], name: "index_shared_delivery_evidence_associations_on_pull_request_id"
  end

  create_table "staged_closeout_enrollments", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.boolean "enabled", default: false, null: false
    t.bigint "project_id", null: false
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_id"
    t.integer "revision", default: 1, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_staged_closeout_enrollments_on_account_id"
    t.index ["project_id"], name: "index_staged_closeout_enrollments_on_project_id", unique: true
    t.index ["reviewed_by_id"], name: "index_staged_closeout_enrollments_on_reviewed_by_id"
  end

  create_table "staged_closeout_mappings", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.string "criterion_digest", null: false
    t.string "criterion_key", null: false
    t.string "environment_class"
    t.string "execution_path", null: false
    t.integer "freshness_seconds", null: false
    t.datetime "invalidated_at"
    t.bigint "invalidated_by_id"
    t.string "invalidation_reason"
    t.bigint "issue_id", null: false
    t.string "phase", null: false
    t.bigint "project_id", null: false
    t.jsonb "retry_policy", default: {}, null: false
    t.datetime "reviewed_at", null: false
    t.bigint "reviewed_by_id", null: false
    t.integer "revision", null: false
    t.string "stage", null: false
    t.bigint "staged_closeout_enrollment_id", null: false
    t.string "status", default: "approved", null: false
    t.string "target_digest", null: false
    t.string "target_key", null: false
    t.string "target_shape", null: false
    t.string "target_version", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_staged_closeout_mappings_on_account_id"
    t.index ["invalidated_by_id"], name: "index_staged_closeout_mappings_on_invalidated_by_id"
    t.index ["issue_id", "criterion_key", "revision"], name: "index_staged_closeout_mapping_revisions", unique: true
    t.index ["project_id", "status"], name: "index_staged_closeout_mappings_on_project_id_and_status"
    t.index ["reviewed_by_id"], name: "index_staged_closeout_mappings_on_reviewed_by_id"
    t.index ["staged_closeout_enrollment_id"], name: "index_staged_closeout_mappings_on_enrollment"
  end

  create_table "staged_closeout_policy_amendments", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "project_id", null: false
    t.jsonb "retry_policy", null: false
    t.datetime "reviewed_at", null: false
    t.bigint "reviewed_by_id", null: false
    t.bigint "staged_closeout_mapping_id", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_staged_closeout_policy_amendments_on_account_id"
    t.index ["project_id"], name: "index_staged_closeout_policy_amendments_on_project_id"
    t.index ["reviewed_by_id"], name: "index_staged_closeout_policy_amendments_on_reviewed_by_id"
    t.index ["staged_closeout_mapping_id", "id"], name: "index_closeout_policy_amendments_latest"
  end

  create_table "strategies", comment: "Scoped orchestration strategies selected for workflow decisions.", force: :cascade do |t|
    t.bigint "account_id", comment: "Owning account for account-scoped and project-scoped strategies."
    t.datetime "created_at", null: false
    t.bigint "current_version_id", comment: "Currently promoted strategy version used by selection."
    t.string "decision_type", limit: 100, null: false, comment: "Workflow decision boundary this strategy governs, such as issue_execution or retry."
    t.text "description", comment: "Optional description of when and why this strategy should be selected."
    t.string "name", limit: 255, null: false, comment: "Human-readable strategy name."
    t.bigint "project_id", comment: "Owning project for project-specific strategy overrides."
    t.jsonb "selection_rules", default: {}, null: false, comment: "Structured scope and context rules used to select the strategy."
    t.string "slug", limit: 100, null: false, comment: "Stable identifier used to resolve a strategy within its scope."
    t.string "status", limit: 20, default: "active", null: false, comment: "Lifecycle state controlling whether the strategy is eligible for selection."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_strategies_on_account_id"
    t.index ["current_version_id"], name: "index_strategies_on_current_version_id"
    t.index ["decision_type", "status"], name: "index_strategies_on_decision_type_and_status"
    t.index ["project_id"], name: "index_strategies_on_project_id"
    t.index ["slug", "account_id"], name: "index_strategies_on_slug_account", unique: true, where: "((account_id IS NOT NULL) AND (project_id IS NULL))"
    t.index ["slug", "project_id"], name: "index_strategies_on_slug_project", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["slug"], name: "index_strategies_on_slug_global", unique: true, where: "((account_id IS NULL) AND (project_id IS NULL))"
    t.index ["status"], name: "index_strategies_on_status"
    t.check_constraint "project_id IS NULL OR account_id IS NOT NULL", name: "chk_strategies_scope_consistency"
  end

  create_table "strategy_experiment_assignments", comment: "Maps each agent run to the strategy variant it was assigned", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.datetime "created_at", null: false
    t.decimal "quality_score", precision: 5, scale: 4
    t.bigint "strategy_experiment_id", null: false
    t.bigint "strategy_experiment_variant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_strategy_experiment_assignments_on_agent_run_id"
    t.index ["strategy_experiment_id", "agent_run_id"], name: "index_strategy_experiment_assignments_unique", unique: true
    t.index ["strategy_experiment_variant_id"], name: "idx_on_strategy_experiment_variant_id_95cba2d3c7"
  end

  create_table "strategy_experiment_variants", comment: "Individual variant arms within a strategy A/B test", force: :cascade do |t|
    t.decimal "avg_quality_score", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.boolean "is_control", default: false, null: false
    t.integer "sample_count", default: 0, null: false
    t.text "strategy_config", null: false, comment: "JSON-encoded configuration for this variant"
    t.bigint "strategy_experiment_id", null: false
    t.decimal "total_quality_score", precision: 10, scale: 4, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["strategy_experiment_id", "is_control"], name: "index_strategy_experiment_variants_on_experiment_control"
    t.index ["strategy_experiment_id"], name: "index_strategy_experiment_variants_one_control", unique: true, where: "(is_control = true)"
  end

  create_table "strategy_experiments", comment: "A/B tests comparing evolved automation strategy variants against a baseline", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "analysis_samples_key"
    t.jsonb "cached_analysis"
    t.datetime "completed_at"
    t.decimal "confidence_threshold", precision: 5, scale: 4, default: "0.95", null: false
    t.text "control_config", null: false, comment: "JSON-encoded baseline configuration for the strategy"
    t.datetime "created_at", null: false
    t.text "description"
    t.string "idempotency_key"
    t.integer "min_samples_per_variant", default: 30, null: false
    t.string "name", null: false
    t.datetime "started_at"
    t.string "status", limit: 50, default: "draft", null: false
    t.string "strategy_name", limit: 100, null: false, comment: "Automation strategy being tested (e.g. auto_pick, auto_review)"
    t.integer "traffic_percentage", default: 100, null: false
    t.datetime "updated_at", null: false
    t.bigint "winner_variant_id"
    t.index ["account_id", "strategy_name", "idempotency_key"], name: "index_strategy_experiments_on_idempotency_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["account_id", "strategy_name", "status"], name: "index_strategy_experiments_on_account_strategy_status"
    t.index ["account_id", "strategy_name"], name: "index_strategy_experiments_one_running_per_account_strategy", unique: true, where: "((status)::text = 'running'::text)"
    t.index ["winner_variant_id"], name: "index_strategy_experiments_on_winner_variant_id"
  end

  create_table "strategy_versions", comment: "Versioned orchestration strategy payloads and promotion history.", force: :cascade do |t|
    t.text "change_notes", comment: "Operator- or workflow-authored notes about the change."
    t.jsonb "content", default: {}, null: false, comment: "Structured orchestration behavior moved out of hardcoded workflow logic."
    t.datetime "created_at", null: false
    t.string "created_by", limit: 50, comment: "Origin label such as seed, human, or evolution."
    t.bigint "created_by_user_id", comment: "User who created the version when applicable."
    t.bigint "parent_version_id", comment: "Previous version this candidate was derived from."
    t.datetime "promoted_at", comment: "When this version became current."
    t.bigint "promoted_by_user_id", comment: "User who promoted this version to current."
    t.string "promotion_state", limit: 20, default: "draft", null: false, comment: "Promotion lifecycle state for this version."
    t.jsonb "provenance", default: {}, null: false, comment: "Origin metadata such as manual creation, evolution run, or experiment lineage."
    t.text "reasoning", comment: "Why this version exists or differs from its parent."
    t.datetime "retired_at", comment: "When this version stopped being eligible for execution."
    t.bigint "strategy_id", null: false, comment: "Parent strategy whose behavior this version defines."
    t.datetime "updated_at", null: false
    t.integer "version", null: false, comment: "Monotonic version number within a strategy."
    t.index ["created_by_user_id"], name: "index_strategy_versions_on_created_by_user_id"
    t.index ["parent_version_id"], name: "index_strategy_versions_on_parent_version_id"
    t.index ["promoted_by_user_id"], name: "index_strategy_versions_on_promoted_by_user_id"
    t.index ["retired_at"], name: "index_strategy_versions_on_retired_at"
    t.index ["strategy_id", "promotion_state"], name: "index_strategy_versions_on_strategy_and_promotion_state"
    t.index ["strategy_id", "version"], name: "index_strategy_versions_on_strategy_id_and_version", unique: true
    t.index ["strategy_id"], name: "index_strategy_versions_one_active_per_strategy", unique: true, where: "(((promotion_state)::text = 'active'::text) AND (retired_at IS NULL))"
  end

  create_table "style_guide_ab_test_assignments", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.datetime "created_at", null: false
    t.decimal "quality_score", precision: 5, scale: 4
    t.bigint "style_guide_ab_test_id", null: false
    t.bigint "style_guide_ab_test_variant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_style_guide_ab_test_assignments_on_agent_run_id"
    t.index ["style_guide_ab_test_id", "agent_run_id"], name: "index_style_guide_ab_test_assignments_unique", unique: true
    t.index ["style_guide_ab_test_variant_id"], name: "idx_on_style_guide_ab_test_variant_id_6da5a7dee2"
  end

  create_table "style_guide_ab_test_variants", force: :cascade do |t|
    t.decimal "avg_quality_score", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.boolean "is_control", default: false, null: false
    t.integer "sample_count", default: 0, null: false
    t.bigint "style_guide_ab_test_id", null: false
    t.bigint "style_guide_version_id", null: false
    t.decimal "total_quality_score", precision: 10, scale: 4, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["style_guide_ab_test_id", "style_guide_version_id"], name: "index_style_guide_ab_test_variants_on_test_and_version", unique: true
    t.index ["style_guide_ab_test_id"], name: "index_style_guide_ab_test_variants_on_control_per_test", unique: true, where: "(is_control = true)"
    t.index ["style_guide_version_id"], name: "index_style_guide_ab_test_variants_on_style_guide_version_id"
  end

  create_table "style_guide_ab_tests", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "analysis_samples_key"
    t.jsonb "cached_analysis"
    t.datetime "completed_at"
    t.decimal "confidence_threshold", default: "0.95", null: false
    t.bigint "control_version_id", null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.string "idempotency_key"
    t.integer "min_samples_per_variant", default: 30, null: false
    t.string "name", null: false
    t.datetime "started_at"
    t.string "status", default: "draft", null: false
    t.bigint "style_guide_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "winner_variant_id"
    t.index ["account_id"], name: "index_style_guide_ab_tests_on_account_id"
    t.index ["account_id"], name: "index_style_guide_ab_tests_one_running_per_account", unique: true, where: "((status)::text = 'running'::text)"
    t.index ["control_version_id"], name: "index_style_guide_ab_tests_on_control_version_id"
    t.index ["status"], name: "index_style_guide_ab_tests_on_status"
    t.index ["style_guide_id", "idempotency_key"], name: "idx_on_style_guide_id_idempotency_key_e10519ccd2", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["style_guide_id", "status"], name: "index_style_guide_ab_tests_on_style_guide_id_and_status"
    t.index ["winner_variant_id"], name: "index_style_guide_ab_tests_on_winner_variant_id"
  end

  create_table "style_guide_run_exposures", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.datetime "created_at", null: false
    t.string "guide_name", null: false
    t.text "injected_content"
    t.string "injected_via", limit: 50, null: false
    t.integer "position", null: false
    t.string "source_scope", limit: 20, null: false
    t.bigint "style_guide_ab_test_assignment_id"
    t.bigint "style_guide_id"
    t.bigint "style_guide_version_id", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "guide_name"], name: "index_style_guide_run_exposures_on_run_and_name", unique: true
    t.index ["style_guide_ab_test_assignment_id"], name: "idx_on_style_guide_ab_test_assignment_id_d2bca3fb4e"
    t.index ["style_guide_id", "created_at"], name: "idx_on_style_guide_id_created_at_4675f78c23"
    t.index ["style_guide_version_id"], name: "index_style_guide_run_exposures_on_style_guide_version_id"
  end

  create_table "style_guide_versions", force: :cascade do |t|
    t.decimal "avg_quality_score", precision: 5, scale: 4
    t.text "change_notes"
    t.text "compressed_content"
    t.jsonb "compression_metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "created_by", limit: 50
    t.bigint "created_by_user_id"
    t.string "idempotency_key"
    t.bigint "parent_version_id"
    t.text "raw_content", null: false
    t.datetime "retired_at"
    t.text "review_notes"
    t.string "review_status", limit: 20
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_user_id"
    t.bigint "style_guide_id", null: false
    t.datetime "updated_at", null: false
    t.integer "usage_count", default: 0, null: false
    t.integer "version", null: false
    t.index ["created_by_user_id"], name: "index_style_guide_versions_on_created_by_user_id"
    t.index ["parent_version_id"], name: "index_style_guide_versions_on_parent_version_id"
    t.index ["retired_at"], name: "index_style_guide_versions_on_retired_at"
    t.index ["reviewed_by_user_id"], name: "index_style_guide_versions_on_reviewed_by_user_id"
    t.index ["style_guide_id", "idempotency_key"], name: "idx_on_style_guide_id_idempotency_key_48d30b1e0e", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["style_guide_id", "review_status"], name: "index_style_guide_versions_on_style_guide_id_and_review_status"
    t.index ["style_guide_id", "version"], name: "index_style_guide_versions_on_style_guide_id_and_version", unique: true
  end

  create_table "style_guides", force: :cascade do |t|
    t.bigint "account_id"
    t.boolean "active", default: true, null: false
    t.text "compressed_content"
    t.jsonb "compression_metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.bigint "current_version_id"
    t.string "language", limit: 50
    t.jsonb "log_data"
    t.string "name", limit: 255, null: false
    t.bigint "project_id"
    t.text "raw_content", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_style_guides_on_account_id"
    t.index ["active"], name: "index_style_guides_on_active"
    t.index ["current_version_id"], name: "index_style_guides_on_current_version_id"
    t.index ["language"], name: "index_style_guides_on_language"
    t.index ["name", "account_id"], name: "index_style_guides_on_name_account", unique: true, where: "((account_id IS NOT NULL) AND (project_id IS NULL))"
    t.index ["name", "project_id"], name: "index_style_guides_on_name_project", unique: true, where: "(project_id IS NOT NULL)"
    t.index ["name"], name: "index_style_guides_on_name_global", unique: true, where: "((account_id IS NULL) AND (project_id IS NULL))"
    t.index ["project_id"], name: "index_style_guides_on_project_id"
    t.check_constraint "project_id IS NULL OR account_id IS NOT NULL", name: "chk_style_guides_scope_consistency"
  end

  create_table "supervisor_incident_audits", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "action", null: false
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "supervisor_incident_id", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_supervisor_incident_audits_on_account_id"
    t.index ["supervisor_incident_id", "occurred_at"], name: "idx_on_supervisor_incident_id_occurred_at_1a4244e05f"
  end

  create_table "supervisor_incidents", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "affected_project_ids", default: [], null: false, array: true
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false
    t.string "fingerprint", null: false
    t.datetime "first_seen_at", null: false
    t.datetime "last_seen_at", null: false
    t.string "model_identifier", null: false
    t.integer "occurrence_count", default: 1, null: false
    t.string "policy_identifier", null: false
    t.string "prompt_identifier", null: false
    t.datetime "retention_expires_at", null: false
    t.string "severity", null: false
    t.string "status", default: "open", null: false
    t.bigint "supervisor_snapshot_id"
    t.jsonb "target_ids", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "fingerprint"], name: "index_supervisor_incidents_on_account_and_fingerprint", unique: true
    t.index ["account_id", "retention_expires_at"], name: "idx_on_account_id_retention_expires_at_06514e2ffe"
    t.index ["account_id", "status"], name: "index_supervisor_incidents_on_account_id_and_status"
    t.index ["supervisor_snapshot_id"], name: "index_supervisor_incidents_on_supervisor_snapshot_id"
  end

  create_table "supervisor_snapshots", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "captured_at", null: false
    t.datetime "created_at", null: false
    t.jsonb "digest", default: {}, null: false
    t.bigint "included_project_ids", default: [], null: false, array: true
    t.jsonb "metric_provenance", default: {}, null: false
    t.datetime "retention_expires_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "retention_expires_at"], name: "idx_on_account_id_retention_expires_at_c5e39567b6"
  end

  create_table "tenant_settings", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.jsonb "agent_settings", default: {}, null: false
    t.text "allowed_runner_keys", default: [], array: true
    t.string "api_runner_docker_host_identifier", comment: "Account API runner host preference; must match an enabled runtime-configured Docker host."
    t.jsonb "auto_pick_skip_labels", comment: "Optional tenant-level override for labels that make auto-pick skip an issue. Null means use built-in defaults."
    t.datetime "created_at", null: false
    t.jsonb "default_budgets", default: {}, null: false
    t.string "default_label_integration_mode", default: "read_write", null: false, comment: "Label integration mode assigned to newly created projects."
    t.string "docker_host_fallback_behavior", default: "disabled", null: false, comment: "Fallback behavior when the preferred Docker host is unavailable: disabled or first_healthy."
    t.jsonb "feature_activation_labels", comment: "Optional tenant-level override for per-item activation labels. Null means use built-in defaults."
    t.jsonb "features", default: {}, null: false
    t.jsonb "guardrails", default: {}, null: false
    t.jsonb "log_data"
    t.integer "max_concurrent_create_pr_runs", default: 20, null: false, comment: "Account-level cap on concurrent create_pr agent runs to prevent success rate collapse at high concurrency"
    t.integer "max_concurrent_runs", default: 10, null: false
    t.integer "max_monthly_cost_cents"
    t.integer "max_projects", default: 50, null: false
    t.integer "max_tokens_per_run", default: 10000000, null: false
    t.integer "max_users", default: 25, null: false
    t.string "preferred_docker_host_identifier", comment: "Account-wide preferred Docker host identifier for manual placement defaults."
    t.jsonb "quality_thresholds", default: {}, null: false
    t.string "queue_fairness_mode", limit: 20, default: "fair_share", null: false, comment: "Account dequeue policy: fair_share (round-robin across projects) or strict_priority (global priority order)."
    t.jsonb "runner_preferences", default: {}, null: false
    t.string "self_repo_full_name"
    t.datetime "updated_at", null: false
    t.jsonb "worker_settings", default: {}, null: false
    t.index ["account_id"], name: "index_tenant_settings_on_account_id", unique: true
    t.check_constraint "queue_fairness_mode::text = ANY (ARRAY['fair_share'::character varying::text, 'strict_priority'::character varying::text])", name: "chk_queue_fairness_mode"
  end

  create_table "time_limit_recovery_grants", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "agent_run_id", comment: "The time-limit-stopped run this decision inspected; absent when no stop exists yet."
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false, comment: "Inspected workspace, commit, PR, ownership, and budget evidence at decision time."
    t.bigint "granted_by_id", null: false
    t.bigint "issue_id", null: false
    t.bigint "project_id", null: false
    t.string "reason", comment: "Refusal reason code; blank when granted."
    t.string "status", null: false, comment: "granted or refused"
    t.bigint "successor_agent_run_id", comment: "The fresh attempt created when status is granted."
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_time_limit_recovery_grants_on_account_id"
    t.index ["agent_run_id"], name: "index_time_limit_recovery_grants_on_agent_run_id"
    t.index ["granted_by_id"], name: "index_time_limit_recovery_grants_on_granted_by_id"
    t.index ["issue_id", "status"], name: "index_time_limit_recovery_grants_on_issue_id_and_status"
    t.index ["issue_id"], name: "index_time_limit_recovery_grants_one_per_issue", unique: true, where: "((status)::text = 'granted'::text)"
    t.index ["project_id"], name: "index_time_limit_recovery_grants_on_project_id"
    t.index ["successor_agent_run_id"], name: "index_time_limit_recovery_grants_on_successor_agent_run_id"
  end

  create_table "token_usages", force: :cascade do |t|
    t.bigint "agent_run_id"
    t.bigint "chat_session_id"
    t.integer "cost_cents", default: 0, null: false
    t.datetime "created_at", null: false
    t.integer "input_tokens", default: 0, null: false
    t.bigint "knowledge_run_id"
    t.string "llm_model", limit: 100
    t.jsonb "metadata", default: {}, null: false
    t.integer "output_tokens", default: 0, null: false
    t.string "request_type", limit: 50, null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "created_at"], name: "idx_token_usages_agent_run_created_at"
    t.index ["agent_run_id", "request_type"], name: "index_token_usages_on_agent_run_id_and_request_type"
    t.index ["chat_session_id"], name: "index_token_usages_on_chat_session_id"
    t.index ["created_at"], name: "index_token_usages_on_created_at"
    t.index ["knowledge_run_id", "created_at"], name: "idx_token_usages_knowledge_run_created_at"
    t.index ["llm_model"], name: "index_token_usages_on_llm_model"
    t.index ["request_type", "created_at"], name: "idx_token_usages_request_type_created_at"
    t.check_constraint "((agent_run_id IS NOT NULL)::integer + (knowledge_run_id IS NOT NULL)::integer + (chat_session_id IS NOT NULL)::integer) = 1", name: "token_usages_exactly_one_run"
  end

  create_table "tracker_configurations", comment: "Stores external issue-tracker integration settings for an account, user, or project.", force: :cascade do |t|
    t.string "base_url", comment: "Tracker base URL used when the integration targets a self-hosted or custom endpoint."
    t.bigint "configurable_id", null: false, comment: "Polymorphic owner id for the account, user, or project that owns the tracker configuration."
    t.string "configurable_type", null: false, comment: "Polymorphic owner type for the tracker configuration: Account, User, or Project."
    t.string "connection_health", default: "unknown", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", comment: "User who created the tracker configuration."
    t.boolean "enabled", default: true, null: false, comment: "Whether this tracker configuration is active for automation."
    t.bigint "integration_credential_id", comment: "Credential used to authenticate to the external tracker when one is required."
    t.string "last_sync_error"
    t.datetime "last_synced_at"
    t.bigint "linear_token_id", comment: "Selected account Linear API key for the single workspace connection."
    t.jsonb "log_data"
    t.jsonb "project_mapping", default: {}, comment: "Mapping data between Paid entities and tracker-specific project identifiers."
    t.integer "sync_interval_seconds", default: 900, null: false
    t.string "tracker_type", null: false, comment: "External tracker implementation, such as github_issues, jira, linear, azure_devops, mcp, or generic_webhook."
    t.datetime "updated_at", null: false
    t.uuid "uuid", default: -> { "gen_random_uuid()" }, null: false
    t.index ["configurable_type", "configurable_id"], name: "index_tracker_configurations_on_configurable", unique: true
    t.index ["created_by_id"], name: "index_tracker_configurations_on_created_by_id"
    t.index ["integration_credential_id"], name: "index_tracker_configurations_on_integration_credential_id"
    t.index ["linear_token_id"], name: "index_tracker_configurations_on_linear_token_id"
    t.index ["tracker_type"], name: "index_tracker_configurations_on_tracker_type"
    t.index ["uuid"], name: "index_tracker_configurations_on_uuid", unique: true
  end

  create_table "trusted_measurement_attempts", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "check_key", null: false
    t.integer "check_version", default: 1, null: false
    t.integer "consecutive_failure_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "criterion_key", null: false
    t.string "deployed_revision"
    t.datetime "executed_at"
    t.integer "external_issue_number", null: false
    t.string "failure_reason"
    t.bigint "issue_id"
    t.bigint "project_id", null: false
    t.jsonb "result", default: {}, null: false
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_trusted_measurement_attempts_on_account_id"
    t.index ["issue_id"], name: "index_trusted_measurement_attempts_on_issue_id"
    t.index ["project_id", "check_key", "check_version", "deployed_revision", "criterion_key", "external_issue_number"], name: "index_trusted_measurement_attempts_on_identity", unique: true
    t.index ["project_id", "status"], name: "index_trusted_measurement_attempts_on_project_id_and_status"
  end

  create_table "trusted_provider_identities", comment: "Account trusted-team/user defaults with project-level additions/overrides, an additional admission path for non-GitHub providers.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "external_id", null: false
    t.string "external_name"
    t.string "identity_type", null: false, comment: "team or user."
    t.bigint "project_id", comment: "Null means an account-wide default; present overrides/adds for that project."
    t.string "provider", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "project_id", "provider", "identity_type", "external_id"], name: "index_trusted_identities_on_scope", unique: true
    t.index ["account_id", "provider", "identity_type", "external_id"], name: "index_trusted_identities_on_account_default", unique: true, where: "(project_id IS NULL)"
    t.index ["created_by_id"], name: "index_trusted_provider_identities_on_created_by_id"
    t.index ["project_id"], name: "index_trusted_provider_identities_on_project_id"
  end

  create_table "user_settings", force: :cascade do |t|
    t.integer "agent_timeout_seconds", default: 5400, null: false
    t.string "agent_update_comment_mode", default: "off", null: false, comment: "Controls whether existing-PR agent followups post no comment or generate a paid summary comment."
    t.jsonb "allowed_service_images", default: ["postgres:16.15", "redis:7-alpine", "selenium/standalone-chromium:latest"]
    t.jsonb "auto_pick_skip_labels", comment: "Optional user-level override for labels that make auto-pick skip an issue. Null means inherit tenant or built-in defaults."
    t.boolean "auto_weight_enabled", default: false, null: false, comment: "Whether automated runner weights are recalculated from observed remaining quota instead of edited manually."
    t.integer "circuit_breaker_failure_threshold", default: 5, null: false
    t.integer "circuit_breaker_timeout_seconds", default: 300, null: false
    t.bigint "container_memory_auto_ceiling_bytes", default: 17179869184, null: false, comment: "Upper bound (bytes) for the auto-tuned agent container memory limit so capacity-blocked workloads stop requesting unbounded memory."
    t.bigint "container_memory_auto_floor_bytes", default: 536870912, null: false, comment: "Lower bound (bytes) for the auto-tuned agent container memory limit so a sparse profile does not underprovision runs."
    t.bigint "container_memory_bytes", default: 4294967296, null: false
    t.string "container_memory_limit_mode", default: "manual", null: false, comment: "Whether agent container memory limits are taken from the fixed container_memory_bytes setting or from learned AgentRunResourceProfile recommendations."
    t.integer "container_timeout_seconds", default: 3600, null: false
    t.integer "create_pr_idle_timeout_seconds"
    t.datetime "created_at", null: false
    t.string "default_agent_runner", default: "", null: false
    t.jsonb "default_agent_runners_by_goal", default: {}, null: false
    t.jsonb "default_allowed_github_usernames", default: [], null: false
    t.boolean "default_auto_approve", default: true, null: false, comment: "Default value for the auto-approve actions checkbox when starting a new chat session"
    t.string "default_branch", default: "main", null: false
    t.integer "default_poll_interval_seconds", default: 60, null: false
    t.boolean "default_project_active", default: true, null: false
    t.boolean "fallback_enabled", default: false, null: false
    t.jsonb "fallback_runners", default: [], null: false
    t.jsonb "feature_activation_labels", comment: "Optional user-level override for per-item activation labels. Null means inherit tenant or built-in defaults."
    t.integer "git_clone_timeout_seconds", default: 600, null: false
    t.integer "git_push_timeout_seconds", default: 60, null: false
    t.integer "git_unshallow_timeout_seconds", default: 1800, null: false
    t.integer "github_token_cache_ttl_minutes", default: 60, null: false
    t.jsonb "issue_analysis_fallback_runners", default: [], null: false, comment: "Ordered fallback runner keys for analyze_issue when the primary runner is unavailable."
    t.string "issue_analysis_runner", default: "", null: false, comment: "Preferred runner key for analyze_issue LLM assessment. Blank falls back to the owner's chat-enabled runners."
    t.integer "issue_goal_idle_timeout_seconds", default: 120, null: false
    t.integer "issue_goal_timeout_seconds", default: 600, null: false
    t.jsonb "kb_chat_fallback_runners", default: [], null: false
    t.bigint "kb_chat_provider_api_key_id"
    t.string "kb_chat_runner", default: "claude", null: false
    t.integer "kb_embedding_dimensions", default: 3072, null: false, comment: "Vector dimensions to request from the embedding model. Must match what the chosen kb_embedding_model emits; changing this on a populated knowledge base requires re-embedding."
    t.jsonb "kb_embedding_fallback_runners", default: [], null: false
    t.string "kb_embedding_model", default: "text-embedding-3-large", null: false, comment: "User-configurable embedding model id. Defaults to text-embedding-3-large; users may pick any model from the provider catalog the configured embedding runner serves."
    t.bigint "kb_embedding_provider_api_key_id"
    t.string "kb_embedding_runner", default: "openai", null: false
    t.jsonb "log_data"
    t.boolean "marketplace_auto_attach_enabled", default: false, null: false, comment: "Whether this user opts their own agent runs into automatic and team-default marketplace attachments."
    t.integer "max_auto_pick_open_prs", default: 1, null: false
    t.integer "max_comment_length", default: 2000, null: false
    t.integer "max_concurrent_runs", default: 2
    t.integer "max_execution_seconds", comment: "User-level override for project max_execution_seconds; nil defers to project setting"
    t.integer "max_issues_per_page", default: 50, null: false
    t.integer "max_parallel_agents_per_project", default: 3, null: false
    t.integer "max_prompt_comments", default: 20, null: false
    t.integer "max_prs_per_page", default: 50, null: false
    t.integer "max_tokens_per_run", default: 10000000, null: false
    t.float "retry_base_delay", default: 1.0, null: false
    t.integer "retry_max_attempts", default: 3, null: false
    t.float "retry_max_delay", default: 60.0, null: false
    t.integer "review_goal_idle_timeout_seconds", default: 300, null: false
    t.string "run_concurrency_mode", default: "manual", null: false, comment: "Whether agent run admission uses the fixed max_concurrent_runs limit or Docker-capacity auto admission."
    t.jsonb "runner_round_robin_state", default: {}, null: false
    t.string "runner_selection_mode", limit: 20, default: "single", null: false
    t.integer "style_guide_max_raw_bytes", default: 100000, null: false
    t.integer "style_guide_max_raw_prompt_bytes", default: 8000, null: false
    t.integer "style_guide_max_total_bytes", default: 32000, null: false
    t.string "theme_preference", default: "system", null: false
    t.integer "token_validation_stale_minutes", default: 2, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["kb_chat_provider_api_key_id"], name: "index_user_settings_on_kb_chat_provider_api_key_id"
    t.index ["kb_embedding_provider_api_key_id"], name: "index_user_settings_on_kb_embedding_provider_api_key_id"
    t.index ["user_id"], name: "index_user_settings_on_user_id", unique: true
    t.check_constraint "max_issues_per_page >= 5 AND max_issues_per_page <= 200", name: "chk_max_issues_per_page_bounds"
    t.check_constraint "max_prs_per_page >= 5 AND max_prs_per_page <= 200", name: "chk_max_prs_per_page_bounds"
    t.check_constraint "runner_selection_mode::text = ANY (ARRAY['single'::character varying::text, 'round_robin'::character varying::text, 'random'::character varying::text])", name: "chk_runner_selection_mode"
  end

  create_table "users", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.string "email", default: "", null: false
    t.string "encrypted_password", default: "", null: false
    t.jsonb "log_data"
    t.string "name"
    t.datetime "remember_created_at"
    t.datetime "reset_password_sent_at"
    t.string "reset_password_token"
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_users_on_account_id"
    t.index ["email"], name: "index_users_on_email", unique: true
    t.index ["id", "account_id"], name: "idx_users_feedback_scope", unique: true
    t.index ["reset_password_token"], name: "index_users_on_reset_password_token", unique: true
  end

  create_table "work_item_assignment_overrides", comment: "Append-only audit trail of explicit human customize/replace decisions on a work item's assignment.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "actor_id"
    t.datetime "created_at", null: false
    t.string "mode", null: false, comment: "customized or replaced."
    t.text "note"
    t.datetime "updated_at", null: false
    t.bigint "work_item_id", null: false
    t.index ["account_id"], name: "index_work_item_assignment_overrides_on_account_id"
    t.index ["actor_id"], name: "index_work_item_assignment_overrides_on_actor_id"
    t.index ["work_item_id"], name: "index_work_item_assignment_overrides_on_work_item_id"
  end

  create_table "work_item_assignments", comment: "Join between a work item and the repository-backed Paid project(s) it is assigned to.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "assigned_by_id"
    t.datetime "created_at", null: false
    t.boolean "default_execution", default: false, null: false, comment: "Issue-level default execution project among this item's assigned projects."
    t.boolean "locked", default: false, null: false, comment: "Set once a human customizes or replaces this item's assignment; future mapping changes must not silently alter it."
    t.bigint "project_id", null: false
    t.string "provenance", default: "manual", null: false, comment: "mapping or manual."
    t.datetime "updated_at", null: false
    t.bigint "work_item_id", null: false
    t.bigint "work_item_project_mapping_id"
    t.index ["account_id"], name: "index_work_item_assignments_on_account_id"
    t.index ["assigned_by_id"], name: "index_work_item_assignments_on_assigned_by_id"
    t.index ["project_id", "work_item_id"], name: "index_work_item_assignments_on_project_and_work_item"
    t.index ["work_item_id", "project_id"], name: "index_work_item_assignments_on_work_item_and_project", unique: true
    t.index ["work_item_project_mapping_id"], name: "index_work_item_assignments_on_work_item_project_mapping_id"
  end

  create_table "work_item_continuation_grants", force: :cascade do |t|
    t.datetime "completed_at", comment: "When the endpoint's work landed. A completed grant is not reactivated by reopening work."
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "endpoint", null: false, comment: "Last phase the grant covers: issue_preparation, coding, or merge."
    t.bigint "issue_id", null: false
    t.bigint "project_id", null: false
    t.datetime "revoked_at"
    t.bigint "revoked_by_id"
    t.string "source", default: "manual_start", null: false, comment: "How the grant was created. Only manual_start is supported today."
    t.string "start_phase", null: false, comment: "Phase the manual action started in; the grant covers it and later delivery phases."
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_work_item_continuation_grants_on_created_by_id"
    t.index ["issue_id", "revoked_at", "completed_at"], name: "index_continuation_grants_active_lookup"
    t.index ["project_id", "issue_id", "endpoint"], name: "index_continuation_grants_work_item_endpoint"
    t.index ["revoked_by_id"], name: "index_work_item_continuation_grants_on_revoked_by_id"
  end

  create_table "work_item_lifecycle_conflicts", comment: "Simultaneous conflicting lifecycle changes (native vs. Paid) surfaced for human review.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.datetime "detected_at", null: false
    t.string "observed_native_state"
    t.string "observed_paid_state"
    t.string "requested_native_state"
    t.string "requested_paid_state"
    t.string "resolution"
    t.datetime "resolved_at"
    t.bigint "resolved_by_id"
    t.datetime "updated_at", null: false
    t.bigint "work_item_id", null: false
    t.index ["account_id", "resolved_at"], name: "index_lifecycle_conflicts_on_account_and_resolved"
    t.index ["resolved_by_id"], name: "index_work_item_lifecycle_conflicts_on_resolved_by_id"
    t.index ["work_item_id"], name: "index_work_item_lifecycle_conflicts_on_work_item_id"
  end

  create_table "work_item_lifecycle_mappings", comment: "Bidirectional provider-native/Paid lifecycle state mapping, with account defaults and project overrides.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "native_state", null: false
    t.string "paid_state", null: false
    t.bigint "project_id", comment: "Null means an account-wide default; present overrides for that project."
    t.string "provider", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "project_id", "provider", "native_state"], name: "index_lifecycle_mappings_on_native_state", unique: true
    t.index ["account_id", "project_id", "provider", "paid_state"], name: "index_lifecycle_mappings_on_paid_state", unique: true
    t.index ["account_id", "provider", "native_state"], name: "index_lifecycle_mappings_on_account_native_state", unique: true, where: "(project_id IS NULL)"
    t.index ["account_id", "provider", "paid_state"], name: "index_lifecycle_mappings_on_account_paid_state", unique: true, where: "(project_id IS NULL)"
    t.index ["created_by_id"], name: "index_work_item_lifecycle_mappings_on_created_by_id"
    t.index ["project_id"], name: "index_work_item_lifecycle_mappings_on_project_id"
  end

  create_table "work_item_project_mapping_targets", comment: "The repository-backed Paid projects a Linear project mapping assigns tickets to.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "project_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "work_item_project_mapping_id", null: false
    t.index ["project_id"], name: "index_work_item_project_mapping_targets_on_project_id"
    t.index ["work_item_project_mapping_id", "project_id"], name: "index_mapping_targets_on_mapping_and_project", unique: true
  end

  create_table "work_item_project_mappings", comment: "Maps one provider-native project (e.g. a Linear project) to one or more repository-backed Paid projects.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "assignment_mode", default: "current_and_future", null: false, comment: "current_and_future, future_only, or none."
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.bigint "default_execution_project_id"
    t.string "native_project_id", null: false
    t.string "native_project_name"
    t.string "provider", null: false
    t.bigint "tracker_configuration_id"
    t.datetime "updated_at", null: false
    t.index ["account_id", "provider", "native_project_id"], name: "index_work_item_project_mappings_on_native_identity", unique: true
    t.index ["created_by_id"], name: "index_work_item_project_mappings_on_created_by_id"
    t.index ["default_execution_project_id"], name: "idx_on_default_execution_project_id_1e58c0e691"
    t.index ["tracker_configuration_id"], name: "index_work_item_project_mappings_on_tracker_configuration_id"
  end

  create_table "work_items", comment: "Account-scoped provider tickets retained for reconciliation and workflow assignment.", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.datetime "archived_at"
    t.datetime "assignment_review_flagged_at", comment: "Set when a mapping or native project change affects this item's existing override and needs human review."
    t.text "body"
    t.datetime "created_at", null: false
    t.string "external_id", null: false
    t.datetime "last_synced_at", null: false
    t.bigint "legacy_issue_id", comment: "Legacy Paid issue aggregate retained as immutable migration provenance."
    t.string "lifecycle_sync_source", comment: "Which side last wrote the lifecycle state (provider or paid), used to prevent synchronization loops."
    t.datetime "lifecycle_synced_at"
    t.string "native_project_id", comment: "Provider-native project identifier (e.g. a Linear project) used to resolve mapping-driven assignment."
    t.string "native_project_name"
    t.string "native_state"
    t.string "paid_lifecycle_state", comment: "Normalized Paid lifecycle state, kept separately from native_state to detect simultaneous conflicting changes."
    t.integer "priority"
    t.string "provider", null: false
    t.datetime "provider_created_at"
    t.datetime "provider_updated_at"
    t.jsonb "raw_payload", default: {}, null: false
    t.string "resource_type", default: "issue", null: false
    t.string "title", null: false
    t.bigint "tracker_configuration_id"
    t.datetime "updated_at", null: false
    t.string "url"
    t.index ["account_id", "provider", "resource_type", "external_id"], name: "index_work_items_on_provider_identity", unique: true
    t.index ["legacy_issue_id"], name: "index_work_items_on_legacy_issue_id", unique: true, where: "(legacy_issue_id IS NOT NULL)"
    t.index ["native_project_id"], name: "index_work_items_on_native_project_id"
    t.index ["tracker_configuration_id"], name: "index_work_items_on_tracker_configuration_id"
  end

  create_table "worker_readiness_observations", comment: "Per-role Temporal worker readiness heartbeats; system-wide, not tenant-owned.", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "deployment_revision", comment: "Complete deployment identity observed when the worker booted."
    t.string "environment", comment: "Rails environment of the worker process that published this observation."
    t.datetime "heartbeat_at", null: false, comment: "When the live process last published its readiness identity."
    t.integer "pid", null: false
    t.datetime "ready_at", null: false, comment: "When this worker process finished booting."
    t.string "revision"
    t.string "role", null: false
    t.datetime "updated_at", null: false
    t.index ["environment", "role", "pid", "ready_at"], name: "idx_on_environment_role_pid_ready_at_5fadc857e0", unique: true
  end

  create_table "workflow_states", force: :cascade do |t|
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.text "error_message"
    t.jsonb "input_data"
    t.bigint "project_id"
    t.text "restart_reason"
    t.jsonb "result_data"
    t.datetime "started_at"
    t.string "status", limit: 50, default: "running", null: false
    t.string "temporal_run_id"
    t.string "temporal_workflow_id", null: false
    t.datetime "updated_at", null: false
    t.string "workflow_type", limit: 100, null: false
    t.index ["project_id"], name: "index_workflow_states_on_project_id"
    t.index ["status"], name: "index_workflow_states_on_status"
    t.index ["temporal_workflow_id"], name: "index_workflow_states_on_temporal_workflow_id", unique: true
  end

  create_table "worktrees", force: :cascade do |t|
    t.bigint "agent_run_id"
    t.string "base_commit", limit: 40
    t.string "branch_name", null: false
    t.datetime "cleaned_at"
    t.datetime "created_at", null: false
    t.string "path", null: false
    t.bigint "project_id", null: false
    t.boolean "pushed", default: false, null: false
    t.string "status", limit: 50, default: "active", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_worktrees_on_agent_run_id"
    t.index ["project_id", "branch_name"], name: "index_worktrees_on_project_id_and_branch_name", unique: true
    t.index ["status"], name: "index_worktrees_on_status"
  end

  add_foreign_key "ab_test_assignments", "ab_test_cohorts"
  add_foreign_key "ab_test_assignments", "ab_test_cohorts", column: ["ab_test_cohort_id", "ab_test_id", "ab_test_variant_id"], primary_key: ["id", "ab_test_id", "ab_test_variant_id"], name: "fk_ab_assignment_cohort_identity"
  add_foreign_key "ab_test_assignments", "ab_test_variants", on_delete: :cascade
  add_foreign_key "ab_test_assignments", "ab_tests", on_delete: :cascade
  add_foreign_key "ab_test_assignments", "agent_runs", on_delete: :cascade
  add_foreign_key "ab_test_cohorts", "ab_test_variants"
  add_foreign_key "ab_test_cohorts", "ab_test_variants", column: ["ab_test_variant_id", "ab_test_id"], primary_key: ["id", "ab_test_id"], name: "fk_ab_cohort_variant_identity"
  add_foreign_key "ab_test_cohorts", "ab_tests"
  add_foreign_key "ab_test_cohorts", "issues"
  add_foreign_key "ab_test_variants", "ab_tests", on_delete: :cascade
  add_foreign_key "ab_test_variants", "prompt_versions", column: "repair_prompt_version_id"
  add_foreign_key "ab_test_variants", "prompt_versions", on_delete: :restrict
  add_foreign_key "ab_tests", "ab_test_variants", column: "winner_variant_id", on_delete: :nullify
  add_foreign_key "ab_tests", "prompt_versions", column: "control_version_id", on_delete: :restrict
  add_foreign_key "ab_tests", "prompts", on_delete: :cascade
  add_foreign_key "account_activity_events", "accounts", on_delete: :cascade
  add_foreign_key "account_activity_events", "users", column: "actor_id"
  add_foreign_key "account_memberships", "accounts", on_delete: :cascade
  add_foreign_key "account_memberships", "users"
  add_foreign_key "accounts", "projects", column: "platform_defect_project_id", on_delete: :nullify
  add_foreign_key "agent_coordination_signals", "agent_runs", column: "source_agent_run_id"
  add_foreign_key "agent_coordination_signals", "agent_runs", column: "target_agent_run_id"
  add_foreign_key "agent_images", "accounts"
  add_foreign_key "agent_planning_holds", "accounts"
  add_foreign_key "agent_planning_holds", "agent_runs"
  add_foreign_key "agent_planning_holds", "issues"
  add_foreign_key "agent_planning_holds", "projects"
  add_foreign_key "agent_run_anomalies", "agent_runs"
  add_foreign_key "agent_run_anomalies", "projects"
  add_foreign_key "agent_run_logs", "agent_runs", on_delete: :cascade
  add_foreign_key "agent_run_marketplace_entries", "agent_runs"
  add_foreign_key "agent_run_marketplace_entries", "marketplace_entries"
  add_foreign_key "agent_run_marketplace_entries", "marketplace_entry_versions"
  add_foreign_key "agent_run_phases", "agent_runs", on_delete: :cascade
  add_foreign_key "agent_run_resource_profiles", "accounts", on_delete: :cascade
  add_foreign_key "agent_run_resource_profiles", "projects", on_delete: :cascade
  add_foreign_key "agent_run_session_summaries", "agent_runs", on_delete: :cascade
  add_foreign_key "agent_run_session_summaries", "change_intents", on_delete: :nullify
  add_foreign_key "agent_run_session_summaries", "issues", on_delete: :nullify
  add_foreign_key "agent_run_session_summaries", "projects", on_delete: :cascade
  add_foreign_key "agent_run_session_summaries", "users", column: "promoted_by_id", on_delete: :nullify
  add_foreign_key "agent_runs", "agent_runs", column: "originating_audit_run_id"
  add_foreign_key "agent_runs", "configuration_bundles", on_delete: :nullify
  add_foreign_key "agent_runs", "issue_continuation_requests", column: "continuation_request_id", on_delete: :nullify, validate: false
  add_foreign_key "agent_runs", "issues", on_delete: :nullify
  add_foreign_key "agent_runs", "projects", on_delete: :cascade
  add_foreign_key "agent_runs", "prompt_versions", on_delete: :nullify
  add_foreign_key "agent_runs", "runners", name: "fk_agent_runs_runner_id", on_delete: :nullify
  add_foreign_key "agent_runs", "trusted_measurement_attempts", column: "closeout_measurement_attempt_id"
  add_foreign_key "agent_runs", "users", column: "initiating_user_id", on_delete: :nullify
  add_foreign_key "agent_runs", "work_items"
  add_foreign_key "api_usage_attempts", "accounts"
  add_foreign_key "api_usage_attempts", "agent_runs", on_delete: :cascade
  add_foreign_key "api_usage_attempts", "chat_messages", on_delete: :nullify
  add_foreign_key "api_usage_attempts", "chat_sessions", on_delete: :cascade
  add_foreign_key "api_usage_attempts", "projects"
  add_foreign_key "api_usage_attempts", "runners", on_delete: :nullify
  add_foreign_key "api_usage_attempts", "token_usages", on_delete: :nullify
  add_foreign_key "api_usage_attempts", "users", column: "actor_id", on_delete: :nullify
  add_foreign_key "apple_verification_artifacts", "apple_verification_attempts"
  add_foreign_key "apple_verification_attempts", "accounts"
  add_foreign_key "apple_verification_attempts", "agent_runs", on_delete: :nullify
  add_foreign_key "apple_verification_attempts", "apple_verification_attempts", column: "retry_of_attempt_id"
  add_foreign_key "apple_verification_attempts", "apple_verification_workflow_revisions"
  add_foreign_key "apple_verification_attempts", "apple_worker_profiles"
  add_foreign_key "apple_verification_attempts", "projects"
  add_foreign_key "apple_verification_images", "accounts"
  add_foreign_key "apple_verification_waivers", "accounts"
  add_foreign_key "apple_verification_waivers", "apple_verification_attempts"
  add_foreign_key "apple_verification_waivers", "apple_verification_workflow_revisions"
  add_foreign_key "apple_verification_waivers", "projects"
  add_foreign_key "apple_verification_waivers", "users", column: "created_by_id"
  add_foreign_key "apple_verification_worker_healths", "apple_worker_profiles"
  add_foreign_key "apple_verification_workflow_revisions", "accounts"
  add_foreign_key "apple_verification_workflow_revisions", "apple_worker_profiles"
  add_foreign_key "apple_verification_workflow_revisions", "projects"
  add_foreign_key "apple_verification_workflow_revisions", "users", column: "approved_by_id"
  add_foreign_key "apple_worker_profiles", "accounts"
  add_foreign_key "apple_worker_profiles", "users", column: "created_by_id"
  add_foreign_key "auto_merge_attempts", "issues"
  add_foreign_key "auto_merge_attempts", "projects"
  add_foreign_key "billing_invoices", "accounts"
  add_foreign_key "billing_invoices", "billing_periods"
  add_foreign_key "billing_line_items", "billing_invoices"
  add_foreign_key "billing_periods", "accounts"
  add_foreign_key "billing_periods", "billing_plans"
  add_foreign_key "billing_plans", "accounts"
  add_foreign_key "bounded_delegated_actions", "accounts"
  add_foreign_key "bounded_delegated_actions", "issues"
  add_foreign_key "bounded_delegated_actions", "projects"
  add_foreign_key "bounded_delegated_actions", "users", column: "created_by_id"
  add_foreign_key "bounded_delegated_actions", "users", column: "revoked_by_id"
  add_foreign_key "bundle_outcomes", "agent_runs", on_delete: :cascade
  add_foreign_key "bundle_outcomes", "configuration_bundles", on_delete: :cascade
  add_foreign_key "change_intents", "change_intents", column: "superseded_by_id", on_delete: :nullify
  add_foreign_key "change_intents", "chat_sessions", on_delete: :nullify
  add_foreign_key "change_intents", "issues", on_delete: :nullify
  add_foreign_key "change_intents", "projects", on_delete: :cascade
  add_foreign_key "chat_diagram_comments", "chat_diagrams"
  add_foreign_key "chat_diagram_comments", "users", column: "actor_id"
  add_foreign_key "chat_diagrams", "chat_messages"
  add_foreign_key "chat_diagrams", "chat_sessions"
  add_foreign_key "chat_investigations", "accounts"
  add_foreign_key "chat_investigations", "chat_sessions"
  add_foreign_key "chat_investigations", "clarifying_question_progresses"
  add_foreign_key "chat_investigations", "projects"
  add_foreign_key "chat_investigations", "users", column: "created_by_id"
  add_foreign_key "chat_messages", "chat_sessions"
  add_foreign_key "chat_session_projects", "chat_sessions"
  add_foreign_key "chat_session_projects", "projects"
  add_foreign_key "chat_sessions", "accounts"
  add_foreign_key "chat_sessions", "feature_intents"
  add_foreign_key "chat_sessions", "issues", column: "clarifying_question_issue_id"
  add_foreign_key "chat_sessions", "projects"
  add_foreign_key "chat_sessions", "runners", name: "fk_chat_sessions_runner_id"
  add_foreign_key "chat_sessions", "users", column: "created_by_id"
  add_foreign_key "chat_turn_lifecycle_events", "chat_sessions"
  add_foreign_key "chat_turn_lifecycle_events", "chat_turns"
  add_foreign_key "chat_turn_lifecycle_events", "users", column: "actor_id"
  add_foreign_key "chat_turns", "chat_messages", column: "user_message_id"
  add_foreign_key "chat_turns", "chat_sessions"
  add_foreign_key "clarifying_question_progresses", "accounts"
  add_foreign_key "clarifying_question_progresses", "chat_sessions"
  add_foreign_key "clarifying_question_progresses", "issues"
  add_foreign_key "clarifying_question_progresses", "projects"
  add_foreign_key "clarifying_question_progresses", "users", column: "answered_by_id"
  add_foreign_key "code_scanning_remediation_attempts", "agent_runs"
  add_foreign_key "code_scanning_remediation_attempts", "issues"
  add_foreign_key "collector_container_leases", "collector_runs"
  add_foreign_key "collector_runs", "project_versions"
  add_foreign_key "configuration_bundles", "accounts", on_delete: :cascade
  add_foreign_key "configuration_bundles", "llm_models", on_delete: :nullify
  add_foreign_key "configuration_bundles", "projects", on_delete: :cascade
  add_foreign_key "configuration_bundles", "prompt_versions", on_delete: :nullify
  add_foreign_key "configuration_experiment_assignments", "agent_runs", on_delete: :cascade
  add_foreign_key "configuration_experiment_assignments", "configuration_experiment_variants", on_delete: :cascade
  add_foreign_key "configuration_experiment_assignments", "configuration_experiments", on_delete: :cascade
  add_foreign_key "configuration_experiment_variants", "configuration_experiments", on_delete: :cascade
  add_foreign_key "configuration_experiments", "accounts", on_delete: :cascade
  add_foreign_key "configuration_experiments", "configuration_experiment_variants", column: "winner_variant_id", on_delete: :nullify
  add_foreign_key "conflict_repair_scope_evidences", "accounts"
  add_foreign_key "conflict_repair_scope_evidences", "agent_runs"
  add_foreign_key "conflict_repair_scope_evidences", "issues"
  add_foreign_key "conflict_repair_scope_evidences", "projects"
  add_foreign_key "conflict_repair_scope_evidences", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "container_metrics", "agent_runs", on_delete: :cascade
  add_foreign_key "container_pool_entries", "agent_runs", on_delete: :nullify
  add_foreign_key "container_pool_entries", "projects", on_delete: :cascade
  add_foreign_key "context_intake_questions", "projects"
  add_foreign_key "context_intake_responses", "context_intake_responses", column: "parent_response_id"
  add_foreign_key "context_intake_responses", "context_intake_sessions"
  add_foreign_key "context_intake_sessions", "projects"
  add_foreign_key "context_intake_sessions", "users", column: "started_by_id"
  add_foreign_key "coordination_experiment_assignments", "coordination_experiment_variants", on_delete: :cascade
  add_foreign_key "coordination_experiment_assignments", "coordination_experiments", on_delete: :cascade
  add_foreign_key "coordination_experiment_assignments", "issues", on_delete: :nullify
  add_foreign_key "coordination_experiment_assignments", "projects", on_delete: :cascade
  add_foreign_key "coordination_experiment_variants", "coordination_experiments", on_delete: :cascade
  add_foreign_key "coordination_experiments", "accounts", on_delete: :cascade
  add_foreign_key "coordination_experiments", "coordination_experiment_variants", column: "winner_variant_id", on_delete: :nullify
  add_foreign_key "coordination_policies", "accounts", on_delete: :cascade
  add_foreign_key "coordination_policies", "coordination_policy_versions", column: "current_version_id", on_delete: :nullify
  add_foreign_key "coordination_policies", "projects", on_delete: :cascade
  add_foreign_key "coordination_policy_versions", "coordination_policies", on_delete: :cascade
  add_foreign_key "cost_budgets", "projects", on_delete: :cascade
  add_foreign_key "decision_record_links", "decision_records", on_delete: :cascade
  add_foreign_key "decision_records", "agent_runs", on_delete: :nullify
  add_foreign_key "decision_records", "decision_records", column: "superseded_by_id", on_delete: :nullify
  add_foreign_key "decision_records", "issues", on_delete: :nullify
  add_foreign_key "decision_records", "projects", on_delete: :cascade
  add_foreign_key "decomposition_decisions", "issues", on_delete: :cascade
  add_foreign_key "decomposition_decisions", "projects", on_delete: :cascade
  add_foreign_key "dependabot_alert_coverages", "accounts"
  add_foreign_key "dependabot_alert_coverages", "projects"
  add_foreign_key "dependabot_alert_coverages", "users", column: "accepted_by_id"
  add_foreign_key "design_amendment_follow_ups", "design_amendments"
  add_foreign_key "design_amendment_follow_ups", "issues"
  add_foreign_key "design_amendment_follow_ups", "users", column: "decided_by_id"
  add_foreign_key "design_amendment_pauses", "design_amendments"
  add_foreign_key "design_amendment_pauses", "issues"
  add_foreign_key "design_amendment_pauses", "users", column: "released_by_id"
  add_foreign_key "design_amendments", "feature_intents"
  add_foreign_key "design_amendments", "projects"
  add_foreign_key "design_amendments", "users", column: "approved_by_id"
  add_foreign_key "design_artifact_associations", "accounts", on_delete: :cascade
  add_foreign_key "design_artifact_associations", "projects", on_delete: :cascade
  add_foreign_key "design_artifact_findings", "accounts", on_delete: :cascade
  add_foreign_key "design_artifact_findings", "issues", column: "resolution_issue_id"
  add_foreign_key "design_artifact_findings", "projects", on_delete: :cascade
  add_foreign_key "design_artifact_findings", "users", column: "resolution_actor_id"
  add_foreign_key "design_delivery_authorizations", "accounts"
  add_foreign_key "design_delivery_authorizations", "issues"
  add_foreign_key "design_delivery_authorizations", "issues", column: "pull_request_id"
  add_foreign_key "design_delivery_authorizations", "projects"
  add_foreign_key "design_delivery_authorizations", "users", column: "authorized_by_id", on_delete: :nullify
  add_foreign_key "dispatch_circuit_breakers", "accounts"
  add_foreign_key "dispatch_circuit_breakers", "agent_runs", column: "last_probe_run_id", on_delete: :nullify
  add_foreign_key "docker_hosts", "accounts"
  add_foreign_key "egress_allowlist_entries", "accounts", on_delete: :cascade
  add_foreign_key "egress_allowlist_entries", "projects", on_delete: :cascade
  add_foreign_key "egress_allowlist_entries", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "egress_security_events", "accounts", on_delete: :cascade
  add_foreign_key "egress_security_events", "agent_runs", on_delete: :cascade
  add_foreign_key "egress_security_events", "egress_allowlist_entries", on_delete: :nullify
  add_foreign_key "egress_security_events", "projects", on_delete: :cascade
  add_foreign_key "exception_incidents", "accounts"
  add_foreign_key "exception_incidents", "projects"
  add_foreign_key "exception_incidents", "projects", column: "filing_project_id", on_delete: :nullify
  add_foreign_key "execution_audit_events", "accounts"
  add_foreign_key "execution_audit_events", "agent_runs", on_delete: :nullify
  add_foreign_key "execution_audit_events", "apple_verification_attempts", on_delete: :nullify
  add_foreign_key "execution_audit_events", "projects", on_delete: :nullify
  add_foreign_key "execution_controls", "accounts"
  add_foreign_key "execution_controls", "docker_hosts"
  add_foreign_key "execution_controls", "projects"
  add_foreign_key "execution_controls", "runners"
  add_foreign_key "execution_reservations", "accounts"
  add_foreign_key "execution_reservations", "agent_runs", column: ["agent_run_id", "project_id"], primary_key: ["id", "project_id"], name: "fk_execution_reservations_agent_scope", on_delete: :restrict
  add_foreign_key "execution_reservations", "projects", column: ["project_id", "account_id"], primary_key: ["id", "account_id"], name: "fk_execution_reservations_project_scope", on_delete: :restrict
  add_foreign_key "execution_reservations", "review_dependency_builds", column: ["review_dependency_build_id", "project_id", "account_id"], primary_key: ["id", "project_id", "account_id"], name: "fk_execution_reservations_image_scope", on_delete: :restrict
  add_foreign_key "execution_reservations", "users", on_delete: :nullify
  add_foreign_key "execution_resource_cleanups", "accounts", on_delete: :nullify
  add_foreign_key "execution_resource_cleanups", "agent_runs", on_delete: :nullify
  add_foreign_key "execution_resource_cleanups", "projects", on_delete: :nullify
  add_foreign_key "execution_resource_cleanups", "provisioning_intents", on_delete: :nullify
  add_foreign_key "execution_resource_ledger_entries", "accounts", on_delete: :cascade
  add_foreign_key "execution_resource_ledger_entries", "agent_runs", on_delete: :nullify
  add_foreign_key "execution_resource_ledger_entries", "apple_verification_attempts", on_delete: :nullify
  add_foreign_key "execution_resource_ledger_entries", "projects", on_delete: :nullify
  add_foreign_key "execution_resources", "accounts", on_delete: :nullify
  add_foreign_key "execution_resources", "agent_runs", on_delete: :nullify
  add_foreign_key "execution_resources", "projects", on_delete: :nullify
  add_foreign_key "execution_usages", "agent_runs", on_delete: :cascade
  add_foreign_key "explicit_preferences", "accounts", on_delete: :cascade
  add_foreign_key "explicit_preferences", "chat_sessions", on_delete: :nullify
  add_foreign_key "explicit_preferences", "feature_intents", on_delete: :cascade
  add_foreign_key "explicit_preferences", "projects", on_delete: :cascade
  add_foreign_key "explicit_preferences", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "explicit_preferences", "users", on_delete: :cascade
  add_foreign_key "external_connector_events", "accounts"
  add_foreign_key "external_connector_events", "projects"
  add_foreign_key "facet_confidence_evaluation_label_revisions", "facet_confidence_evaluation_labels"
  add_foreign_key "facet_confidence_evaluation_label_revisions", "users", column: "recorded_by_id"
  add_foreign_key "facet_confidence_evaluation_labels", "facet_confidence_evaluations"
  add_foreign_key "facet_confidence_evaluation_labels", "users", column: "recorded_by_id"
  add_foreign_key "facet_confidence_evaluations", "issues"
  add_foreign_key "facet_confidence_evaluations", "issues", column: "collection_issue_id"
  add_foreign_key "facet_confidence_evaluations", "projects"
  add_foreign_key "facet_confidence_evaluations", "users", column: "created_by_id"
  add_foreign_key "failure_classifications", "agent_runs", on_delete: :cascade
  add_foreign_key "failure_classifications", "projects", on_delete: :cascade
  add_foreign_key "feature_intent_approval_revisions", "feature_intents"
  add_foreign_key "feature_intent_approval_revisions", "users", column: "approved_by_id"
  add_foreign_key "feature_intent_completions", "feature_intents"
  add_foreign_key "feature_intent_completions", "issues", column: "completion_issue_id"
  add_foreign_key "feature_intent_decisions", "agent_runs", column: "source_agent_run_id"
  add_foreign_key "feature_intent_decisions", "feature_intents"
  add_foreign_key "feature_intent_decisions", "users", column: "resolved_by_id"
  add_foreign_key "feature_intent_design_prs", "feature_intents"
  add_foreign_key "feature_intent_facet_assessments", "accounts", on_delete: :cascade
  add_foreign_key "feature_intent_facet_assessments", "feature_intent_facet_directions", on_delete: :cascade
  add_foreign_key "feature_intent_facet_directions", "accounts", on_delete: :cascade
  add_foreign_key "feature_intent_facet_directions", "feature_intent_facets", on_delete: :cascade
  add_foreign_key "feature_intent_facet_evidence", "accounts", on_delete: :cascade
  add_foreign_key "feature_intent_facet_evidence", "feature_intent_decisions", on_delete: :nullify
  add_foreign_key "feature_intent_facet_evidence", "feature_intent_facet_directions", on_delete: :nullify
  add_foreign_key "feature_intent_facet_evidence", "feature_intent_facet_evidence", column: "superseded_by_id", on_delete: :nullify
  add_foreign_key "feature_intent_facet_evidence", "feature_intent_facets", on_delete: :cascade
  add_foreign_key "feature_intent_facet_evidence", "users", column: "actor_id", on_delete: :nullify
  add_foreign_key "feature_intent_facets", "accounts", on_delete: :cascade
  add_foreign_key "feature_intent_facets", "feature_intent_decisions", on_delete: :nullify
  add_foreign_key "feature_intent_facets", "feature_intents", on_delete: :cascade
  add_foreign_key "feature_intent_facets", "issues", on_delete: :cascade
  add_foreign_key "feature_intent_forward_work_items", "feature_intent_completions"
  add_foreign_key "feature_intent_forward_work_items", "issues", column: "affected_issue_id"
  add_foreign_key "feature_intent_forward_work_items", "issues", column: "follow_up_issue_id"
  add_foreign_key "feature_intent_issue_dependencies", "feature_intent_issues", column: "depends_on_feature_intent_issue_id", on_delete: :cascade
  add_foreign_key "feature_intent_issue_dependencies", "feature_intent_issues", on_delete: :cascade
  add_foreign_key "feature_intent_issue_prerequisite_mappings", "accounts", on_delete: :cascade
  add_foreign_key "feature_intent_issue_prerequisite_mappings", "feature_intent_issues", on_delete: :cascade
  add_foreign_key "feature_intent_issue_prerequisites", "accounts", on_delete: :cascade
  add_foreign_key "feature_intent_issue_prerequisites", "feature_intent_facet_directions", on_delete: :restrict
  add_foreign_key "feature_intent_issue_prerequisites", "feature_intent_facets", on_delete: :restrict
  add_foreign_key "feature_intent_issue_prerequisites", "feature_intent_issue_prerequisite_mappings", on_delete: :cascade
  add_foreign_key "feature_intent_issue_publications", "feature_intents"
  add_foreign_key "feature_intent_issues", "feature_intents"
  add_foreign_key "feature_intent_issues", "issues"
  add_foreign_key "feature_intents", "projects"
  add_foreign_key "feature_intents", "users", column: "approved_by_id"
  add_foreign_key "feature_intents", "users", column: "cancelled_by_id"
  add_foreign_key "github_installations", "accounts"
  add_foreign_key "github_tokens", "accounts"
  add_foreign_key "github_tokens", "users", column: "created_by_id"
  add_foreign_key "inbox_history_events", "accounts"
  add_foreign_key "inbox_history_events", "projects"
  add_foreign_key "inbox_removals", "projects"
  add_foreign_key "inbox_removals", "users"
  add_foreign_key "inbox_request_ownerships", "projects"
  add_foreign_key "integration_credentials", "accounts"
  add_foreign_key "integration_credentials", "users", column: "created_by_id"
  add_foreign_key "intent_conformance_decisions", "intent_conformance_verdicts", column: "verdict_id"
  add_foreign_key "intent_conformance_decisions", "issues"
  add_foreign_key "intent_conformance_decisions", "users", column: "actor_id"
  add_foreign_key "intent_conformance_resolutions", "design_amendments"
  add_foreign_key "intent_conformance_resolutions", "issues"
  add_foreign_key "intent_conformance_resolutions", "projects"
  add_foreign_key "intent_conformance_resolutions", "users", column: "resolved_by_id"
  add_foreign_key "intent_conformance_review_schedules", "issues"
  add_foreign_key "intent_conformance_review_schedules", "projects"
  add_foreign_key "intent_conformance_shadow_evaluation_labels", "intent_conformance_shadow_evaluations", column: "shadow_evaluation_id"
  add_foreign_key "intent_conformance_shadow_evaluation_labels", "users", column: "recorded_by_id"
  add_foreign_key "intent_conformance_shadow_evaluation_labels", "users", column: "revised_by_id"
  add_foreign_key "intent_conformance_shadow_evaluation_runs", "intent_conformance_shadow_evaluations", column: "shadow_evaluation_id"
  add_foreign_key "intent_conformance_shadow_evaluations", "projects"
  add_foreign_key "intent_conformance_shadow_evaluations", "users", column: "created_by_id"
  add_foreign_key "intent_conformance_shadow_evaluations", "users", column: "solo_maintainer_id"
  add_foreign_key "intent_conformance_verdicts", "agent_runs", column: "reviewer_run_id"
  add_foreign_key "intent_conformance_verdicts", "issues"
  add_foreign_key "intent_conformance_verdicts", "projects"
  add_foreign_key "issue_continuation_requests", "issues"
  add_foreign_key "issue_continuation_requests", "projects"
  add_foreign_key "issue_continuation_requests", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "issue_dependencies", "issues", column: "depends_on_issue_id", on_delete: :cascade
  add_foreign_key "issue_dependencies", "issues", on_delete: :cascade
  add_foreign_key "issue_merge_subscriptions", "issues"
  add_foreign_key "issue_merge_subscriptions", "users"
  add_foreign_key "issues", "issues", column: "parent_issue_id"
  add_foreign_key "issues", "projects"
  add_foreign_key "issues", "users", column: "closeout_resolved_by_id", validate: false
  add_foreign_key "issues", "users", column: "reopened_by_id"
  add_foreign_key "knowledge_artifacts", "collector_runs", on_delete: :cascade
  add_foreign_key "knowledge_artifacts", "projects"
  add_foreign_key "knowledge_audit_events", "projects", on_delete: :cascade
  add_foreign_key "knowledge_chunks", "knowledge_artifacts", on_delete: :cascade
  add_foreign_key "knowledge_chunks", "projects"
  add_foreign_key "knowledge_links", "knowledge_chunks", column: "source_chunk_id", on_delete: :cascade
  add_foreign_key "knowledge_links", "knowledge_chunks", column: "target_chunk_id", on_delete: :cascade
  add_foreign_key "knowledge_recommendations", "projects", on_delete: :cascade
  add_foreign_key "knowledge_runs", "projects", on_delete: :cascade
  add_foreign_key "knowledge_usage_stats", "agent_runs", on_delete: :cascade
  add_foreign_key "knowledge_usage_stats", "projects", on_delete: :cascade
  add_foreign_key "layered_verification_check_results", "agent_runs"
  add_foreign_key "layered_verification_check_results", "layered_verification_correspondence_claims", column: "correspondence_claim_id", on_delete: :cascade
  add_foreign_key "layered_verification_check_results", "layered_verification_obligations", column: "obligation_id", on_delete: :cascade
  add_foreign_key "layered_verification_correspondence_claims", "layered_verification_obligations", column: "obligation_id", on_delete: :cascade
  add_foreign_key "layered_verification_findings", "agent_runs", on_delete: :cascade
  add_foreign_key "layered_verification_findings", "layered_verification_obligations", column: "obligation_id", on_delete: :cascade
  add_foreign_key "layered_verification_findings", "projects", on_delete: :cascade
  add_foreign_key "layered_verification_obligations", "change_intents", on_delete: :nullify
  add_foreign_key "layered_verification_obligations", "layered_verification_obligations", column: "superseded_by_id", on_delete: :nullify
  add_foreign_key "layered_verification_obligations", "projects", on_delete: :cascade
  add_foreign_key "layered_verification_review_approvals", "layered_verification_review_packages", column: "package_id", on_delete: :cascade
  add_foreign_key "layered_verification_review_approvals", "users", column: "approved_by_id", on_delete: :restrict
  add_foreign_key "layered_verification_review_packages", "agent_runs", on_delete: :cascade
  add_foreign_key "layered_verification_review_packages", "projects", on_delete: :cascade
  add_foreign_key "linear_tokens", "accounts"
  add_foreign_key "linear_tokens", "users", column: "created_by_id"
  add_foreign_key "llm_model_aliases", "llm_models", on_delete: :cascade
  add_foreign_key "llm_model_prices", "llm_models", on_delete: :cascade
  add_foreign_key "llm_models", "llm_models", column: "free_variant_of_id"
  add_foreign_key "llm_output_metrics", "accounts", on_delete: :cascade
  add_foreign_key "llm_output_metrics", "projects", on_delete: :cascade
  add_foreign_key "llm_output_metrics", "prompt_versions", on_delete: :nullify
  add_foreign_key "login_sessions", "accounts"
  add_foreign_key "login_sessions", "integration_credentials"
  add_foreign_key "login_sessions", "runner_credentials"
  add_foreign_key "login_sessions", "users", column: "created_by_id"
  add_foreign_key "main_ci_states", "accounts"
  add_foreign_key "main_ci_states", "agent_runs", column: "repair_run_id"
  add_foreign_key "main_ci_states", "projects"
  add_foreign_key "maintenance_finding_occurrences", "accounts", on_delete: :cascade
  add_foreign_key "maintenance_finding_occurrences", "maintenance_findings", on_delete: :cascade
  add_foreign_key "maintenance_finding_occurrences", "maintenance_reports", on_delete: :cascade
  add_foreign_key "maintenance_findings", "accounts", on_delete: :cascade
  add_foreign_key "maintenance_findings", "projects", on_delete: :cascade
  add_foreign_key "maintenance_reports", "accounts", on_delete: :cascade
  add_foreign_key "maintenance_reports", "agent_runs", on_delete: :cascade
  add_foreign_key "maintenance_reports", "projects", on_delete: :cascade
  add_foreign_key "marketplace_entries", "accounts"
  add_foreign_key "marketplace_entries", "marketplace_entry_versions", column: "current_version_id", on_delete: :nullify
  add_foreign_key "marketplace_entry_rules", "marketplace_entries"
  add_foreign_key "marketplace_entry_versions", "marketplace_entries"
  add_foreign_key "mcp_server_definitions", "accounts"
  add_foreign_key "model_availability_checks", "accounts"
  add_foreign_key "model_availability_checks", "llm_models"
  add_foreign_key "model_benchmark_results", "llm_models", on_delete: :cascade
  add_foreign_key "model_benchmark_results", "users", column: "reviewed_by_id", on_delete: :nullify
  add_foreign_key "model_selections", "agent_runs", on_delete: :cascade
  add_foreign_key "model_selections", "llm_models"
  add_foreign_key "notification_rule_states", "accounts"
  add_foreign_key "notifications", "accounts"
  add_foreign_key "notifications", "users", on_delete: :nullify
  add_foreign_key "onboarding_steps", "accounts"
  add_foreign_key "orchestration_decisions", "agent_runs", on_delete: :nullify
  add_foreign_key "orchestration_decisions", "projects", on_delete: :cascade
  add_foreign_key "orchestration_decisions", "strategy_versions", on_delete: :nullify
  add_foreign_key "orchestration_strategies", "accounts"
  add_foreign_key "outcome_feedback_histories", "accounts", on_delete: :cascade
  add_foreign_key "outcome_feedback_histories", "outcome_feedbacks", column: ["outcome_feedback_id", "project_id", "account_id"], primary_key: ["id", "project_id", "account_id"], name: "fk_outcome_feedback_history_scope", deferrable: :deferred
  add_foreign_key "outcome_feedback_histories", "outcome_feedbacks", name: "fk_outcome_feedback_history_cascade", on_delete: :cascade
  add_foreign_key "outcome_feedback_histories", "projects", on_delete: :cascade
  add_foreign_key "outcome_feedback_histories", "users", column: "actor_id", on_delete: :restrict
  add_foreign_key "outcome_feedback_histories", "users", column: ["actor_id", "account_id"], primary_key: ["id", "account_id"], name: "fk_outcome_feedback_actor_scope", deferrable: :deferred
  add_foreign_key "outcome_feedbacks", "accounts", on_delete: :cascade
  add_foreign_key "outcome_feedbacks", "feature_intents", column: ["feature_intent_id", "project_id"], primary_key: ["id", "project_id"], name: "fk_outcome_feedback_feature_scope", deferrable: :deferred
  add_foreign_key "outcome_feedbacks", "feature_intents", on_delete: :nullify
  add_foreign_key "outcome_feedbacks", "projects", column: ["project_id", "account_id"], primary_key: ["id", "account_id"], name: "fk_outcome_feedback_project_scope", deferrable: :deferred
  add_foreign_key "outcome_feedbacks", "projects", on_delete: :cascade
  add_foreign_key "outcome_feedbacks", "users", column: "author_id", on_delete: :restrict
  add_foreign_key "outcome_feedbacks", "users", column: ["author_id", "account_id"], primary_key: ["id", "account_id"], name: "fk_outcome_feedback_author_scope", deferrable: :deferred
  add_foreign_key "page_load_measurements", "accounts", on_delete: :cascade
  add_foreign_key "page_load_measurements", "agent_runs", on_delete: :nullify
  add_foreign_key "page_load_measurements", "projects", on_delete: :cascade
  add_foreign_key "page_load_regression_findings", "accounts", on_delete: :cascade
  add_foreign_key "page_load_regression_findings", "agent_runs", on_delete: :nullify
  add_foreign_key "page_load_regression_findings", "projects", on_delete: :cascade
  add_foreign_key "partial_closeout_projection_entries", "issues", on_delete: :cascade
  add_foreign_key "partial_closeout_projection_entries", "projects", on_delete: :cascade
  add_foreign_key "partial_closeout_projections", "projects"
  add_foreign_key "pending_install_claims", "accounts"
  add_foreign_key "personal_access_tokens", "accounts"
  add_foreign_key "personal_access_tokens", "users"
  add_foreign_key "pghero_overview_findings", "pghero_overview_repairs", column: "repair_id"
  add_foreign_key "pghero_overview_findings", "projects"
  add_foreign_key "pghero_overview_repairs", "projects"
  add_foreign_key "pghero_query_stats", "pghero_queries", column: "query_id"
  add_foreign_key "pr_templates", "accounts", on_delete: :cascade
  add_foreign_key "pr_templates", "projects", on_delete: :cascade
  add_foreign_key "pr_templates", "users", on_delete: :cascade
  add_foreign_key "pre_commit_requirements", "accounts", on_delete: :cascade
  add_foreign_key "pre_commit_requirements", "projects", on_delete: :cascade
  add_foreign_key "pre_commit_requirements", "users", on_delete: :cascade
  add_foreign_key "preview_provision_states", "agent_runs", on_delete: :cascade
  add_foreign_key "preview_sessions", "accounts", on_delete: :cascade
  add_foreign_key "preview_sessions", "agent_runs"
  add_foreign_key "preview_sessions", "projects"
  add_foreign_key "preview_sessions", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "project_baselines", "projects"
  add_foreign_key "project_convention_detections", "project_versions"
  add_foreign_key "project_convention_detections", "projects"
  add_foreign_key "project_convention_overrides", "projects"
  add_foreign_key "project_convention_recommendations", "projects"
  add_foreign_key "project_convention_recommendations", "users", column: "applied_by_id"
  add_foreign_key "project_convention_recommendations", "users", column: "dismissed_by_id"
  add_foreign_key "project_delegation_intent_checkpoints", "feature_intents"
  add_foreign_key "project_delegation_intent_settlements", "project_delegation_intent_checkpoints", column: "intent_checkpoint_id"
  add_foreign_key "project_delegation_intent_settlements", "users", column: "settled_by_id"
  add_foreign_key "project_delegation_postures", "accounts"
  add_foreign_key "project_delegation_postures", "projects"
  add_foreign_key "project_delegation_postures", "users", column: "selected_by_id"
  add_foreign_key "project_mcp_servers", "mcp_server_definitions"
  add_foreign_key "project_mcp_servers", "projects"
  add_foreign_key "project_memberships", "projects"
  add_foreign_key "project_memberships", "users"
  add_foreign_key "project_publication_tokens", "accounts", on_delete: :cascade
  add_foreign_key "project_publication_tokens", "projects", on_delete: :cascade
  add_foreign_key "project_publication_tokens", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "project_service_containers", "projects", on_delete: :cascade
  add_foreign_key "project_service_containers", "service_containers", on_delete: :cascade
  add_foreign_key "project_versions", "projects"
  add_foreign_key "projects", "accounts"
  add_foreign_key "projects", "github_installations"
  add_foreign_key "projects", "github_tokens"
  add_foreign_key "projects", "github_tokens", column: "git_push_fallback_token_id"
  add_foreign_key "projects", "users", column: "created_by_id"
  add_foreign_key "prompt_versions", "prompt_versions", column: "parent_version_id", on_delete: :nullify
  add_foreign_key "prompt_versions", "prompts", on_delete: :cascade
  add_foreign_key "prompt_versions", "users", column: "created_by_user_id", on_delete: :nullify
  add_foreign_key "prompt_versions", "users", column: "reviewed_by_user_id", on_delete: :nullify
  add_foreign_key "prompts", "accounts", on_delete: :cascade
  add_foreign_key "prompts", "projects", on_delete: :cascade
  add_foreign_key "prompts", "prompt_versions", column: "current_version_id", on_delete: :nullify
  add_foreign_key "provider_api_keys", "users", on_delete: :cascade
  add_foreign_key "provider_identity_mappings", "accounts"
  add_foreign_key "provider_identity_mappings", "users"
  add_foreign_key "provider_identity_mappings", "users", column: "created_by_id"
  add_foreign_key "provisioning_intents", "accounts"
  add_foreign_key "provisioning_intents", "agent_runs"
  add_foreign_key "provisioning_intents", "projects"
  add_foreign_key "pull_request_implementation_links", "issues"
  add_foreign_key "pull_request_implementation_links", "issues", column: "pull_request_id"
  add_foreign_key "quality_gate_events", "projects"
  add_foreign_key "quality_gate_events", "quality_metrics"
  add_foreign_key "quality_gate_events", "quality_thresholds"
  add_foreign_key "quality_metrics", "agent_runs", on_delete: :cascade
  add_foreign_key "quality_metrics", "prompt_versions", on_delete: :nullify
  add_foreign_key "quality_pause_events", "agent_runs"
  add_foreign_key "quality_pause_events", "projects"
  add_foreign_key "quality_recovery_actions", "agent_runs", on_delete: :nullify
  add_foreign_key "quality_recovery_actions", "projects", on_delete: :cascade
  add_foreign_key "quality_recovery_actions", "prompt_versions", on_delete: :nullify
  add_foreign_key "quality_thresholds", "accounts"
  add_foreign_key "quality_thresholds", "projects"
  add_foreign_key "remediation_decisions", "accounts"
  add_foreign_key "remediation_decisions", "users", column: "applied_by_id"
  add_foreign_key "review_dependency_builds", "accounts"
  add_foreign_key "review_dependency_builds", "agent_images"
  add_foreign_key "review_dependency_builds", "projects"
  add_foreign_key "review_dependency_builds", "users", on_delete: :nullify
  add_foreign_key "roi_benchmarks", "projects", on_delete: :cascade
  add_foreign_key "runner_auth_attempts", "accounts"
  add_foreign_key "runner_auth_attempts", "agent_runs", on_delete: :nullify
  add_foreign_key "runner_auth_attempts", "projects", on_delete: :cascade
  add_foreign_key "runner_auth_attempts", "runner_credentials", on_delete: :nullify
  add_foreign_key "runner_auth_materializations", "accounts"
  add_foreign_key "runner_auth_materializations", "agent_runs", on_delete: :cascade
  add_foreign_key "runner_auth_materializations", "projects", on_delete: :cascade
  add_foreign_key "runner_auth_materializations", "runner_credentials", on_delete: :nullify
  add_foreign_key "runner_credentials", "accounts"
  add_foreign_key "runner_credentials", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "runner_states", "users", on_delete: :cascade
  add_foreign_key "runners", "integration_credentials", on_delete: :restrict
  add_foreign_key "runners", "provider_api_keys", on_delete: :restrict
  add_foreign_key "runners", "users", on_delete: :cascade
  add_foreign_key "scaling_experiment_assignments", "issues", on_delete: :nullify
  add_foreign_key "scaling_experiment_assignments", "projects", on_delete: :cascade
  add_foreign_key "scaling_experiment_assignments", "scaling_experiments", on_delete: :cascade
  add_foreign_key "scaling_experiment_assignments", "scaling_observations", on_delete: :nullify
  add_foreign_key "scaling_experiments", "projects", on_delete: :cascade
  add_foreign_key "scaling_observations", "issues", on_delete: :nullify
  add_foreign_key "scaling_observations", "projects", on_delete: :cascade
  add_foreign_key "service_container_metrics", "service_containers", on_delete: :cascade
  add_foreign_key "service_containers", "accounts"
  add_foreign_key "service_containers", "service_containers", column: ["account_id", "source_service_container_id"], primary_key: ["account_id", "id"], name: "fk_service_containers_runtime_source"
  add_foreign_key "shared_delivery_evidence_associations", "accounts"
  add_foreign_key "shared_delivery_evidence_associations", "issues"
  add_foreign_key "shared_delivery_evidence_associations", "issues", column: "pull_request_id"
  add_foreign_key "shared_delivery_evidence_associations", "projects"
  add_foreign_key "shared_delivery_evidence_associations", "users", column: "authorized_by_id", on_delete: :nullify
  add_foreign_key "staged_closeout_enrollments", "accounts"
  add_foreign_key "staged_closeout_enrollments", "projects"
  add_foreign_key "staged_closeout_enrollments", "users", column: "reviewed_by_id"
  add_foreign_key "staged_closeout_mappings", "accounts"
  add_foreign_key "staged_closeout_mappings", "issues"
  add_foreign_key "staged_closeout_mappings", "projects"
  add_foreign_key "staged_closeout_mappings", "staged_closeout_enrollments"
  add_foreign_key "staged_closeout_mappings", "users", column: "invalidated_by_id"
  add_foreign_key "staged_closeout_mappings", "users", column: "reviewed_by_id"
  add_foreign_key "staged_closeout_policy_amendments", "accounts"
  add_foreign_key "staged_closeout_policy_amendments", "projects"
  add_foreign_key "staged_closeout_policy_amendments", "staged_closeout_mappings"
  add_foreign_key "staged_closeout_policy_amendments", "users", column: "reviewed_by_id"
  add_foreign_key "strategies", "accounts", on_delete: :cascade
  add_foreign_key "strategies", "projects", on_delete: :cascade
  add_foreign_key "strategies", "strategy_versions", column: "current_version_id", on_delete: :nullify
  add_foreign_key "strategy_experiment_assignments", "agent_runs", on_delete: :cascade
  add_foreign_key "strategy_experiment_assignments", "strategy_experiment_variants", on_delete: :cascade
  add_foreign_key "strategy_experiment_assignments", "strategy_experiments", on_delete: :cascade
  add_foreign_key "strategy_experiment_variants", "strategy_experiments", on_delete: :cascade
  add_foreign_key "strategy_experiments", "accounts", on_delete: :cascade
  add_foreign_key "strategy_experiments", "strategy_experiment_variants", column: "winner_variant_id", on_delete: :nullify
  add_foreign_key "strategy_versions", "strategies", on_delete: :cascade
  add_foreign_key "strategy_versions", "strategy_versions", column: "parent_version_id", on_delete: :nullify
  add_foreign_key "strategy_versions", "users", column: "created_by_user_id", on_delete: :nullify
  add_foreign_key "strategy_versions", "users", column: "promoted_by_user_id", on_delete: :nullify
  add_foreign_key "style_guide_ab_test_assignments", "agent_runs", on_delete: :cascade
  add_foreign_key "style_guide_ab_test_assignments", "style_guide_ab_test_variants", on_delete: :cascade
  add_foreign_key "style_guide_ab_test_assignments", "style_guide_ab_tests", on_delete: :cascade
  add_foreign_key "style_guide_ab_test_variants", "style_guide_ab_tests", on_delete: :cascade
  add_foreign_key "style_guide_ab_test_variants", "style_guide_versions", on_delete: :restrict
  add_foreign_key "style_guide_ab_tests", "accounts", on_delete: :cascade
  add_foreign_key "style_guide_ab_tests", "style_guide_versions", column: "control_version_id", on_delete: :restrict
  add_foreign_key "style_guide_ab_tests", "style_guides", on_delete: :cascade
  add_foreign_key "style_guide_run_exposures", "agent_runs", on_delete: :cascade
  add_foreign_key "style_guide_run_exposures", "style_guide_ab_test_assignments", on_delete: :nullify
  add_foreign_key "style_guide_run_exposures", "style_guide_versions", on_delete: :restrict
  add_foreign_key "style_guide_run_exposures", "style_guides", on_delete: :nullify
  add_foreign_key "style_guide_versions", "style_guide_versions", column: "parent_version_id", on_delete: :nullify
  add_foreign_key "style_guide_versions", "style_guides", on_delete: :cascade
  add_foreign_key "style_guide_versions", "users", column: "created_by_user_id", on_delete: :nullify
  add_foreign_key "style_guide_versions", "users", column: "reviewed_by_user_id", on_delete: :nullify
  add_foreign_key "style_guides", "accounts", on_delete: :cascade
  add_foreign_key "style_guides", "projects", on_delete: :cascade
  add_foreign_key "style_guides", "style_guide_versions", column: "current_version_id", on_delete: :nullify
  add_foreign_key "supervisor_incident_audits", "accounts"
  add_foreign_key "supervisor_incident_audits", "supervisor_incidents"
  add_foreign_key "supervisor_incidents", "accounts"
  add_foreign_key "supervisor_incidents", "supervisor_snapshots"
  add_foreign_key "supervisor_snapshots", "accounts"
  add_foreign_key "tenant_settings", "accounts"
  add_foreign_key "time_limit_recovery_grants", "accounts"
  add_foreign_key "time_limit_recovery_grants", "agent_runs"
  add_foreign_key "time_limit_recovery_grants", "agent_runs", column: "successor_agent_run_id"
  add_foreign_key "time_limit_recovery_grants", "issues"
  add_foreign_key "time_limit_recovery_grants", "projects"
  add_foreign_key "time_limit_recovery_grants", "users", column: "granted_by_id"
  add_foreign_key "token_usages", "agent_runs", on_delete: :cascade
  add_foreign_key "token_usages", "chat_sessions", on_delete: :cascade
  add_foreign_key "token_usages", "knowledge_runs", on_delete: :cascade
  add_foreign_key "tracker_configurations", "integration_credentials"
  add_foreign_key "tracker_configurations", "linear_tokens"
  add_foreign_key "tracker_configurations", "users", column: "created_by_id"
  add_foreign_key "trusted_measurement_attempts", "accounts"
  add_foreign_key "trusted_measurement_attempts", "issues"
  add_foreign_key "trusted_measurement_attempts", "projects"
  add_foreign_key "trusted_provider_identities", "accounts"
  add_foreign_key "trusted_provider_identities", "projects"
  add_foreign_key "trusted_provider_identities", "users", column: "created_by_id"
  add_foreign_key "user_settings", "provider_api_keys", column: "kb_chat_provider_api_key_id", on_delete: :restrict
  add_foreign_key "user_settings", "provider_api_keys", column: "kb_embedding_provider_api_key_id", on_delete: :restrict
  add_foreign_key "user_settings", "users"
  add_foreign_key "users", "accounts"
  add_foreign_key "work_item_assignment_overrides", "accounts"
  add_foreign_key "work_item_assignment_overrides", "users", column: "actor_id"
  add_foreign_key "work_item_assignment_overrides", "work_items"
  add_foreign_key "work_item_assignments", "accounts"
  add_foreign_key "work_item_assignments", "projects"
  add_foreign_key "work_item_assignments", "users", column: "assigned_by_id"
  add_foreign_key "work_item_assignments", "work_item_project_mappings"
  add_foreign_key "work_item_assignments", "work_items"
  add_foreign_key "work_item_continuation_grants", "issues"
  add_foreign_key "work_item_continuation_grants", "projects"
  add_foreign_key "work_item_continuation_grants", "users", column: "created_by_id"
  add_foreign_key "work_item_continuation_grants", "users", column: "revoked_by_id"
  add_foreign_key "work_item_lifecycle_conflicts", "accounts"
  add_foreign_key "work_item_lifecycle_conflicts", "users", column: "resolved_by_id"
  add_foreign_key "work_item_lifecycle_conflicts", "work_items"
  add_foreign_key "work_item_lifecycle_mappings", "accounts"
  add_foreign_key "work_item_lifecycle_mappings", "projects"
  add_foreign_key "work_item_lifecycle_mappings", "users", column: "created_by_id"
  add_foreign_key "work_item_project_mapping_targets", "projects"
  add_foreign_key "work_item_project_mapping_targets", "work_item_project_mappings"
  add_foreign_key "work_item_project_mappings", "accounts"
  add_foreign_key "work_item_project_mappings", "projects", column: "default_execution_project_id"
  add_foreign_key "work_item_project_mappings", "tracker_configurations"
  add_foreign_key "work_item_project_mappings", "users", column: "created_by_id"
  add_foreign_key "work_items", "accounts"
  add_foreign_key "work_items", "issues", column: "legacy_issue_id"
  add_foreign_key "work_items", "tracker_configurations"
  add_foreign_key "workflow_states", "projects"
  add_foreign_key "worktrees", "agent_runs", on_delete: :nullify
  add_foreign_key "worktrees", "projects", on_delete: :cascade

  create_function :logidze_capture_exception, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_capture_exception(error_data jsonb)
       RETURNS boolean
       LANGUAGE plpgsql
      AS $function$
        -- version: 1
      BEGIN
        -- Feel free to change this function to change Logidze behavior on exception.
        --
        -- Return `false` to raise exception or `true` to commit record changes.
        --
        -- `error_data` contains:
        --   - returned_sqlstate
        --   - message_text
        --   - pg_exception_detail
        --   - pg_exception_hint
        --   - pg_exception_context
        --   - schema_name
        --   - table_name
        -- Learn more about available keys:
        -- https://www.postgresql.org/docs/9.6/plpgsql-control-structures.html#PLPGSQL-EXCEPTION-DIAGNOSTICS-VALUES
        --

        return false;
      END;
      $function$
  SQL

  create_function :logidze_compact_history, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_compact_history(log_data jsonb, cutoff integer DEFAULT 1)
       RETURNS jsonb
       LANGUAGE plpgsql
      AS $function$
        -- version: 1
        DECLARE
          merged jsonb;
        BEGIN
          LOOP
            merged := jsonb_build_object(
              'ts',
              log_data#>'{h,1,ts}',
              'v',
              log_data#>'{h,1,v}',
              'c',
              (log_data#>'{h,0,c}') || (log_data#>'{h,1,c}')
            );

            IF (log_data#>'{h,1}' ? 'm') THEN
              merged := jsonb_set(merged, ARRAY['m'], log_data#>'{h,1,m}');
            END IF;

            log_data := jsonb_set(
              log_data,
              '{h}',
              jsonb_set(
                log_data->'h',
                '{1}',
                merged
              ) - 0
            );

            cutoff := cutoff - 1;

            EXIT WHEN cutoff <= 0;
          END LOOP;

          return log_data;
        END;
      $function$
  SQL

  create_function :logidze_filter_keys, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_filter_keys(obj jsonb, keys text[], include_columns boolean DEFAULT false)
       RETURNS jsonb
       LANGUAGE plpgsql
      AS $function$
        -- version: 1
        DECLARE
          res jsonb;
          key text;
        BEGIN
          res := '{}';

          IF include_columns THEN
            FOREACH key IN ARRAY keys
            LOOP
              IF obj ? key THEN
                res = jsonb_insert(res, ARRAY[key], obj->key);
              END IF;
            END LOOP;
          ELSE
            res = obj;
            FOREACH key IN ARRAY keys
            LOOP
              res = res - key;
            END LOOP;
          END IF;

          RETURN res;
        END;
      $function$
  SQL

  create_function :logidze_logger, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_logger()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
        -- version: 6
        DECLARE
          changes jsonb;
          new_row record;
          old_row record;
          new_json jsonb;
          old_json jsonb;
          version jsonb;
          full_snapshot boolean;
          log_data jsonb;
          new_v integer;
          size integer;
          history_limit integer;
          debounce_time integer;
          current_version integer;
          k text;
          iterator integer;
          item record;
          columns text[];
          include_columns boolean;
          detached_log_data jsonb;
          -- We use `detached_loggable_type` for:
          -- 1. Checking if current implementation is `--detached` (`log_data` is stored in a separated table)
          -- 2. If implementation is `--detached` then we use detached_loggable_type to determine
          --    to which table current `log_data` record belongs
          detached_loggable_type text;
          log_data_table_name text;
          log_data_is_empty boolean;
          log_data_ts_key_data text;
          ts timestamp with time zone;
          ts_column text;
          err_sqlstate text;
          err_message text;
          err_detail text;
          err_hint text;
          err_context text;
          err_table_name text;
          err_schema_name text;
          err_jsonb jsonb;
          err_captured boolean;
        BEGIN
          ts_column := NULLIF(TG_ARGV[1], 'null');
          columns := NULLIF(TG_ARGV[2], 'null');
          include_columns := NULLIF(TG_ARGV[3], 'null');
          detached_loggable_type := NULLIF(TG_ARGV[5], 'null');
          log_data_table_name := NULLIF(TG_ARGV[6], 'null');

          -- getting previous log_data if it exists for detached `log_data` storage variant
          IF detached_loggable_type IS NOT NULL
          THEN
            EXECUTE format(
              'SELECT ldtn.log_data ' ||
              'FROM %I ldtn ' ||
              'WHERE ldtn.loggable_type = $1 ' ||
                'AND ldtn.loggable_id = $2 '  ||
              'LIMIT 1',
              log_data_table_name
            ) USING detached_loggable_type, NEW.id INTO detached_log_data;
          END IF;

          IF detached_loggable_type IS NULL
          THEN
              log_data_is_empty = NEW.log_data is NULL OR NEW.log_data = '{}'::jsonb;
          ELSE
              log_data_is_empty = detached_log_data IS NULL OR detached_log_data = '{}'::jsonb;
          END IF;

          IF log_data_is_empty
          THEN
            IF columns IS NOT NULL THEN
              log_data = logidze_snapshot(to_jsonb(NEW.*), ts_column, columns, include_columns);
            ELSE
              log_data = logidze_snapshot(to_jsonb(NEW.*), ts_column);
            END IF;

            IF log_data#>>'{h, -1, c}' != '{}' THEN
              IF detached_loggable_type IS NULL
              THEN
                NEW.log_data := log_data;
              ELSE
                EXECUTE format(
                  'INSERT INTO %I(log_data, loggable_type, loggable_id) ' ||
                  'VALUES ($1, $2, $3);',
                  log_data_table_name
                ) USING log_data, detached_loggable_type, NEW.id;
              END IF;
            END IF;

          ELSE

            -- The journal is managed separately; do not serialize it as a business value.
            IF detached_loggable_type IS NULL THEN
              new_row := jsonb_populate_record(NEW, '{"log_data":null}'::jsonb);
            ELSE
              new_row := NEW;
            END IF;
            new_json := to_jsonb(new_row);
            IF TG_OP = 'UPDATE' THEN
              IF detached_loggable_type IS NULL THEN
                old_row := jsonb_populate_record(OLD, '{"log_data":null}'::jsonb);
              ELSE
                old_row := OLD;
              END IF;
              old_json := to_jsonb(old_row);
              IF new_json = old_json THEN
                IF detached_loggable_type IS NOT NULL THEN
                  RETURN NEW;
                END IF;
                IF NEW.log_data IS NOT DISTINCT FROM OLD.log_data THEN
                  RETURN NEW;
                END IF;
              END IF;
            END IF;

            history_limit := NULLIF(TG_ARGV[0], 'null');
            debounce_time := NULLIF(TG_ARGV[4], 'null');

            IF detached_loggable_type IS NULL
            THEN
                log_data := NEW.log_data;
            ELSE
                log_data := detached_log_data;
            END IF;

            current_version := (log_data->>'v')::int;

            IF ts_column IS NULL THEN
              ts := statement_timestamp();
            ELSEIF TG_OP = 'UPDATE' THEN
              ts := (new_json ->> ts_column)::timestamp with time zone;
              IF ts IS NULL OR ts = (old_json ->> ts_column)::timestamp with time zone THEN
                ts := statement_timestamp();
              END IF;
            ELSEIF TG_OP = 'INSERT' THEN
              ts := (new_json ->> ts_column)::timestamp with time zone;

              IF detached_loggable_type IS NULL
              THEN
                log_data_ts_key_data = NEW.log_data #>> '{h,-1,ts}';
              ELSE
                log_data_ts_key_data = detached_log_data #>> '{h,-1,ts}';
              END IF;

              IF ts IS NULL OR (extract(epoch from ts) * 1000)::bigint = log_data_ts_key_data::bigint THEN
                  ts := statement_timestamp();
              END IF;
            END IF;

            full_snapshot := (coalesce(current_setting('logidze.full_snapshot', true), '') = 'on') OR (TG_OP = 'INSERT');

            IF current_version < (log_data#>>'{h,-1,v}')::int THEN
              iterator := 0;
              FOR item in SELECT * FROM jsonb_array_elements(log_data->'h')
              LOOP
                IF (item.value->>'v')::int > current_version THEN
                  log_data := jsonb_set(
                    log_data,
                    '{h}',
                    (log_data->'h') - iterator
                  );
                END IF;
                iterator := iterator + 1;
              END LOOP;
            END IF;

            changes := '{}';

            IF full_snapshot THEN
              BEGIN
                changes = hstore_to_jsonb_loose(hstore(new_row));
              EXCEPTION
                WHEN NUMERIC_VALUE_OUT_OF_RANGE THEN
                  changes = row_to_json(new_row)::jsonb;
                  FOR k IN (SELECT key FROM jsonb_each(changes))
                  LOOP
                    IF jsonb_typeof(changes->k) = 'object' THEN
                      changes = jsonb_set(changes, ARRAY[k], to_jsonb(changes->>k));
                    END IF;
                  END LOOP;
              END;
            ELSE
              BEGIN
                changes = hstore_to_jsonb_loose(
                      hstore(new_row) - hstore(old_row)
                  );
              EXCEPTION
                WHEN NUMERIC_VALUE_OUT_OF_RANGE THEN
                  changes = (SELECT
                    COALESCE(json_object_agg(key, value), '{}')::jsonb
                    FROM
                    jsonb_each(row_to_json(new_row)::jsonb)
                    WHERE NOT jsonb_build_object(key, value) <@ row_to_json(old_row)::jsonb);
                  FOR k IN (SELECT key FROM jsonb_each(changes))
                  LOOP
                    IF jsonb_typeof(changes->k) = 'object' THEN
                      changes = jsonb_set(changes, ARRAY[k], to_jsonb(changes->>k));
                    END IF;
                  END LOOP;
              END;
            END IF;

            -- We store `log_data` in a separate table for the `detached` mode
            -- So we remove `log_data` only when we store historic data in the record's origin table
            IF detached_loggable_type IS NULL
            THEN
                changes = changes - 'log_data';
            END IF;

            IF columns IS NOT NULL THEN
              changes = logidze_filter_keys(changes, columns, include_columns);
            END IF;

            IF changes = '{}' THEN
              RETURN NEW; -- pass
            END IF;

            new_v := (log_data#>>'{h,-1,v}')::int + 1;

            size := jsonb_array_length(log_data->'h');
            version := logidze_version(new_v, changes, ts);

            IF (
              debounce_time IS NOT NULL AND
              (version->>'ts')::bigint - (log_data#>'{h,-1,ts}')::text::bigint <= debounce_time
            ) THEN
              -- merge new version with the previous one
              new_v := (log_data#>>'{h,-1,v}')::int;
              version := logidze_version(new_v, (log_data#>'{h,-1,c}')::jsonb || changes, ts);
              -- remove the previous version from log
              log_data := jsonb_set(
                log_data,
                '{h}',
                (log_data->'h') - (size - 1)
              );
            END IF;

            log_data := jsonb_set(
              log_data,
              ARRAY['h', size::text],
              version,
              true
            );

            log_data := jsonb_set(
              log_data,
              '{v}',
              to_jsonb(new_v)
            );

            IF history_limit IS NOT NULL AND history_limit <= size THEN
              log_data := logidze_compact_history(log_data, size - history_limit + 1);
            END IF;

            IF detached_loggable_type IS NULL
            THEN
              NEW.log_data := log_data;
            ELSE
              detached_log_data = log_data;
              EXECUTE format(
                'UPDATE %I ' ||
                'SET log_data = $1 ' ||
                'WHERE %I.loggable_type = $2 ' ||
                'AND %I.loggable_id = $3',
                log_data_table_name,
                log_data_table_name,
                log_data_table_name
              ) USING detached_log_data, detached_loggable_type, NEW.id;
            END IF;
          END IF;

          RETURN NEW; -- result
        EXCEPTION
          WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS err_sqlstate = RETURNED_SQLSTATE,
                                    err_message = MESSAGE_TEXT,
                                    err_detail = PG_EXCEPTION_DETAIL,
                                    err_hint = PG_EXCEPTION_HINT,
                                    err_context = PG_EXCEPTION_CONTEXT,
                                    err_schema_name = SCHEMA_NAME,
                                    err_table_name = TABLE_NAME;
            err_jsonb := jsonb_build_object(
              'returned_sqlstate', err_sqlstate,
              'message_text', err_message,
              'pg_exception_detail', err_detail,
              'pg_exception_hint', err_hint,
              'pg_exception_context', err_context,
              'schema_name', err_schema_name,
              'table_name', err_table_name
            );
            err_captured = logidze_capture_exception(err_jsonb);
            IF err_captured THEN
              return NEW;
            ELSE
              RAISE;
            END IF;
        END;
      $function$
  SQL

  create_function :logidze_logger_after, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_logger_after()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
        -- version: 5


        DECLARE
          changes jsonb;
          version jsonb;
          full_snapshot boolean;
          log_data jsonb;
          new_v integer;
          size integer;
          history_limit integer;
          debounce_time integer;
          current_version integer;
          k text;
          iterator integer;
          item record;
          columns text[];
          include_columns boolean;
          detached_log_data jsonb;
          -- We use `detached_loggable_type` for:
          -- 1. Checking if current implementation is `--detached` (`log_data` is stored in a separated table)
          -- 2. If implementation is `--detached` then we use detached_loggable_type to determine
          --    to which table current `log_data` record belongs
          detached_loggable_type text;
          log_data_table_name text;
          log_data_is_empty boolean;
          log_data_ts_key_data text;
          ts timestamp with time zone;
          ts_column text;
          err_sqlstate text;
          err_message text;
          err_detail text;
          err_hint text;
          err_context text;
          err_table_name text;
          err_schema_name text;
          err_jsonb jsonb;
          err_captured boolean;
        BEGIN
          ts_column := NULLIF(TG_ARGV[1], 'null');
          columns := NULLIF(TG_ARGV[2], 'null');
          include_columns := NULLIF(TG_ARGV[3], 'null');
          detached_loggable_type := NULLIF(TG_ARGV[5], 'null');
          log_data_table_name := NULLIF(TG_ARGV[6], 'null');

          -- getting previous log_data if it exists for detached `log_data` storage variant
          IF detached_loggable_type IS NOT NULL
          THEN
            EXECUTE format(
              'SELECT ldtn.log_data ' ||
              'FROM %I ldtn ' ||
              'WHERE ldtn.loggable_type = $1 ' ||
                'AND ldtn.loggable_id = $2 '  ||
              'LIMIT 1',
              log_data_table_name
            ) USING detached_loggable_type, NEW.id INTO detached_log_data;
          END IF;

          IF detached_loggable_type IS NULL
          THEN
              log_data_is_empty = NEW.log_data is NULL OR NEW.log_data = '{}'::jsonb;
          ELSE
              log_data_is_empty = detached_log_data IS NULL OR detached_log_data = '{}'::jsonb;
          END IF;

          IF log_data_is_empty
          THEN
            IF columns IS NOT NULL THEN
              log_data = logidze_snapshot(to_jsonb(NEW.*), ts_column, columns, include_columns);
            ELSE
              log_data = logidze_snapshot(to_jsonb(NEW.*), ts_column);
            END IF;

            IF log_data#>>'{h, -1, c}' != '{}' THEN
              IF detached_loggable_type IS NULL
              THEN
                NEW.log_data := log_data;
              ELSE
                EXECUTE format(
                  'INSERT INTO %I(log_data, loggable_type, loggable_id) ' ||
                  'VALUES ($1, $2, $3);',
                  log_data_table_name
                ) USING log_data, detached_loggable_type, NEW.id;
              END IF;
            END IF;

          ELSE

            IF TG_OP = 'UPDATE' AND (to_jsonb(NEW.*) = to_jsonb(OLD.*)) THEN
              RETURN NULL;
            END IF;

            history_limit := NULLIF(TG_ARGV[0], 'null');
            debounce_time := NULLIF(TG_ARGV[4], 'null');

            IF detached_loggable_type IS NULL
            THEN
                log_data := NEW.log_data;
            ELSE
                log_data := detached_log_data;
            END IF;

            current_version := (log_data->>'v')::int;

            IF ts_column IS NULL THEN
              ts := statement_timestamp();
            ELSEIF TG_OP = 'UPDATE' THEN
              ts := (to_jsonb(NEW.*) ->> ts_column)::timestamp with time zone;
              IF ts IS NULL OR ts = (to_jsonb(OLD.*) ->> ts_column)::timestamp with time zone THEN
                ts := statement_timestamp();
              END IF;
            ELSEIF TG_OP = 'INSERT' THEN
              ts := (to_jsonb(NEW.*) ->> ts_column)::timestamp with time zone;

              IF detached_loggable_type IS NULL
              THEN
                log_data_ts_key_data = NEW.log_data #>> '{h,-1,ts}';
              ELSE
                log_data_ts_key_data = detached_log_data #>> '{h,-1,ts}';
              END IF;

              IF ts IS NULL OR (extract(epoch from ts) * 1000)::bigint = log_data_ts_key_data::bigint THEN
                  ts := statement_timestamp();
              END IF;
            END IF;

            full_snapshot := (coalesce(current_setting('logidze.full_snapshot', true), '') = 'on') OR (TG_OP = 'INSERT');

            IF current_version < (log_data#>>'{h,-1,v}')::int THEN
              iterator := 0;
              FOR item in SELECT * FROM jsonb_array_elements(log_data->'h')
              LOOP
                IF (item.value->>'v')::int > current_version THEN
                  log_data := jsonb_set(
                    log_data,
                    '{h}',
                    (log_data->'h') - iterator
                  );
                END IF;
                iterator := iterator + 1;
              END LOOP;
            END IF;

            changes := '{}';

            IF full_snapshot THEN
              BEGIN
                changes = hstore_to_jsonb_loose(hstore(NEW.*));
              EXCEPTION
                WHEN NUMERIC_VALUE_OUT_OF_RANGE THEN
                  changes = row_to_json(NEW.*)::jsonb;
                  FOR k IN (SELECT key FROM jsonb_each(changes))
                  LOOP
                    IF jsonb_typeof(changes->k) = 'object' THEN
                      changes = jsonb_set(changes, ARRAY[k], to_jsonb(changes->>k));
                    END IF;
                  END LOOP;
              END;
            ELSE
              BEGIN
                changes = hstore_to_jsonb_loose(
                      hstore(NEW.*) - hstore(OLD.*)
                  );
              EXCEPTION
                WHEN NUMERIC_VALUE_OUT_OF_RANGE THEN
                  changes = (SELECT
                    COALESCE(json_object_agg(key, value), '{}')::jsonb
                    FROM
                    jsonb_each(row_to_json(NEW.*)::jsonb)
                    WHERE NOT jsonb_build_object(key, value) <@ row_to_json(OLD.*)::jsonb);
                  FOR k IN (SELECT key FROM jsonb_each(changes))
                  LOOP
                    IF jsonb_typeof(changes->k) = 'object' THEN
                      changes = jsonb_set(changes, ARRAY[k], to_jsonb(changes->>k));
                    END IF;
                  END LOOP;
              END;
            END IF;

            -- We store `log_data` in a separate table for the `detached` mode
            -- So we remove `log_data` only when we store historic data in the record's origin table
            IF detached_loggable_type IS NULL
            THEN
                changes = changes - 'log_data';
            END IF;

            IF columns IS NOT NULL THEN
              changes = logidze_filter_keys(changes, columns, include_columns);
            END IF;

            IF changes = '{}' THEN
              RETURN NULL;
            END IF;

            new_v := (log_data#>>'{h,-1,v}')::int + 1;

            size := jsonb_array_length(log_data->'h');
            version := logidze_version(new_v, changes, ts);

            IF (
              debounce_time IS NOT NULL AND
              (version->>'ts')::bigint - (log_data#>'{h,-1,ts}')::text::bigint <= debounce_time
            ) THEN
              -- merge new version with the previous one
              new_v := (log_data#>>'{h,-1,v}')::int;
              version := logidze_version(new_v, (log_data#>'{h,-1,c}')::jsonb || changes, ts);
              -- remove the previous version from log
              log_data := jsonb_set(
                log_data,
                '{h}',
                (log_data->'h') - (size - 1)
              );
            END IF;

            log_data := jsonb_set(
              log_data,
              ARRAY['h', size::text],
              version,
              true
            );

            log_data := jsonb_set(
              log_data,
              '{v}',
              to_jsonb(new_v)
            );

            IF history_limit IS NOT NULL AND history_limit <= size THEN
              log_data := logidze_compact_history(log_data, size - history_limit + 1);
            END IF;

            IF detached_loggable_type IS NULL
            THEN
              NEW.log_data := log_data;
            ELSE
              detached_log_data = log_data;
              EXECUTE format(
                'UPDATE %I ' ||
                'SET log_data = $1 ' ||
                'WHERE %I.loggable_type = $2 ' ||
                'AND %I.loggable_id = $3',
                log_data_table_name,
                log_data_table_name,
                log_data_table_name
              ) USING detached_log_data, detached_loggable_type, NEW.id;
            END IF;
          END IF;

          IF detached_loggable_type IS NULL
          THEN
            EXECUTE format('UPDATE %I.%I SET "log_data" = $1 WHERE ctid = %L', TG_TABLE_SCHEMA, TG_TABLE_NAME, NEW.CTID) USING NEW.log_data;
          END IF;

          RETURN NULL;

        EXCEPTION
          WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS err_sqlstate = RETURNED_SQLSTATE,
                                    err_message = MESSAGE_TEXT,
                                    err_detail = PG_EXCEPTION_DETAIL,
                                    err_hint = PG_EXCEPTION_HINT,
                                    err_context = PG_EXCEPTION_CONTEXT,
                                    err_schema_name = SCHEMA_NAME,
                                    err_table_name = TABLE_NAME;
            err_jsonb := jsonb_build_object(
              'returned_sqlstate', err_sqlstate,
              'message_text', err_message,
              'pg_exception_detail', err_detail,
              'pg_exception_hint', err_hint,
              'pg_exception_context', err_context,
              'schema_name', err_schema_name,
              'table_name', err_table_name
            );
            err_captured = logidze_capture_exception(err_jsonb);
            IF err_captured THEN
              return NEW;
            ELSE
              RAISE;
            END IF;
        END;
      $function$
  SQL

  create_function :logidze_snapshot, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_snapshot(item jsonb, ts_column text DEFAULT NULL::text, columns text[] DEFAULT NULL::text[], include_columns boolean DEFAULT false)
       RETURNS jsonb
       LANGUAGE plpgsql
      AS $function$
        -- version: 3
        DECLARE
          ts timestamp with time zone;
          k text;
        BEGIN
          item = item - 'log_data';
          IF ts_column IS NULL THEN
            ts := statement_timestamp();
          ELSE
            ts := coalesce((item->>ts_column)::timestamp with time zone, statement_timestamp());
          END IF;

          IF columns IS NOT NULL THEN
            item := logidze_filter_keys(item, columns, include_columns);
          END IF;

          FOR k IN (SELECT key FROM jsonb_each(item))
          LOOP
            IF jsonb_typeof(item->k) = 'object' THEN
               item := jsonb_set(item, ARRAY[k], to_jsonb(item->>k));
            END IF;
          END LOOP;

          return json_build_object(
            'v', 1,
            'h', jsonb_build_array(
                    logidze_version(1, item, ts)
                  )
            );
        END;
      $function$
  SQL

  create_function :logidze_version, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.logidze_version(v bigint, data jsonb, ts timestamp with time zone)
       RETURNS jsonb
       LANGUAGE plpgsql
      AS $function$
        -- version: 2
        DECLARE
          buf jsonb;
        BEGIN
          data = data - 'log_data';
          buf := jsonb_build_object(
                    'ts',
                    (extract(epoch from ts) * 1000)::bigint,
                    'v',
                    v,
                    'c',
                    data
                    );
          IF coalesce(current_setting('logidze.meta', true), '') <> '' THEN
            buf := jsonb_insert(buf, '{m}', current_setting('logidze.meta')::jsonb);
          END IF;
          RETURN buf;
        END;
      $function$
  SQL

  create_function :prevent_feature_intent_approval_revision_mutation, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.prevent_feature_intent_approval_revision_mutation()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        RAISE EXCEPTION 'feature_intent_approval_revisions is append-only; UPDATE and DELETE are rejected at the database layer (FEATURE-APPROVAL-020)';
      END;
      $function$
  SQL

  create_function :paid_current_account_id, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.paid_current_account_id()
       RETURNS bigint
       LANGUAGE sql
       STABLE
      AS $function$
        SELECT NULLIF(current_setting('paid.current_account_id', true), '')::bigint
      $function$
  SQL

  create_function :paid_tenant_bypass, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.paid_tenant_bypass()
       RETURNS boolean
       LANGUAGE sql
       STABLE
      AS $function$
        SELECT current_setting('paid.bypass_tenant_rls', true) = 'true'
      $function$
  SQL

  create_function :validate_orchestration_decision_strategy_version_scope, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.validate_orchestration_decision_strategy_version_scope()
       RETURNS trigger
       LANGUAGE plpgsql
       SECURITY DEFINER
       SET search_path TO 'public', 'pg_temp'
      AS $function$
      BEGIN
        IF NEW.strategy_version_id IS NULL THEN
          RETURN NEW;
        END IF;

        IF EXISTS (
          SELECT 1
          FROM strategy_versions
          INNER JOIN strategies ON strategies.id = strategy_versions.strategy_id
          WHERE strategy_versions.id = NEW.strategy_version_id
            AND (
              strategies.account_id IS NULL
              OR (
                strategies.account_id = paid_current_account_id()
                AND (
                  strategies.project_id IS NULL
                  OR strategies.project_id = NEW.project_id
                )
              )
            )
        ) THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'strategy_version_id must reference a global or same-tenant strategy version';
      END;
      $function$
  SQL

  create_function :protect_project_delegation_audit_event, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.protect_project_delegation_audit_event()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF OLD.action IN (
             'project_delegation.posture_selected',
             'project_delegation.rollback',
             'project_delegation.action_evaluated'
           )
           AND NOT (
             COALESCE(current_setting('paid.account_teardown_account_id', true), '') = OLD.account_id::text
             OR (pg_trigger_depth() > 1 AND NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = OLD.account_id))
           ) THEN
          RAISE EXCEPTION 'project delegation audit events are append-only; UPDATE and DELETE are rejected';
        END IF;

        IF TG_OP = 'UPDATE'
           AND OLD.action NOT IN (
             'project_delegation.posture_selected',
             'project_delegation.rollback',
             'project_delegation.action_evaluated'
           )
           AND NEW.action IN (
             'project_delegation.posture_selected',
             'project_delegation.rollback',
             'project_delegation.action_evaluated'
           ) THEN
          RAISE EXCEPTION 'existing account activity events cannot become project delegation audit events';
        END IF;

        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;

        RETURN NEW;
      END;
      $function$
  SQL

  create_function :prevent_supervisor_incident_audit_mutation, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.prevent_supervisor_incident_audit_mutation()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF TG_OP = 'DELETE' AND current_setting('paid.supervisor_incident_audit_purge', true) = 'true' THEN
          RETURN OLD;
        END IF;
        RAISE EXCEPTION 'supervisor incident audits are append-only';
      END;
      $function$
  SQL

  create_function :enforce_supervisor_incident_snapshot_tenant, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_supervisor_incident_snapshot_tenant()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF NEW.supervisor_snapshot_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM supervisor_snapshots WHERE id = NEW.supervisor_snapshot_id AND account_id = NEW.account_id
        ) THEN
          RAISE EXCEPTION 'supervisor_snapshot_id must belong to the incident account';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :enforce_supervisor_audit_incident_tenant, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_supervisor_audit_incident_tenant()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM supervisor_incidents WHERE id = NEW.supervisor_incident_id AND account_id = NEW.account_id
        ) THEN
          RAISE EXCEPTION 'supervisor_incident_id must belong to the audit account';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :enforce_supervisor_incident_status_audit, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_supervisor_incident_status_audit()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status AND
           current_setting('paid.supervisor_incident_status_transition', true) IS DISTINCT FROM 'true' THEN
          RAISE EXCEPTION 'supervisor incident status changes must append a status_changed audit';
        END IF;
        IF TG_OP = 'INSERT' AND
           current_setting('paid.supervisor_incident_status_transition', true) IS DISTINCT FROM 'true' THEN
          RAISE EXCEPTION 'supervisor incident creation must append an opened audit';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :enforce_maintenance_report_references, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_maintenance_report_references()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF TG_TABLE_NAME IN ('maintenance_reports', 'maintenance_findings') THEN
          IF NOT EXISTS (SELECT 1 FROM projects WHERE id = NEW.project_id AND account_id = NEW.account_id) THEN
            RAISE EXCEPTION 'maintenance project must belong to the record account' USING ERRCODE = '23503';
          END IF;
        END IF;

        IF TG_TABLE_NAME = 'maintenance_reports' THEN
          IF NOT EXISTS (SELECT 1 FROM agent_runs WHERE id = NEW.agent_run_id
              AND project_id = NEW.project_id AND goal = 'maintenance') THEN
            RAISE EXCEPTION 'maintenance run must belong to the report project' USING ERRCODE = '23503';
          END IF;
        ELSIF TG_TABLE_NAME = 'maintenance_finding_occurrences' THEN
          IF NOT EXISTS (
            SELECT 1 FROM maintenance_reports
            INNER JOIN maintenance_findings ON maintenance_findings.project_id = maintenance_reports.project_id
              AND maintenance_findings.account_id = maintenance_reports.account_id
            WHERE maintenance_reports.id = NEW.maintenance_report_id
              AND maintenance_findings.id = NEW.maintenance_finding_id
              AND maintenance_reports.account_id = NEW.account_id
          ) THEN
            RAISE EXCEPTION 'maintenance report and finding must belong to the same project and account' USING ERRCODE = '23503';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $function$
  SQL

  create_function :enforce_partial_closeout_projection_issue_project, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_partial_closeout_projection_issue_project()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF NOT EXISTS (SELECT 1 FROM issues WHERE id = NEW.issue_id AND project_id = NEW.project_id) THEN
          RAISE EXCEPTION 'projection issue must belong to the projection project' USING ERRCODE = '23503';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :enforce_layered_review_package_references, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_layered_review_package_references()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF NOT EXISTS (SELECT 1 FROM agent_runs WHERE id = NEW.agent_run_id AND project_id = NEW.project_id) THEN
          RAISE EXCEPTION 'agent run must belong to the package project' USING ERRCODE = '23503';
        END IF;
        IF NEW.bound_inputs ? 'agent_run_id' AND
            (NEW.bound_inputs ->> 'agent_run_id') IS DISTINCT FROM NEW.agent_run_id::text THEN
          RAISE EXCEPTION 'bound agent run must match the package run' USING ERRCODE = '23503';
        END IF;

        IF EXISTS (
          SELECT 1 FROM jsonb_array_elements(COALESCE(NEW.bound_inputs -> 'obligations', '[]'::jsonb)) input(obligation)
          WHERE NOT EXISTS (SELECT 1 FROM layered_verification_obligations
            WHERE id = (input.obligation ->> 'id')::bigint AND project_id = NEW.project_id)
        ) THEN
          RAISE EXCEPTION 'bound obligations must belong to the package project' USING ERRCODE = '23503';
        END IF;

        IF EXISTS (
          SELECT 1 FROM jsonb_array_elements_text(COALESCE(NEW.bound_inputs -> 'check_result_ids', '[]'::jsonb)) input(id)
          WHERE NOT EXISTS (
            SELECT 1 FROM layered_verification_check_results result
            INNER JOIN layered_verification_obligations obligation ON obligation.id = result.obligation_id
            LEFT JOIN agent_runs result_run ON result_run.id = result.agent_run_id
            WHERE result.id = input.id::bigint AND obligation.project_id = NEW.project_id
              AND (result.agent_run_id IS NULL OR result_run.project_id = NEW.project_id)
          )
        ) THEN
          RAISE EXCEPTION 'bound check results must belong to the package project' USING ERRCODE = '23503';
        END IF;

        IF EXISTS (
          SELECT 1 FROM jsonb_array_elements_text(COALESCE(NEW.bound_inputs -> 'approval_ids', '[]'::jsonb)) input(id)
          WHERE NOT EXISTS (
            SELECT 1 FROM layered_verification_review_approvals approval
            INNER JOIN layered_verification_review_packages package ON package.id = approval.package_id
            WHERE approval.id = input.id::bigint AND package.project_id = NEW.project_id
          )
        ) THEN
          RAISE EXCEPTION 'bound approvals must belong to the package project' USING ERRCODE = '23503';
        END IF;

        IF EXISTS (
          SELECT 1 FROM jsonb_array_elements(COALESCE(NEW.bound_inputs -> 'inbox_decisions', '[]'::jsonb)) input(decision)
          WHERE NOT EXISTS (SELECT 1 FROM layered_verification_findings
            WHERE id = (input.decision ->> 'finding_id')::bigint AND project_id = NEW.project_id)
        ) THEN
          RAISE EXCEPTION 'bound Inbox findings must belong to the package project' USING ERRCODE = '23503';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :enforce_layered_review_approval_actor, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.enforce_layered_review_approval_actor()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM layered_verification_review_packages package
          INNER JOIN projects ON projects.id = package.project_id
          INNER JOIN users ON users.account_id = projects.account_id
          WHERE package.id = NEW.package_id AND users.id = NEW.approved_by_id
        ) THEN
          RAISE EXCEPTION 'approval actor must belong to the package project account' USING ERRCODE = '23503';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :prevent_project_delegation_intent_settlement_mutation, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.prevent_project_delegation_intent_settlement_mutation()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        RAISE EXCEPTION 'project_delegation_intent_settlements is append-only; UPDATE and DELETE are rejected (PROJECT-DELEGATION-002)';
      END;
      $function$
  SQL

  create_function :validate_strategy_current_version_reference, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.validate_strategy_current_version_reference()
       RETURNS trigger
       LANGUAGE plpgsql
       SET search_path TO 'pg_catalog', 'public'
      AS $function$
      BEGIN
        IF NEW.current_version_id IS NOT NULL THEN
          PERFORM id FROM public.strategy_versions
            WHERE id = NEW.current_version_id AND strategy_id = NEW.id
            FOR SHARE;
          IF NOT FOUND THEN
            RAISE EXCEPTION 'current_version_id must belong to the same strategy'
              USING ERRCODE = '23514';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $function$
  SQL

  create_function :validate_strategy_version_parent_reference, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.validate_strategy_version_parent_reference()
       RETURNS trigger
       LANGUAGE plpgsql
       SET search_path TO 'pg_catalog', 'public'
      AS $function$
      BEGIN
        IF NEW.parent_version_id IS NOT NULL THEN
          PERFORM id FROM public.strategy_versions
            WHERE id = NEW.parent_version_id AND strategy_id = NEW.strategy_id
            FOR SHARE;
          IF NOT FOUND THEN
            RAISE EXCEPTION 'parent_version_id must belong to the same strategy'
              USING ERRCODE = '23514';
          END IF;
        END IF;

        IF TG_OP = 'UPDATE' THEN
          IF NEW.strategy_id IS DISTINCT FROM OLD.strategy_id AND (
            EXISTS (
              SELECT 1 FROM public.strategies
              WHERE current_version_id = OLD.id AND id <> NEW.strategy_id
            ) OR EXISTS (
              SELECT 1 FROM public.strategy_versions
              WHERE parent_version_id = OLD.id AND strategy_id <> NEW.strategy_id
            )
          ) THEN
            RAISE EXCEPTION 'strategy_id cannot change while another strategy retains version references'
              USING ERRCODE = '23514';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $function$
  SQL

  create_function :prevent_outcome_feedback_history_mutation, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.prevent_outcome_feedback_history_mutation()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF TG_OP = 'DELETE' AND pg_trigger_depth() > 1
           AND (
             NOT EXISTS (SELECT 1 FROM public.projects WHERE id = OLD.project_id)
             OR NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = OLD.account_id)
           ) THEN
          RETURN OLD;
        END IF;

        RAISE EXCEPTION 'outcome feedback history is append-only';
      END;
      $function$
  SQL

  create_trigger :protect_project_delegation_audit_event_delete, sql_definition: <<-SQL
      CREATE TRIGGER protect_project_delegation_audit_event_delete BEFORE DELETE ON public.account_activity_events FOR EACH ROW EXECUTE FUNCTION protect_project_delegation_audit_event()
  SQL

  create_trigger :protect_project_delegation_audit_event_update, sql_definition: <<-SQL
      CREATE TRIGGER protect_project_delegation_audit_event_update BEFORE UPDATE ON public.account_activity_events FOR EACH ROW EXECUTE FUNCTION protect_project_delegation_audit_event()
  SQL

  create_trigger :logidze_on_account_memberships, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_account_memberships BEFORE INSERT OR UPDATE ON public.account_memberships FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_accounts, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_accounts BEFORE INSERT OR UPDATE ON public.accounts FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_agent_images, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_agent_images BEFORE INSERT OR UPDATE ON public.agent_images FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_apple_verification_images, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_apple_verification_images BEFORE INSERT OR UPDATE ON public.apple_verification_images FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_billing_invoices, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_billing_invoices BEFORE INSERT OR UPDATE ON public.billing_invoices FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_billing_plans, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_billing_plans BEFORE INSERT OR UPDATE ON public.billing_plans FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_configuration_bundles, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_configuration_bundles BEFORE INSERT OR UPDATE ON public.configuration_bundles FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_cost_budgets, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_cost_budgets BEFORE INSERT OR UPDATE ON public.cost_budgets FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_docker_hosts, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_docker_hosts BEFORE INSERT OR UPDATE ON public.docker_hosts FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_egress_allowlist_entries, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_egress_allowlist_entries BEFORE INSERT OR UPDATE ON public.egress_allowlist_entries FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_exception_incidents, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_exception_incidents BEFORE INSERT OR UPDATE ON public.exception_incidents FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{occurrence_count,last_occurred_at,backtrace,context}')
  SQL

  create_trigger :prevent_feature_intent_approval_revision_delete, sql_definition: <<-SQL
      CREATE TRIGGER prevent_feature_intent_approval_revision_delete BEFORE DELETE ON public.feature_intent_approval_revisions FOR EACH ROW EXECUTE FUNCTION prevent_feature_intent_approval_revision_mutation()
  SQL

  create_trigger :prevent_feature_intent_approval_revision_update, sql_definition: <<-SQL
      CREATE TRIGGER prevent_feature_intent_approval_revision_update BEFORE UPDATE ON public.feature_intent_approval_revisions FOR EACH ROW EXECUTE FUNCTION prevent_feature_intent_approval_revision_mutation()
  SQL

  create_trigger :logidze_on_feature_intent_facet_directions, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_feature_intent_facet_directions BEFORE INSERT OR UPDATE ON public.feature_intent_facet_directions FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_feature_intent_facets, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_feature_intent_facets BEFORE INSERT OR UPDATE ON public.feature_intent_facets FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_feature_intent_issue_prerequisite_mappings, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_feature_intent_issue_prerequisite_mappings BEFORE INSERT OR UPDATE ON public.feature_intent_issue_prerequisite_mappings FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_feature_intent_issue_prerequisites, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_feature_intent_issue_prerequisites BEFORE INSERT OR UPDATE ON public.feature_intent_issue_prerequisites FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_github_tokens, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_github_tokens BEFORE INSERT OR UPDATE ON public.github_tokens FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{token,last_used_at,repositories_synced_at,accessible_repositories}')
  SQL

  create_trigger :logidze_on_integration_credentials, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_integration_credentials BEFORE INSERT OR UPDATE ON public.integration_credentials FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{secret}')
  SQL

  create_trigger :knowledge_chunks_tsvector_update, sql_definition: <<-SQL
      CREATE TRIGGER knowledge_chunks_tsvector_update BEFORE INSERT OR UPDATE OF content ON public.knowledge_chunks FOR EACH ROW EXECUTE FUNCTION tsvector_update_trigger('content_tsvector', 'pg_catalog.english', 'content')
  SQL

  create_trigger :enforce_layered_review_approval_actor, sql_definition: <<-SQL
      CREATE TRIGGER enforce_layered_review_approval_actor BEFORE INSERT OR UPDATE OF package_id, approved_by_id ON public.layered_verification_review_approvals FOR EACH ROW EXECUTE FUNCTION enforce_layered_review_approval_actor()
  SQL

  create_trigger :enforce_layered_review_package_references, sql_definition: <<-SQL
      CREATE TRIGGER enforce_layered_review_package_references BEFORE INSERT OR UPDATE OF project_id, agent_run_id, bound_inputs ON public.layered_verification_review_packages FOR EACH ROW EXECUTE FUNCTION enforce_layered_review_package_references()
  SQL

  create_trigger :logidze_on_llm_models, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_llm_models BEFORE INSERT OR UPDATE ON public.llm_models FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :enforce_maintenance_finding_occurrences_references, sql_definition: <<-SQL
      CREATE TRIGGER enforce_maintenance_finding_occurrences_references BEFORE INSERT OR UPDATE OF account_id, maintenance_report_id, maintenance_finding_id ON public.maintenance_finding_occurrences FOR EACH ROW EXECUTE FUNCTION enforce_maintenance_report_references()
  SQL

  create_trigger :enforce_maintenance_findings_references, sql_definition: <<-SQL
      CREATE TRIGGER enforce_maintenance_findings_references BEFORE INSERT OR UPDATE OF account_id, project_id ON public.maintenance_findings FOR EACH ROW EXECUTE FUNCTION enforce_maintenance_report_references()
  SQL

  create_trigger :enforce_maintenance_reports_references, sql_definition: <<-SQL
      CREATE TRIGGER enforce_maintenance_reports_references BEFORE INSERT OR UPDATE OF account_id, project_id, agent_run_id ON public.maintenance_reports FOR EACH ROW EXECUTE FUNCTION enforce_maintenance_report_references()
  SQL

  create_trigger :logidze_on_mcp_server_definitions, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_mcp_server_definitions BEFORE INSERT OR UPDATE ON public.mcp_server_definitions FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{env}')
  SQL

  create_trigger :validate_strategy_version_scope, sql_definition: <<-SQL
      CREATE TRIGGER validate_strategy_version_scope BEFORE INSERT OR UPDATE OF project_id, strategy_version_id ON public.orchestration_decisions FOR EACH ROW EXECUTE FUNCTION validate_orchestration_decision_strategy_version_scope()
  SQL

  create_trigger :logidze_on_orchestration_strategies, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_orchestration_strategies BEFORE INSERT OR UPDATE ON public.orchestration_strategies FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :outcome_feedback_histories_immutable, sql_definition: <<-SQL
      CREATE TRIGGER outcome_feedback_histories_immutable BEFORE DELETE OR UPDATE ON public.outcome_feedback_histories FOR EACH ROW EXECUTE FUNCTION prevent_outcome_feedback_history_mutation()
  SQL

  create_trigger :enforce_partial_closeout_projection_issue_project, sql_definition: <<-SQL
      CREATE TRIGGER enforce_partial_closeout_projection_issue_project BEFORE INSERT OR UPDATE OF project_id, issue_id ON public.partial_closeout_projection_entries FOR EACH ROW EXECUTE FUNCTION enforce_partial_closeout_projection_issue_project()
  SQL

  create_trigger :logidze_on_personal_access_tokens, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_personal_access_tokens BEFORE INSERT OR UPDATE ON public.personal_access_tokens FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{last_used_at}')
  SQL

  create_trigger :logidze_on_pr_templates, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_pr_templates BEFORE INSERT OR UPDATE ON public.pr_templates FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_pre_commit_requirements, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_pre_commit_requirements BEFORE INSERT OR UPDATE ON public.pre_commit_requirements FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :prevent_project_delegation_intent_settlement_delete, sql_definition: <<-SQL
      CREATE TRIGGER prevent_project_delegation_intent_settlement_delete BEFORE DELETE ON public.project_delegation_intent_settlements FOR EACH ROW EXECUTE FUNCTION prevent_project_delegation_intent_settlement_mutation()
  SQL

  create_trigger :prevent_project_delegation_intent_settlement_update, sql_definition: <<-SQL
      CREATE TRIGGER prevent_project_delegation_intent_settlement_update BEFORE UPDATE ON public.project_delegation_intent_settlements FOR EACH ROW EXECUTE FUNCTION prevent_project_delegation_intent_settlement_mutation()
  SQL

  create_trigger :logidze_on_project_memberships, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_project_memberships BEFORE INSERT OR UPDATE ON public.project_memberships FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_projects, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_projects BEFORE INSERT OR UPDATE ON public.projects FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{last_polled_at,last_agent_run_at,last_github_activity_at,last_issue_sync_at,total_cost_cents,total_tokens_used,updated_at}')
  SQL

  create_trigger :logidze_on_prompts, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_prompts BEFORE INSERT OR UPDATE ON public.prompts FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_provider_api_keys, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_provider_api_keys BEFORE INSERT OR UPDATE ON public.provider_api_keys FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{api_key}')
  SQL

  create_trigger :logidze_on_quality_thresholds, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_quality_thresholds BEFORE INSERT OR UPDATE ON public.quality_thresholds FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_runner_credentials, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_runner_credentials BEFORE INSERT OR UPDATE ON public.runner_credentials FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{token}')
  SQL

  create_trigger :logidze_on_providers, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_providers BEFORE INSERT OR UPDATE ON public.runners FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_service_containers, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_service_containers BEFORE INSERT OR UPDATE ON public.service_containers FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{env,status,docker_container_id,peak_cpu_percent,peak_memory_bytes,avg_cpu_percent,avg_memory_bytes,container_metrics_count}')
  SQL

  create_trigger :validate_strategy_current_version_reference, sql_definition: <<-SQL
      CREATE TRIGGER validate_strategy_current_version_reference BEFORE INSERT OR UPDATE OF current_version_id, id ON public.strategies FOR EACH ROW EXECUTE FUNCTION validate_strategy_current_version_reference()
  SQL

  create_trigger :validate_strategy_version_parent_reference, sql_definition: <<-SQL
      CREATE TRIGGER validate_strategy_version_parent_reference BEFORE INSERT OR UPDATE OF strategy_id, parent_version_id ON public.strategy_versions FOR EACH ROW EXECUTE FUNCTION validate_strategy_version_parent_reference()
  SQL

  create_trigger :logidze_on_style_guides, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_style_guides BEFORE INSERT OR UPDATE ON public.style_guides FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :enforce_supervisor_audit_incident_tenant, sql_definition: <<-SQL
      CREATE TRIGGER enforce_supervisor_audit_incident_tenant BEFORE INSERT OR UPDATE ON public.supervisor_incident_audits FOR EACH ROW EXECUTE FUNCTION enforce_supervisor_audit_incident_tenant()
  SQL

  create_trigger :prevent_supervisor_incident_audit_update, sql_definition: <<-SQL
      CREATE TRIGGER prevent_supervisor_incident_audit_update BEFORE DELETE OR UPDATE ON public.supervisor_incident_audits FOR EACH ROW EXECUTE FUNCTION prevent_supervisor_incident_audit_mutation()
  SQL

  create_trigger :enforce_supervisor_incident_snapshot_tenant, sql_definition: <<-SQL
      CREATE TRIGGER enforce_supervisor_incident_snapshot_tenant BEFORE INSERT OR UPDATE ON public.supervisor_incidents FOR EACH ROW EXECUTE FUNCTION enforce_supervisor_incident_snapshot_tenant()
  SQL

  create_trigger :enforce_supervisor_incident_status_audit, sql_definition: <<-SQL
      CREATE TRIGGER enforce_supervisor_incident_status_audit BEFORE INSERT OR UPDATE ON public.supervisor_incidents FOR EACH ROW EXECUTE FUNCTION enforce_supervisor_incident_status_audit()
  SQL

  create_trigger :logidze_on_tenant_settings, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_tenant_settings BEFORE INSERT OR UPDATE ON public.tenant_settings FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_tracker_configurations, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_tracker_configurations BEFORE INSERT OR UPDATE ON public.tracker_configurations FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at')
  SQL

  create_trigger :logidze_on_user_settings, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_user_settings BEFORE INSERT OR UPDATE ON public.user_settings FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{runner_round_robin_state,updated_at}')
  SQL

  create_trigger :logidze_on_users, sql_definition: <<-SQL
      CREATE TRIGGER logidze_on_users BEFORE INSERT OR UPDATE ON public.users FOR EACH ROW WHEN ((COALESCE(current_setting('logidze.disabled'::text, true), ''::text) <> 'on'::text)) EXECUTE FUNCTION logidze_logger('null', 'updated_at', '{encrypted_password,reset_password_token,reset_password_sent_at,remember_created_at}')
  SQL

  # PostgreSQL row-level security policies.

  execute <<~SQL
    ALTER TABLE "public"."ab_test_assignments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."ab_test_assignments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."ab_test_cohorts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."ab_test_cohorts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."ab_test_variants" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."ab_test_variants" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."ab_tests" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."ab_tests" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."account_activity_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."account_activity_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."account_memberships" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."account_memberships" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."accounts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."accounts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_coordination_signals" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_coordination_signals" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_images" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_images" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_run_anomalies" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_run_anomalies" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_run_logs" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_run_logs" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_run_phases" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_run_phases" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_run_resource_profiles" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_run_resource_profiles" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_run_session_summaries" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_run_session_summaries" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."agent_runs" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."agent_runs" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."api_usage_attempts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."api_usage_attempts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_verification_artifacts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_verification_artifacts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_verification_attempts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_verification_attempts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_verification_images" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_verification_images" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_verification_waivers" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_verification_waivers" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_verification_worker_healths" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_verification_worker_healths" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_verification_workflow_revisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_verification_workflow_revisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."apple_worker_profiles" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."apple_worker_profiles" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."auto_merge_attempts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."auto_merge_attempts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."billing_invoices" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."billing_invoices" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."billing_line_items" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."billing_line_items" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."billing_periods" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."billing_periods" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."billing_plans" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."billing_plans" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."bounded_delegated_actions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."bounded_delegated_actions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."bundle_outcomes" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."bundle_outcomes" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."change_intents" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."change_intents" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_diagram_comments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_diagram_comments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_diagrams" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_diagrams" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_investigations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_investigations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_messages" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_messages" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_session_projects" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_session_projects" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_sessions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_sessions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_turn_lifecycle_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_turn_lifecycle_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."chat_turns" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."chat_turns" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."clarifying_question_progresses" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."clarifying_question_progresses" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."collector_runs" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."collector_runs" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."configuration_bundles" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."configuration_bundles" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."configuration_experiments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."configuration_experiments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."conflict_repair_scope_evidences" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."conflict_repair_scope_evidences" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."container_metrics" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."container_metrics" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."container_pool_entries" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."container_pool_entries" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."context_intake_questions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."context_intake_questions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."context_intake_responses" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."context_intake_responses" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."context_intake_sessions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."context_intake_sessions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."coordination_experiment_assignments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."coordination_experiment_assignments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."coordination_experiments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."coordination_experiments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."coordination_policies" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."coordination_policies" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."coordination_policy_versions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."coordination_policy_versions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."cost_budgets" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."cost_budgets" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."decision_record_links" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."decision_record_links" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."decision_records" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."decision_records" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."decomposition_decisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."decomposition_decisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."dependabot_alert_coverages" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."dependabot_alert_coverages" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."design_amendment_follow_ups" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."design_amendment_follow_ups" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."design_amendment_pauses" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."design_amendment_pauses" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."design_amendments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."design_amendments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."design_artifact_associations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."design_artifact_associations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."design_artifact_findings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."design_artifact_findings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."design_delivery_authorizations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."design_delivery_authorizations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."dispatch_circuit_breakers" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."dispatch_circuit_breakers" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."docker_hosts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."docker_hosts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."egress_allowlist_entries" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."egress_allowlist_entries" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."egress_security_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."egress_security_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."exception_incidents" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."exception_incidents" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."execution_audit_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."execution_audit_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."execution_controls" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."execution_controls" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."execution_reservations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."execution_reservations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."execution_resource_ledger_entries" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."execution_resource_ledger_entries" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."execution_resources" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."execution_resources" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."execution_usages" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."execution_usages" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."explicit_preferences" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."explicit_preferences" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."external_connector_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."external_connector_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."facet_confidence_evaluation_label_revisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."facet_confidence_evaluation_label_revisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."facet_confidence_evaluation_labels" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."facet_confidence_evaluation_labels" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."facet_confidence_evaluations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."facet_confidence_evaluations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."failure_classifications" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."failure_classifications" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_approval_revisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_approval_revisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_completions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_completions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_decisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_decisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_design_prs" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_design_prs" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_facet_assessments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_facet_assessments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_facet_directions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_facet_directions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_facet_evidence" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_facet_evidence" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_facets" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_facets" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_forward_work_items" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_forward_work_items" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_issue_dependencies" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_issue_dependencies" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_issue_prerequisite_mappings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_issue_prerequisite_mappings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_issue_prerequisites" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_issue_prerequisites" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intent_issues" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intent_issues" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."feature_intents" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."feature_intents" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."github_installations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."github_installations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."github_tokens" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."github_tokens" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."inbox_history_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."inbox_history_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."integration_credentials" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."integration_credentials" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_decisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_decisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_resolutions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_resolutions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_review_schedules" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_review_schedules" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_shadow_evaluation_labels" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_shadow_evaluation_labels" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_shadow_evaluation_runs" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_shadow_evaluation_runs" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_shadow_evaluations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_shadow_evaluations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."intent_conformance_verdicts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."intent_conformance_verdicts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."issue_continuation_requests" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."issue_continuation_requests" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."issue_dependencies" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."issue_dependencies" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."issue_merge_subscriptions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."issue_merge_subscriptions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."issues" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."issues" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_artifacts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_artifacts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_audit_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_audit_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_chunks" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_chunks" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_links" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_links" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_recommendations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_recommendations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_runs" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_runs" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."knowledge_usage_stats" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."knowledge_usage_stats" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."layered_verification_check_results" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."layered_verification_check_results" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."layered_verification_correspondence_claims" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."layered_verification_correspondence_claims" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."layered_verification_findings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."layered_verification_findings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."layered_verification_obligations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."layered_verification_obligations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."layered_verification_review_approvals" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."layered_verification_review_approvals" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."layered_verification_review_packages" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."layered_verification_review_packages" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."linear_tokens" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."linear_tokens" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."llm_output_metrics" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."llm_output_metrics" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."main_ci_states" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."main_ci_states" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."maintenance_finding_occurrences" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."maintenance_finding_occurrences" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."maintenance_findings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."maintenance_findings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."maintenance_reports" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."maintenance_reports" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."marketplace_entries" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."marketplace_entries" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."mcp_server_definitions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."mcp_server_definitions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."model_selections" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."model_selections" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."notification_rule_states" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."notification_rule_states" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."notifications" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."notifications" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."onboarding_steps" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."onboarding_steps" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."orchestration_decisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."orchestration_decisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."orchestration_strategies" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."orchestration_strategies" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."outcome_feedback_histories" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."outcome_feedback_histories" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."outcome_feedbacks" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."outcome_feedbacks" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."page_load_measurements" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."page_load_measurements" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."page_load_regression_findings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."page_load_regression_findings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."partial_closeout_projection_entries" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."partial_closeout_projection_entries" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."partial_closeout_projections" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."partial_closeout_projections" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."pending_install_claims" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."pending_install_claims" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."personal_access_tokens" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."personal_access_tokens" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."pr_templates" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."pr_templates" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."pre_commit_requirements" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."pre_commit_requirements" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."preview_sessions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."preview_sessions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_baselines" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_baselines" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_convention_detections" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_convention_detections" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_convention_overrides" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_convention_overrides" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_convention_recommendations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_convention_recommendations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_delegation_intent_checkpoints" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_delegation_intent_checkpoints" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_delegation_intent_settlements" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_delegation_intent_settlements" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_delegation_postures" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_delegation_postures" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_mcp_servers" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_mcp_servers" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_memberships" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_memberships" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_publication_tokens" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_publication_tokens" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_service_containers" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_service_containers" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."project_versions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."project_versions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."projects" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."projects" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."prompt_versions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."prompt_versions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."prompts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."prompts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."provider_api_keys" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."provider_api_keys" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."provider_identity_mappings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."provider_identity_mappings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."provisioning_intents" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."provisioning_intents" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."pull_request_implementation_links" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."pull_request_implementation_links" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."quality_gate_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."quality_gate_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."quality_metrics" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."quality_metrics" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."quality_pause_events" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."quality_pause_events" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."quality_recovery_actions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."quality_recovery_actions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."quality_thresholds" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."quality_thresholds" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."remediation_decisions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."remediation_decisions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."review_dependency_builds" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."review_dependency_builds" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."roi_benchmarks" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."roi_benchmarks" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."runner_auth_attempts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."runner_auth_attempts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."runner_auth_materializations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."runner_auth_materializations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."runner_credentials" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."runner_credentials" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."runner_states" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."runner_states" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."runners" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."runners" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."scaling_experiment_assignments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."scaling_experiment_assignments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."scaling_experiments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."scaling_experiments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."scaling_observations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."scaling_observations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."service_container_metrics" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."service_container_metrics" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."service_containers" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."service_containers" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."shared_delivery_evidence_associations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."shared_delivery_evidence_associations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."staged_closeout_enrollments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."staged_closeout_enrollments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."staged_closeout_mappings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."staged_closeout_mappings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."staged_closeout_policy_amendments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."staged_closeout_policy_amendments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."strategies" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."strategies" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."strategy_experiment_assignments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."strategy_experiment_assignments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."strategy_experiment_variants" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."strategy_experiment_variants" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."strategy_experiments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."strategy_experiments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."strategy_versions" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."strategy_versions" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."style_guide_ab_tests" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."style_guide_ab_tests" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."style_guides" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."style_guides" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."supervisor_incident_audits" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."supervisor_incident_audits" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."supervisor_incidents" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."supervisor_incidents" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."supervisor_snapshots" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."supervisor_snapshots" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."tenant_settings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."tenant_settings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."time_limit_recovery_grants" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."time_limit_recovery_grants" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."token_usages" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."token_usages" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."tracker_configurations" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."tracker_configurations" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."trusted_measurement_attempts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."trusted_measurement_attempts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."trusted_provider_identities" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."trusted_provider_identities" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."user_settings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."user_settings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."users" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_item_assignment_overrides" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_item_assignment_overrides" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_item_assignments" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_item_assignments" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_item_lifecycle_conflicts" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_item_lifecycle_conflicts" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_item_lifecycle_mappings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_item_lifecycle_mappings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_item_project_mapping_targets" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_item_project_mapping_targets" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_item_project_mappings" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_item_project_mappings" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."work_items" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."work_items" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."workflow_states" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."workflow_states" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    ALTER TABLE "public"."worktrees" ENABLE ROW LEVEL SECURITY;
    ALTER TABLE "public"."worktrees" FORCE ROW LEVEL SECURITY;
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."ab_test_assignments"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_assignments.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = ab_test_assignments.agent_run_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."ab_test_assignments"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_assignments.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = ab_test_assignments.agent_run_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."ab_test_assignments"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_assignments.ab_test_id) AND ((prompts.account_id IS NULL) OR (prompts.account_id = paid_current_account_id()))))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = ab_test_assignments.agent_run_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."ab_test_assignments"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_assignments.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = ab_test_assignments.agent_run_id) AND (projects.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_assignments.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = ab_test_assignments.agent_run_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."ab_test_cohorts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (((issues i
     JOIN projects p ON ((p.id = i.project_id)))
     JOIN ab_tests a ON ((a.id = ab_test_cohorts.ab_test_id)))
     JOIN prompts t ON ((t.id = a.prompt_id)))
  WHERE ((i.id = ab_test_cohorts.issue_id) AND (t.project_id = p.id) AND (t.account_id = p.account_id) AND (p.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (((issues i
     JOIN projects p ON ((p.id = i.project_id)))
     JOIN ab_tests a ON ((a.id = ab_test_cohorts.ab_test_id)))
     JOIN prompts t ON ((t.id = a.prompt_id)))
  WHERE ((i.id = ab_test_cohorts.issue_id) AND (t.project_id = p.id) AND (t.account_id = p.account_id) AND (p.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."ab_test_variants"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_variants.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."ab_test_variants"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_variants.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."ab_test_variants"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_variants.ab_test_id) AND ((prompts.account_id IS NULL) OR (prompts.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."ab_test_variants"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_variants.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (ab_tests
     JOIN prompts ON ((prompts.id = ab_tests.prompt_id)))
  WHERE ((ab_tests.id = ab_test_variants.ab_test_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."ab_tests"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = ab_tests.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."ab_tests"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = ab_tests.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."ab_tests"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = ab_tests.prompt_id) AND ((prompts.account_id IS NULL) OR (prompts.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."ab_tests"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = ab_tests.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = ab_tests.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."account_activity_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."account_memberships"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = account_memberships.user_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = account_memberships.user_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."accounts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR ((id = paid_current_account_id()) OR (paid_current_account_id() IS NULL))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_coordination_signals"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_coordination_signals.source_agent_run_id) AND (projects.account_id = paid_current_account_id())))) AND ((target_agent_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_coordination_signals.target_agent_run_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_coordination_signals.source_agent_run_id) AND (projects.account_id = paid_current_account_id())))) AND ((target_agent_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_coordination_signals.target_agent_run_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_images"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_run_anomalies"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_run_anomalies.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_run_anomalies.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_run_logs"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_run_logs.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_run_logs.agent_run_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_run_phases"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_run_phases.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = agent_run_phases.agent_run_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_run_resource_profiles"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_run_resource_profiles.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_run_resource_profiles.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_run_session_summaries"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_run_session_summaries.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_run_session_summaries.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."agent_runs"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_runs.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = agent_runs.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."api_usage_attempts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_verification_artifacts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM apple_verification_attempts
  WHERE ((apple_verification_attempts.id = apple_verification_artifacts.apple_verification_attempt_id) AND (apple_verification_attempts.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM apple_verification_attempts
  WHERE ((apple_verification_attempts.id = apple_verification_artifacts.apple_verification_attempt_id) AND (apple_verification_attempts.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_verification_attempts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = apple_verification_attempts.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM apple_verification_workflow_revisions
  WHERE ((apple_verification_workflow_revisions.id = apple_verification_attempts.apple_verification_workflow_revision_id) AND (apple_verification_workflow_revisions.account_id = paid_current_account_id()) AND (apple_verification_workflow_revisions.project_id = apple_verification_attempts.project_id) AND (apple_verification_workflow_revisions.apple_worker_profile_id = apple_verification_attempts.apple_worker_profile_id)))) AND ((agent_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM agent_runs
  WHERE ((agent_runs.id = apple_verification_attempts.agent_run_id) AND (agent_runs.project_id = apple_verification_attempts.project_id))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = apple_verification_attempts.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM apple_verification_workflow_revisions
  WHERE ((apple_verification_workflow_revisions.id = apple_verification_attempts.apple_verification_workflow_revision_id) AND (apple_verification_workflow_revisions.account_id = paid_current_account_id()) AND (apple_verification_workflow_revisions.project_id = apple_verification_attempts.project_id) AND (apple_verification_workflow_revisions.apple_worker_profile_id = apple_verification_attempts.apple_worker_profile_id)))) AND ((agent_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM agent_runs
  WHERE ((agent_runs.id = apple_verification_attempts.agent_run_id) AND (agent_runs.project_id = apple_verification_attempts.project_id))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_verification_images"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_verification_waivers"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = apple_verification_waivers.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM apple_verification_attempts
  WHERE ((apple_verification_attempts.id = apple_verification_waivers.apple_verification_attempt_id) AND (apple_verification_attempts.account_id = paid_current_account_id()) AND (apple_verification_attempts.project_id = apple_verification_waivers.project_id) AND (apple_verification_attempts.apple_verification_workflow_revision_id = apple_verification_waivers.apple_verification_workflow_revision_id)))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = apple_verification_waivers.created_by_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = apple_verification_waivers.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM apple_verification_attempts
  WHERE ((apple_verification_attempts.id = apple_verification_waivers.apple_verification_attempt_id) AND (apple_verification_attempts.account_id = paid_current_account_id()) AND (apple_verification_attempts.project_id = apple_verification_waivers.project_id) AND (apple_verification_attempts.apple_verification_workflow_revision_id = apple_verification_waivers.apple_verification_workflow_revision_id)))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = apple_verification_waivers.created_by_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_verification_worker_healths"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM apple_worker_profiles
  WHERE ((apple_worker_profiles.id = apple_verification_worker_healths.apple_worker_profile_id) AND (apple_worker_profiles.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM apple_worker_profiles
  WHERE ((apple_worker_profiles.id = apple_verification_worker_healths.apple_worker_profile_id) AND (apple_worker_profiles.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_verification_workflow_revisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = apple_verification_workflow_revisions.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM apple_worker_profiles
  WHERE ((apple_worker_profiles.id = apple_verification_workflow_revisions.apple_worker_profile_id) AND (apple_worker_profiles.account_id = paid_current_account_id())))) AND ((approved_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = apple_verification_workflow_revisions.approved_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = apple_verification_workflow_revisions.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM apple_worker_profiles
  WHERE ((apple_worker_profiles.id = apple_verification_workflow_revisions.apple_worker_profile_id) AND (apple_worker_profiles.account_id = paid_current_account_id())))) AND ((approved_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = apple_verification_workflow_revisions.approved_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."apple_worker_profiles"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = apple_worker_profiles.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = apple_worker_profiles.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."auto_merge_attempts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = auto_merge_attempts.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = auto_merge_attempts.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."billing_invoices"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM billing_periods
  WHERE ((billing_periods.id = billing_invoices.billing_period_id) AND (billing_periods.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM billing_periods
  WHERE ((billing_periods.id = billing_invoices.billing_period_id) AND (billing_periods.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."billing_line_items"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM billing_invoices
  WHERE ((billing_invoices.id = billing_line_items.billing_invoice_id) AND (billing_invoices.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM billing_invoices
  WHERE ((billing_invoices.id = billing_line_items.billing_invoice_id) AND (billing_invoices.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."billing_periods"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM billing_plans
  WHERE ((billing_plans.id = billing_periods.billing_plan_id) AND (billing_plans.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM billing_plans
  WHERE ((billing_plans.id = billing_periods.billing_plan_id) AND (billing_plans.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."billing_plans"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."bounded_delegated_actions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = bounded_delegated_actions.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects issue_projects ON ((issue_projects.id = issues.project_id)))
  WHERE ((issues.id = bounded_delegated_actions.issue_id) AND (issues.project_id = bounded_delegated_actions.project_id) AND (issue_projects.account_id = paid_current_account_id())))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = bounded_delegated_actions.created_by_id) AND (users.account_id = paid_current_account_id()))))) AND ((revoked_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = bounded_delegated_actions.revoked_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = bounded_delegated_actions.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects issue_projects ON ((issue_projects.id = issues.project_id)))
  WHERE ((issues.id = bounded_delegated_actions.issue_id) AND (issues.project_id = bounded_delegated_actions.project_id) AND (issue_projects.account_id = paid_current_account_id())))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = bounded_delegated_actions.created_by_id) AND (users.account_id = paid_current_account_id()))))) AND ((revoked_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = bounded_delegated_actions.revoked_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."bundle_outcomes"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM configuration_bundles
  WHERE ((configuration_bundles.id = bundle_outcomes.configuration_bundle_id) AND (configuration_bundles.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = bundle_outcomes.agent_run_id) AND (projects.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM configuration_bundles
  WHERE ((configuration_bundles.id = bundle_outcomes.configuration_bundle_id) AND (configuration_bundles.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = bundle_outcomes.agent_run_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."change_intents"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = change_intents.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = change_intents.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_diagram_comments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (chat_diagrams
     JOIN chat_sessions ON ((chat_sessions.id = chat_diagrams.chat_session_id)))
  WHERE ((chat_diagrams.id = chat_diagram_comments.chat_diagram_id) AND (chat_sessions.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = chat_diagram_comments.actor_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (chat_diagrams
     JOIN chat_sessions ON ((chat_sessions.id = chat_diagrams.chat_session_id)))
  WHERE ((chat_diagrams.id = chat_diagram_comments.chat_diagram_id) AND (chat_sessions.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = chat_diagram_comments.actor_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_diagrams"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_diagrams.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_diagrams.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_investigations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = chat_investigations.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_investigations.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM clarifying_question_progresses
  WHERE ((clarifying_question_progresses.id = chat_investigations.clarifying_question_progress_id) AND (clarifying_question_progresses.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = chat_investigations.created_by_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = chat_investigations.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_investigations.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM clarifying_question_progresses
  WHERE ((clarifying_question_progresses.id = chat_investigations.clarifying_question_progress_id) AND (clarifying_question_progresses.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = chat_investigations.created_by_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_messages"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_messages.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_messages.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_session_projects"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_session_projects.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = chat_session_projects.project_id) AND (projects.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_session_projects.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = chat_session_projects.project_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_sessions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = chat_sessions.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((runner_id IS NULL) OR (EXISTS ( SELECT 1
   FROM runners
  WHERE ((runners.id = chat_sessions.runner_id) AND (runners.user_id IN ( SELECT users.id
           FROM users
          WHERE (users.account_id = paid_current_account_id()))))))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = chat_sessions.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = chat_sessions.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((runner_id IS NULL) OR (EXISTS ( SELECT 1
   FROM runners
  WHERE ((runners.id = chat_sessions.runner_id) AND (runners.user_id IN ( SELECT users.id
           FROM users
          WHERE (users.account_id = paid_current_account_id()))))))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = chat_sessions.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_turn_lifecycle_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_turn_lifecycle_events.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_turn_lifecycle_events.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."chat_turns"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_turns.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = chat_turns.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."clarifying_question_progresses"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."collector_runs"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (project_versions
     JOIN projects ON ((projects.id = project_versions.project_id)))
  WHERE ((project_versions.id = collector_runs.project_version_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (project_versions
     JOIN projects ON ((projects.id = project_versions.project_id)))
  WHERE ((project_versions.id = collector_runs.project_version_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."configuration_bundles"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = configuration_bundles.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = configuration_bundles.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."configuration_experiments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."conflict_repair_scope_evidences"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = conflict_repair_scope_evidences.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM issues
  WHERE ((issues.id = conflict_repair_scope_evidences.issue_id) AND (issues.project_id = conflict_repair_scope_evidences.project_id)))) AND (EXISTS ( SELECT 1
   FROM agent_runs
  WHERE ((agent_runs.id = conflict_repair_scope_evidences.agent_run_id) AND (agent_runs.project_id = conflict_repair_scope_evidences.project_id) AND (agent_runs.issue_id = conflict_repair_scope_evidences.issue_id) AND ((agent_runs.external_metadata ->> 'pre_run_head_sha'::text) = (conflict_repair_scope_evidences.pre_run_sha)::text)))) AND ((requested_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = conflict_repair_scope_evidences.requested_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = conflict_repair_scope_evidences.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM issues
  WHERE ((issues.id = conflict_repair_scope_evidences.issue_id) AND (issues.project_id = conflict_repair_scope_evidences.project_id)))) AND (EXISTS ( SELECT 1
   FROM agent_runs
  WHERE ((agent_runs.id = conflict_repair_scope_evidences.agent_run_id) AND (agent_runs.project_id = conflict_repair_scope_evidences.project_id) AND (agent_runs.issue_id = conflict_repair_scope_evidences.issue_id) AND ((agent_runs.external_metadata ->> 'pre_run_head_sha'::text) = (conflict_repair_scope_evidences.pre_run_sha)::text)))) AND ((requested_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = conflict_repair_scope_evidences.requested_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."container_metrics"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = container_metrics.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = container_metrics.agent_run_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."container_pool_entries"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = container_pool_entries.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = container_pool_entries.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."context_intake_questions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = context_intake_questions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = context_intake_questions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_global_catalog_read" ON "public"."context_intake_questions"
      AS PERMISSIVE
      FOR SELECT
      USING ((project_id IS NULL));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."context_intake_responses"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (context_intake_sessions
     JOIN projects ON ((projects.id = context_intake_sessions.project_id)))
  WHERE ((context_intake_sessions.id = context_intake_responses.context_intake_session_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (context_intake_sessions
     JOIN projects ON ((projects.id = context_intake_sessions.project_id)))
  WHERE ((context_intake_sessions.id = context_intake_responses.context_intake_session_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."context_intake_sessions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = context_intake_sessions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = context_intake_sessions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."coordination_experiment_assignments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = coordination_experiment_assignments.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = coordination_experiment_assignments.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."coordination_experiments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."coordination_policies"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = coordination_policies.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = coordination_policies.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."coordination_policy_versions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM coordination_policies
  WHERE ((coordination_policies.id = coordination_policy_versions.coordination_policy_id) AND (coordination_policies.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM coordination_policies
  WHERE ((coordination_policies.id = coordination_policy_versions.coordination_policy_id) AND (coordination_policies.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."cost_budgets"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = cost_budgets.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = cost_budgets.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."decision_record_links"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (decision_records
     JOIN projects ON ((projects.id = decision_records.project_id)))
  WHERE ((decision_records.id = decision_record_links.decision_record_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (decision_records
     JOIN projects ON ((projects.id = decision_records.project_id)))
  WHERE ((decision_records.id = decision_record_links.decision_record_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."decision_records"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = decision_records.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = decision_records.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."decomposition_decisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = decomposition_decisions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = decomposition_decisions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."dependabot_alert_coverages"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."design_amendment_follow_ups"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (design_amendments
     JOIN projects ON ((projects.id = design_amendments.project_id)))
  WHERE ((design_amendments.id = design_amendment_follow_ups.design_amendment_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (design_amendments
     JOIN projects ON ((projects.id = design_amendments.project_id)))
  WHERE ((design_amendments.id = design_amendment_follow_ups.design_amendment_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."design_amendment_pauses"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (design_amendments
     JOIN projects ON ((projects.id = design_amendments.project_id)))
  WHERE ((design_amendments.id = design_amendment_pauses.design_amendment_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (design_amendments
     JOIN projects ON ((projects.id = design_amendments.project_id)))
  WHERE ((design_amendments.id = design_amendment_pauses.design_amendment_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."design_amendments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = design_amendments.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = design_amendments.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."design_artifact_associations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."design_artifact_findings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."design_delivery_authorizations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = design_delivery_authorizations.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM issues
  WHERE ((issues.id = design_delivery_authorizations.issue_id) AND (issues.project_id = design_delivery_authorizations.project_id)))) AND (EXISTS ( SELECT 1
   FROM issues
  WHERE ((issues.id = design_delivery_authorizations.pull_request_id) AND (issues.project_id = design_delivery_authorizations.project_id)))) AND ((authorized_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = design_delivery_authorizations.authorized_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."dispatch_circuit_breakers"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."docker_hosts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."egress_allowlist_entries"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."egress_security_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."exception_incidents"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."execution_audit_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."execution_controls"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (((scope)::text <> 'global'::text) AND ((account_id = paid_current_account_id()) OR ((account_id IS NULL) AND (project_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = execution_controls.project_id) AND (projects.account_id = paid_current_account_id()))))) OR ((account_id IS NULL) AND (runner_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM (runners
     JOIN users ON ((users.id = runners.user_id)))
  WHERE ((runners.id = execution_controls.runner_id) AND (users.account_id = paid_current_account_id()))))) OR ((account_id IS NULL) AND (docker_host_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM docker_hosts
  WHERE ((docker_hosts.id = execution_controls.docker_host_id) AND (docker_hosts.account_id = paid_current_account_id())))))))))
      WITH CHECK ((paid_tenant_bypass() OR (((scope)::text <> 'global'::text) AND ((account_id = paid_current_account_id()) OR ((account_id IS NULL) AND (project_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = execution_controls.project_id) AND (projects.account_id = paid_current_account_id()))))) OR ((account_id IS NULL) AND (runner_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM (runners
     JOIN users ON ((users.id = runners.user_id)))
  WHERE ((runners.id = execution_controls.runner_id) AND (users.account_id = paid_current_account_id()))))) OR ((account_id IS NULL) AND (docker_host_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM docker_hosts
  WHERE ((docker_hosts.id = execution_controls.docker_host_id) AND (docker_hosts.account_id = paid_current_account_id())))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."execution_reservations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK (((paid_tenant_bypass() OR (account_id = paid_current_account_id())) AND (EXISTS ( SELECT 1
   FROM projects p
  WHERE ((p.id = execution_reservations.project_id) AND (p.account_id = execution_reservations.account_id)))) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users u
  WHERE ((u.id = execution_reservations.user_id) AND (u.account_id = execution_reservations.account_id))))) AND ((((kind)::text = 'agent_run'::text) AND (EXISTS ( SELECT 1
   FROM agent_runs a
  WHERE ((a.id = execution_reservations.agent_run_id) AND (a.project_id = execution_reservations.project_id))))) OR (((kind)::text = 'review_dependency_image'::text) AND (EXISTS ( SELECT 1
   FROM review_dependency_builds b
  WHERE ((b.id = execution_reservations.review_dependency_build_id) AND (b.project_id = execution_reservations.project_id) AND (b.account_id = execution_reservations.account_id))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."execution_resource_ledger_entries"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."execution_resources"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id IS NULL) OR (account_id = paid_current_account_id()))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id IS NULL) OR (account_id = paid_current_account_id()))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."execution_usages"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = execution_usages.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = execution_usages.agent_run_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."explicit_preferences"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."external_connector_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = external_connector_events.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = external_connector_events.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."facet_confidence_evaluation_label_revisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((facet_confidence_evaluation_labels labels
     JOIN facet_confidence_evaluations evaluations ON ((evaluations.id = labels.facet_confidence_evaluation_id)))
     JOIN projects ON ((projects.id = evaluations.project_id)))
  WHERE ((labels.id = facet_confidence_evaluation_label_revisions.facet_confidence_evaluation_label_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((facet_confidence_evaluation_labels labels
     JOIN facet_confidence_evaluations evaluations ON ((evaluations.id = labels.facet_confidence_evaluation_id)))
     JOIN projects ON ((projects.id = evaluations.project_id)))
  WHERE ((labels.id = facet_confidence_evaluation_label_revisions.facet_confidence_evaluation_label_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."facet_confidence_evaluation_labels"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (facet_confidence_evaluations e
     JOIN projects ON ((projects.id = e.project_id)))
  WHERE ((e.id = facet_confidence_evaluation_labels.facet_confidence_evaluation_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (facet_confidence_evaluations e
     JOIN projects ON ((projects.id = e.project_id)))
  WHERE ((e.id = facet_confidence_evaluation_labels.facet_confidence_evaluation_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."facet_confidence_evaluations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = facet_confidence_evaluations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = facet_confidence_evaluations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."failure_classifications"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = failure_classifications.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = failure_classifications.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_approval_revisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_approval_revisions.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_approval_revisions.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_completions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_completions.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_completions.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_decisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_decisions.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_decisions.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_design_prs"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_design_prs.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_design_prs.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_facet_assessments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_facet_directions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_facet_evidence"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_facets"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_forward_work_items"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((feature_intent_completions
     JOIN feature_intents ON ((feature_intents.id = feature_intent_completions.feature_intent_id)))
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intent_completions.id = feature_intent_forward_work_items.feature_intent_completion_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((feature_intent_completions
     JOIN feature_intents ON ((feature_intents.id = feature_intent_completions.feature_intent_id)))
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intent_completions.id = feature_intent_forward_work_items.feature_intent_completion_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_issue_dependencies"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((feature_intent_issues
     JOIN feature_intents ON ((feature_intents.id = feature_intent_issues.feature_intent_id)))
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intent_issues.id = feature_intent_issue_dependencies.feature_intent_issue_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((feature_intent_issues
     JOIN feature_intents ON ((feature_intents.id = feature_intent_issues.feature_intent_id)))
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intent_issues.id = feature_intent_issue_dependencies.feature_intent_issue_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_issue_prerequisite_mappings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_issue_prerequisites"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intent_issues"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_issues.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = feature_intent_issues.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."feature_intents"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = feature_intents.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = feature_intents.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."github_installations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."github_tokens"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = github_tokens.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = github_tokens.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."inbox_history_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = inbox_history_events.project_id) AND (projects.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = inbox_history_events.project_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."integration_credentials"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = integration_credentials.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = integration_credentials.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_decisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = intent_conformance_decisions.issue_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = intent_conformance_decisions.actor_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = intent_conformance_decisions.issue_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = intent_conformance_decisions.actor_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_resolutions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = intent_conformance_resolutions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = intent_conformance_resolutions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_review_schedules"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = intent_conformance_review_schedules.issue_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = intent_conformance_review_schedules.issue_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_shadow_evaluation_labels"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (intent_conformance_shadow_evaluations e
     JOIN projects ON ((projects.id = e.project_id)))
  WHERE ((e.id = intent_conformance_shadow_evaluation_labels.shadow_evaluation_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (intent_conformance_shadow_evaluations e
     JOIN projects ON ((projects.id = e.project_id)))
  WHERE ((e.id = intent_conformance_shadow_evaluation_labels.shadow_evaluation_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_shadow_evaluation_runs"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (intent_conformance_shadow_evaluations e
     JOIN projects ON ((projects.id = e.project_id)))
  WHERE ((e.id = intent_conformance_shadow_evaluation_runs.shadow_evaluation_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (intent_conformance_shadow_evaluations e
     JOIN projects ON ((projects.id = e.project_id)))
  WHERE ((e.id = intent_conformance_shadow_evaluation_runs.shadow_evaluation_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_shadow_evaluations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = intent_conformance_shadow_evaluations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = intent_conformance_shadow_evaluations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."intent_conformance_verdicts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = intent_conformance_verdicts.issue_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = intent_conformance_verdicts.issue_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."issue_continuation_requests"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = issue_continuation_requests.issue_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = issue_continuation_requests.issue_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."issue_dependencies"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = issue_dependencies.issue_id) AND (projects.account_id = paid_current_account_id())))) AND ((depends_on_issue_id IS NULL) OR (EXISTS ( SELECT 1
   FROM (issues depends_on_issues
     JOIN projects ON ((projects.id = depends_on_issues.project_id)))
  WHERE ((depends_on_issues.id = issue_dependencies.depends_on_issue_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = issue_dependencies.issue_id) AND (projects.account_id = paid_current_account_id())))) AND ((depends_on_issue_id IS NULL) OR (EXISTS ( SELECT 1
   FROM (issues depends_on_issues
     JOIN projects ON ((projects.id = depends_on_issues.project_id)))
  WHERE ((depends_on_issues.id = issue_dependencies.depends_on_issue_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."issue_merge_subscriptions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = issue_merge_subscriptions.issue_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = issue_merge_subscriptions.user_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = issue_merge_subscriptions.issue_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = issue_merge_subscriptions.user_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."issues"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = issues.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = issues.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_artifacts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_artifacts.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_artifacts.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_audit_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_audit_events.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_audit_events.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_chunks"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_chunks.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_chunks.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_links"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (knowledge_chunks
     JOIN projects ON ((projects.id = knowledge_chunks.project_id)))
  WHERE ((knowledge_chunks.id = knowledge_links.source_chunk_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (knowledge_chunks
     JOIN projects ON ((projects.id = knowledge_chunks.project_id)))
  WHERE ((knowledge_chunks.id = knowledge_links.target_chunk_id) AND (projects.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM (knowledge_chunks
     JOIN projects ON ((projects.id = knowledge_chunks.project_id)))
  WHERE ((knowledge_chunks.id = knowledge_links.source_chunk_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (knowledge_chunks
     JOIN projects ON ((projects.id = knowledge_chunks.project_id)))
  WHERE ((knowledge_chunks.id = knowledge_links.target_chunk_id) AND (projects.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_recommendations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_recommendations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_recommendations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_runs"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_runs.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_runs.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."knowledge_usage_stats"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_usage_stats.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = knowledge_usage_stats.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."layered_verification_check_results"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (layered_verification_obligations o
     JOIN projects ON ((projects.id = o.project_id)))
  WHERE ((o.id = layered_verification_check_results.obligation_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (layered_verification_obligations o
     JOIN projects ON ((projects.id = o.project_id)))
  WHERE ((o.id = layered_verification_check_results.obligation_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."layered_verification_correspondence_claims"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (layered_verification_obligations o
     JOIN projects ON ((projects.id = o.project_id)))
  WHERE ((o.id = layered_verification_correspondence_claims.obligation_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (layered_verification_obligations o
     JOIN projects ON ((projects.id = o.project_id)))
  WHERE ((o.id = layered_verification_correspondence_claims.obligation_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."layered_verification_findings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = layered_verification_findings.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = layered_verification_findings.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."layered_verification_obligations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = layered_verification_obligations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = layered_verification_obligations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."layered_verification_review_approvals"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (layered_verification_review_packages p
     JOIN projects ON ((projects.id = p.project_id)))
  WHERE ((p.id = layered_verification_review_approvals.package_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (layered_verification_review_packages p
     JOIN projects ON ((projects.id = p.project_id)))
  WHERE ((p.id = layered_verification_review_approvals.package_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."layered_verification_review_packages"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = layered_verification_review_packages.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = layered_verification_review_packages.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."linear_tokens"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = linear_tokens.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = linear_tokens.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."llm_output_metrics"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."main_ci_states"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = main_ci_states.project_id) AND (projects.account_id = main_ci_states.account_id)))) AND ((repair_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM agent_runs
  WHERE ((agent_runs.id = main_ci_states.repair_run_id) AND (agent_runs.project_id = main_ci_states.project_id))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = main_ci_states.project_id) AND (projects.account_id = main_ci_states.account_id)))) AND ((repair_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM agent_runs
  WHERE ((agent_runs.id = main_ci_states.repair_run_id) AND (agent_runs.project_id = main_ci_states.project_id))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."maintenance_finding_occurrences"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."maintenance_findings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."maintenance_reports"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."marketplace_entries"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."mcp_server_definitions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."model_selections"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = model_selections.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = model_selections.agent_run_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."notification_rule_states"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."notifications"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = notifications.user_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = notifications.user_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."onboarding_steps"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."orchestration_decisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = orchestration_decisions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = orchestration_decisions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."orchestration_strategies"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."outcome_feedback_histories"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."outcome_feedbacks"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."page_load_measurements"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."page_load_regression_findings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."partial_closeout_projection_entries"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = partial_closeout_projection_entries.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = partial_closeout_projection_entries.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."partial_closeout_projections"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = partial_closeout_projections.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = partial_closeout_projections.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."pending_install_claims"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."personal_access_tokens"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."pr_templates"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = pr_templates.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = pr_templates.user_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = pr_templates.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = pr_templates.user_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."pre_commit_requirements"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = pre_commit_requirements.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = pre_commit_requirements.user_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = pre_commit_requirements.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = pre_commit_requirements.user_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."preview_sessions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = preview_sessions.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = preview_sessions.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_baselines"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_baselines.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_baselines.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_convention_detections"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_convention_detections.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_convention_detections.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_convention_overrides"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_convention_overrides.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_convention_overrides.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_convention_recommendations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_convention_recommendations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_convention_recommendations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_delegation_intent_checkpoints"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = project_delegation_intent_checkpoints.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (feature_intents
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((feature_intents.id = project_delegation_intent_checkpoints.feature_intent_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_delegation_intent_settlements"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM ((project_delegation_intent_checkpoints
     JOIN feature_intents ON ((feature_intents.id = project_delegation_intent_checkpoints.feature_intent_id)))
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((project_delegation_intent_checkpoints.id = project_delegation_intent_settlements.intent_checkpoint_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_delegation_intent_settlements.settled_by_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM ((project_delegation_intent_checkpoints
     JOIN feature_intents ON ((feature_intents.id = project_delegation_intent_checkpoints.feature_intent_id)))
     JOIN projects ON ((projects.id = feature_intents.project_id)))
  WHERE ((project_delegation_intent_checkpoints.id = project_delegation_intent_settlements.intent_checkpoint_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_delegation_intent_settlements.settled_by_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_delegation_postures"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_delegation_postures.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((selected_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_delegation_postures.selected_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_delegation_postures.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((selected_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_delegation_postures.selected_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_mcp_servers"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_mcp_servers.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM mcp_server_definitions
  WHERE ((mcp_server_definitions.id = project_mcp_servers.mcp_server_definition_id) AND (mcp_server_definitions.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_mcp_servers.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM mcp_server_definitions
  WHERE ((mcp_server_definitions.id = project_mcp_servers.mcp_server_definition_id) AND (mcp_server_definitions.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_memberships"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_memberships.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_memberships.user_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_memberships.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_memberships.user_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_publication_tokens"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_publication_tokens.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_publication_tokens.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_publication_tokens.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = project_publication_tokens.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_service_containers"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_service_containers.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM service_containers
  WHERE ((service_containers.id = project_service_containers.service_container_id) AND (service_containers.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_service_containers.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM service_containers
  WHERE ((service_containers.id = project_service_containers.service_container_id) AND (service_containers.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."project_versions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_versions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = project_versions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."projects"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((EXISTS ( SELECT 1
   FROM github_tokens
  WHERE ((github_tokens.id = projects.github_token_id) AND (github_tokens.account_id = paid_current_account_id())))) OR (EXISTS ( SELECT 1
   FROM github_installations
  WHERE ((github_installations.id = projects.github_installation_id) AND (github_installations.account_id = paid_current_account_id()))))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = projects.created_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((EXISTS ( SELECT 1
   FROM github_tokens
  WHERE ((github_tokens.id = projects.github_token_id) AND (github_tokens.account_id = paid_current_account_id())))) OR (EXISTS ( SELECT 1
   FROM github_installations
  WHERE ((github_installations.id = projects.github_installation_id) AND (github_installations.account_id = paid_current_account_id()))))) AND ((created_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = projects.created_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."prompt_versions"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = prompt_versions.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."prompt_versions"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = prompt_versions.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."prompt_versions"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = prompt_versions.prompt_id) AND ((prompts.account_id IS NULL) OR (prompts.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."prompt_versions"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = prompt_versions.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM prompts
  WHERE ((prompts.id = prompt_versions.prompt_id) AND (prompts.account_id = paid_current_account_id()) AND ((prompts.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."prompts"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."prompts"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."prompts"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR ((account_id IS NULL) OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id())))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."prompts"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = prompts.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."provider_api_keys"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = provider_api_keys.user_id) AND (users.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = provider_api_keys.user_id) AND (users.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."provider_identity_mappings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."provisioning_intents"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = provisioning_intents.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((agent_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = provisioning_intents.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = provisioning_intents.project_id) AND (projects.account_id = paid_current_account_id()))))) AND ((agent_run_id IS NULL) OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = provisioning_intents.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."pull_request_implementation_links"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((issues pull_requests
     JOIN issues source_issues ON (((source_issues.id = pull_request_implementation_links.issue_id) AND (source_issues.project_id = pull_requests.project_id))))
     JOIN projects ON ((projects.id = pull_requests.project_id)))
  WHERE ((pull_requests.id = pull_request_implementation_links.pull_request_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM ((issues pull_requests
     JOIN issues source_issues ON (((source_issues.id = pull_request_implementation_links.issue_id) AND (source_issues.project_id = pull_requests.project_id))))
     JOIN projects ON ((projects.id = pull_requests.project_id)))
  WHERE ((pull_requests.id = pull_request_implementation_links.pull_request_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."quality_gate_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_gate_events.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_gate_events.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."quality_metrics"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = quality_metrics.agent_run_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = quality_metrics.agent_run_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."quality_pause_events"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_pause_events.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_pause_events.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."quality_recovery_actions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_recovery_actions.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_recovery_actions.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."quality_thresholds"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_thresholds.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = quality_thresholds.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."remediation_decisions"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."review_dependency_builds"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."roi_benchmarks"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = roi_benchmarks.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = roi_benchmarks.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."runner_auth_attempts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = runner_auth_attempts.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = runner_auth_attempts.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."runner_auth_materializations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = runner_auth_materializations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = runner_auth_materializations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."runner_credentials"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."runner_states"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = runner_states.user_id) AND (users.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = runner_states.user_id) AND (users.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."runners"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = runners.user_id) AND (users.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = runners.user_id) AND (users.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."scaling_experiment_assignments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = scaling_experiment_assignments.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = scaling_experiment_assignments.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."scaling_experiments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = scaling_experiments.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = scaling_experiments.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."scaling_observations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = scaling_observations.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = scaling_observations.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."service_container_metrics"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM service_containers
  WHERE ((service_containers.id = service_container_metrics.service_container_id) AND (service_containers.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM service_containers
  WHERE ((service_containers.id = service_container_metrics.service_container_id) AND (service_containers.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."service_containers"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."shared_delivery_evidence_associations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = shared_delivery_evidence_associations.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = shared_delivery_evidence_associations.issue_id) AND (issues.project_id = shared_delivery_evidence_associations.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (issues pull_requests
     JOIN projects ON ((projects.id = pull_requests.project_id)))
  WHERE ((pull_requests.id = shared_delivery_evidence_associations.pull_request_id) AND (pull_requests.project_id = shared_delivery_evidence_associations.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((authorized_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = shared_delivery_evidence_associations.authorized_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."staged_closeout_enrollments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = staged_closeout_enrollments.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((reviewed_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_enrollments.reviewed_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = staged_closeout_enrollments.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((reviewed_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_enrollments.reviewed_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."staged_closeout_mappings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = staged_closeout_mappings.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = staged_closeout_mappings.issue_id) AND (issues.project_id = staged_closeout_mappings.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM staged_closeout_enrollments
  WHERE ((staged_closeout_enrollments.id = staged_closeout_mappings.staged_closeout_enrollment_id) AND (staged_closeout_enrollments.project_id = staged_closeout_mappings.project_id) AND (staged_closeout_enrollments.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_mappings.reviewed_by_id) AND (users.account_id = paid_current_account_id())))) AND ((invalidated_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_mappings.invalidated_by_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = staged_closeout_mappings.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM (issues
     JOIN projects ON ((projects.id = issues.project_id)))
  WHERE ((issues.id = staged_closeout_mappings.issue_id) AND (issues.project_id = staged_closeout_mappings.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM staged_closeout_enrollments
  WHERE ((staged_closeout_enrollments.id = staged_closeout_mappings.staged_closeout_enrollment_id) AND (staged_closeout_enrollments.project_id = staged_closeout_mappings.project_id) AND (staged_closeout_enrollments.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_mappings.reviewed_by_id) AND (users.account_id = paid_current_account_id())))) AND ((invalidated_by_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_mappings.invalidated_by_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."staged_closeout_policy_amendments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = staged_closeout_policy_amendments.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM staged_closeout_mappings
  WHERE ((staged_closeout_mappings.id = staged_closeout_policy_amendments.staged_closeout_mapping_id) AND (staged_closeout_mappings.project_id = staged_closeout_policy_amendments.project_id) AND (staged_closeout_mappings.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_policy_amendments.reviewed_by_id) AND (users.account_id = paid_current_account_id())))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = staged_closeout_policy_amendments.project_id) AND (projects.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM staged_closeout_mappings
  WHERE ((staged_closeout_mappings.id = staged_closeout_policy_amendments.staged_closeout_mapping_id) AND (staged_closeout_mappings.project_id = staged_closeout_policy_amendments.project_id) AND (staged_closeout_mappings.account_id = paid_current_account_id())))) AND (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = staged_closeout_policy_amendments.reviewed_by_id) AND (users.account_id = paid_current_account_id())))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."strategies"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."strategies"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."strategies"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR ((account_id IS NULL) OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id())))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."strategies"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."strategy_experiment_assignments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM strategy_experiments
  WHERE ((strategy_experiments.id = strategy_experiment_assignments.strategy_experiment_id) AND (strategy_experiments.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM strategy_experiments
  WHERE ((strategy_experiments.id = strategy_experiment_assignments.strategy_experiment_id) AND (strategy_experiments.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."strategy_experiment_variants"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM strategy_experiments
  WHERE ((strategy_experiments.id = strategy_experiment_variants.strategy_experiment_id) AND (strategy_experiments.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM strategy_experiments
  WHERE ((strategy_experiments.id = strategy_experiment_variants.strategy_experiment_id) AND (strategy_experiments.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."strategy_experiments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."strategy_versions"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM strategies
  WHERE ((strategies.id = strategy_versions.strategy_id) AND (strategies.account_id = paid_current_account_id()) AND ((strategies.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND ((created_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.created_by_user_id) AND (users.account_id = paid_current_account_id()))))) AND ((promoted_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.promoted_by_user_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."strategy_versions"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM strategies
  WHERE ((strategies.id = strategy_versions.strategy_id) AND (strategies.account_id = paid_current_account_id()) AND ((strategies.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND ((created_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.created_by_user_id) AND (users.account_id = paid_current_account_id()))))) AND ((promoted_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.promoted_by_user_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."strategy_versions"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM strategies
  WHERE ((strategies.id = strategy_versions.strategy_id) AND ((strategies.account_id IS NULL) OR ((strategies.account_id = paid_current_account_id()) AND ((strategies.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id()))))))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."strategy_versions"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM strategies
  WHERE ((strategies.id = strategy_versions.strategy_id) AND (strategies.account_id = paid_current_account_id()) AND ((strategies.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND ((created_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.created_by_user_id) AND (users.account_id = paid_current_account_id()))))) AND ((promoted_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.promoted_by_user_id) AND (users.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((EXISTS ( SELECT 1
   FROM strategies
  WHERE ((strategies.id = strategy_versions.strategy_id) AND (strategies.account_id = paid_current_account_id()) AND ((strategies.project_id IS NULL) OR (EXISTS ( SELECT 1
           FROM projects
          WHERE ((projects.id = strategies.project_id) AND (projects.account_id = paid_current_account_id())))))))) AND ((created_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.created_by_user_id) AND (users.account_id = paid_current_account_id()))))) AND ((promoted_by_user_id IS NULL) OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = strategy_versions.promoted_by_user_id) AND (users.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."style_guide_ab_tests"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_delete" ON "public"."style_guides"
      AS PERMISSIVE
      FOR DELETE
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = style_guides.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_insert" ON "public"."style_guides"
      AS PERMISSIVE
      FOR INSERT
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = style_guides.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_select" ON "public"."style_guides"
      AS PERMISSIVE
      FOR SELECT
      USING ((paid_tenant_bypass() OR ((account_id IS NULL) OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = style_guides.project_id) AND (projects.account_id = paid_current_account_id())))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation_update" ON "public"."style_guides"
      AS PERMISSIVE
      FOR UPDATE
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = style_guides.project_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND ((project_id IS NULL) OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = style_guides.project_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."supervisor_incident_audits"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."supervisor_incidents"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."supervisor_snapshots"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."tenant_settings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."time_limit_recovery_grants"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."token_usages"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (((agent_run_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = token_usages.agent_run_id) AND (projects.account_id = paid_current_account_id()))))) OR ((knowledge_run_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM (knowledge_runs
     JOIN projects ON ((projects.id = knowledge_runs.project_id)))
  WHERE ((knowledge_runs.id = token_usages.knowledge_run_id) AND (projects.account_id = paid_current_account_id()))))) OR ((chat_session_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = token_usages.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR (((agent_run_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM (agent_runs
     JOIN projects ON ((projects.id = agent_runs.project_id)))
  WHERE ((agent_runs.id = token_usages.agent_run_id) AND (projects.account_id = paid_current_account_id()))))) OR ((knowledge_run_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM (knowledge_runs
     JOIN projects ON ((projects.id = knowledge_runs.project_id)))
  WHERE ((knowledge_runs.id = token_usages.knowledge_run_id) AND (projects.account_id = paid_current_account_id()))))) OR ((chat_session_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM chat_sessions
  WHERE ((chat_sessions.id = token_usages.chat_session_id) AND (chat_sessions.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."tracker_configurations"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((((configurable_type)::text = 'Account'::text) AND (configurable_id = paid_current_account_id())) OR (((configurable_type)::text = 'Project'::text) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = tracker_configurations.configurable_id) AND (projects.account_id = paid_current_account_id()))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((((configurable_type)::text = 'Account'::text) AND (configurable_id = paid_current_account_id())) OR (((configurable_type)::text = 'Project'::text) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = tracker_configurations.configurable_id) AND (projects.account_id = paid_current_account_id()))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."trusted_measurement_attempts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = trusted_measurement_attempts.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((issue_id IS NULL) OR (EXISTS ( SELECT 1
   FROM issues
  WHERE ((issues.id = trusted_measurement_attempts.issue_id) AND (issues.project_id = trusted_measurement_attempts.project_id))))))))
      WITH CHECK ((paid_tenant_bypass() OR ((account_id = paid_current_account_id()) AND (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = trusted_measurement_attempts.project_id) AND (projects.account_id = paid_current_account_id())))) AND ((issue_id IS NULL) OR (EXISTS ( SELECT 1
   FROM issues
  WHERE ((issues.id = trusted_measurement_attempts.issue_id) AND (issues.project_id = trusted_measurement_attempts.project_id))))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."trusted_provider_identities"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."user_settings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = user_settings.user_id) AND (users.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM users
  WHERE ((users.id = user_settings.user_id) AND (users.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."users"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_item_assignment_overrides"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_item_assignments"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_item_lifecycle_conflicts"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_item_lifecycle_mappings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_item_project_mapping_targets"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM work_item_project_mappings
  WHERE ((work_item_project_mappings.id = work_item_project_mapping_targets.work_item_project_mapping_id) AND (work_item_project_mappings.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM work_item_project_mappings
  WHERE ((work_item_project_mappings.id = work_item_project_mapping_targets.work_item_project_mapping_id) AND (work_item_project_mappings.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_item_project_mappings"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."work_items"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (account_id = paid_current_account_id())))
      WITH CHECK ((paid_tenant_bypass() OR (account_id = paid_current_account_id())));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."workflow_states"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = workflow_states.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = workflow_states.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL

  execute <<~SQL
    CREATE POLICY "tenant_isolation" ON "public"."worktrees"
      AS PERMISSIVE
      FOR ALL
      USING ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = worktrees.project_id) AND (projects.account_id = paid_current_account_id()))))))
      WITH CHECK ((paid_tenant_bypass() OR (EXISTS ( SELECT 1
   FROM projects
  WHERE ((projects.id = worktrees.project_id) AND (projects.account_id = paid_current_account_id()))))));
  SQL
end
