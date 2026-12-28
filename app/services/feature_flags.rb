# frozen_string_literal: true

class FeatureFlags
  Definition = Data.define(:name, :owner, :intent, :rollout_plan, :cleanup_criteria, :disable_guard) do
    # A flag whose disable mutation can strand guarded state declares a
    # disable guard: an object answering protect_disable(project:, actor:)
    # and protect_tenant_features(account:, features:), both yielding the
    # mutation inside their protection and raising RollbackBlockedError on
    # refusal. Defaults to nil so ordinary flags mutate unchanged.
    def initialize(name:, owner:, intent:, rollout_plan:, cleanup_criteria:, disable_guard: nil)
      super
    end
  end

  UnknownFlagError = Class.new(ArgumentError)
  InvalidActorError = Class.new(ArgumentError)
  InvalidPercentageError = Class.new(ArgumentError)

  # Raised when a flag's disable guard refuses a rollback. The message is
  # actionable and #details carries an inspectable reason payload.
  class RollbackBlockedError < StandardError
    attr_reader :details

    def initialize(message = nil, details: {})
      super(message)
      @details = details
    end
  end

  # @spec SETTINGS-COPY-001
  DEFINITIONS = {
    paired_pr_repairs: Definition.new(
      name: :paired_pr_repairs,
      owner: "focused-agent-runs",
      intent: "Let one automatic repair address matching CI and review findings on the same revision.",
      rollout_plan: "Default-off. Enable per project and compare repair time, follow-ups and regressions per merged PR.",
      cleanup_criteria: "Remove the pilot flag after evaluating separate CI and review outcomes."
    ),
    outcome_feedback: Definition.new(
      name: :outcome_feedback,
      owner: "outcome-feedback",
      intent: "Collect revision-bound human outcome feedback without changing execution, merge, release, or quality-metric authority.",
      rollout_plan: "Default-off; enable only for an authorized pilot project after persistence, tenant isolation, API/agent parity, and rollback preservation are verified. Disabling stops new collection and preserves feedback history.",
      cleanup_criteria: "Remove only after pilot closeout verifies the feedback workflow, rollback, attribution, and separate-evidence reporting boundaries."
    ),
    central_execution_admission: Definition.new(
      name: :central_execution_admission,
      owner: "execution-admission",
      intent: "Route approved execution requests through scheduler-owned reservations and fenced provisioning.",
      rollout_plan: "Default-off. Enable only verified adapters after shared accounting, failure recovery and ownership checks pass. Strict activation requires the complete producer inventory; rollback stops new converted work and preserves existing ownership and cleanup.",
      cleanup_criteria: "Remove only after central admission and protected interactive capacity are accepted for every supported producer."
    ),
    prepared_review_dependency_builds: Definition.new(
      name: :prepared_review_dependency_builds,
      owner: "container-runtime",
      intent: "Authorize confirmed isolated dependency preparation and artifact registration without enabling review selection.",
      rollout_plan: "Default-off. Enable for a named project and finite build approval; keep prepared_review_dependencies off until build, native/boot and publication preflight passes.",
      cleanup_criteria: "Remove after preparation and review selection have completed their separate operating gates."
    ),
    automatic_prepared_review_dependencies: Definition.new(
      name: :automatic_prepared_review_dependencies,
      owner: "container-runtime",
      intent: "Select compatible registered dependency images for ordinary automatic PR reviews.",
      rollout_plan: "Default-off. Enable per project after exact-input selection, fresh checkout verification and recorded environment-stop acceptance; explicit TIA pilot and build flags remain independent.",
      cleanup_criteria: "Remove after automatic prepared review admission is accepted as the supported default."
    ),
    prepared_review_dependencies: Definition.new(
      name: :prepared_review_dependencies,
      owner: "container-runtime",
      intent: "Opt individual Paid PR reviews into prepared locked dependency images.",
      rollout_plan: "Default-off. Enable a named pilot review only after successful build, fresh native/boot checks, cleanup and exact artifact publication; broader use requires its current-head review result.",
      cleanup_criteria: "Remove after the prepared-image pilot is accepted as a supported default."
    ),
    prepared_closeout_dependencies: Definition.new(
      name: :prepared_closeout_dependencies,
      owner: "container-runtime",
      intent: "Select reviewed registered prepared dependency images for native merged-revision closeout verification environments.",
      rollout_plan: "Default-off. Enable a named project only after an exact-input registered image exists; selections are pinned per run and verified against the merged target before the recipe runs. Disabling invalidates a pinned selection while unselected runs retain the ordinary isolated closeout environment.",
      cleanup_criteria: "Remove after prepared native closeout selection is accepted as the supported default."
    ),
    question_exploration: Definition.new(
      name: :question_exploration,
      owner: "question-exploration",
      intent: "Gate the question-centered chat exploration surfaces.",
      rollout_plan: "Default-off; enable selected projects only after linked-chat, authorization, and durable-progress behavior are verified.",
      cleanup_criteria: "Remove only after question exploration is the default for every project."
    ),
    confidence_driven_delivery: Definition.new(
      name: :confidence_driven_delivery,
      owner: "confidence-driven-delivery",
      intent: "Gate confidence-driven feature enrollment until the P10 admission, P11 policy-specific review, and P12 completion path are integrated and verified together.",
      rollout_plan: "Default-off. Enable for an authorized pilot project only after the P10–P12 integration checks pass and the project enforces the policy-specific conformance review (approved_intent_amendments plus intent_conformance_enforcement, so every confidence-driven PR is reviewed against its admitted baseline; shadow review alone never enables enrollment); project enrollment remains an independent, auditable choice. Disabling the flag preserves existing policy snapshots, held work, evidence, and active runs.",
      cleanup_criteria: "Remove only after the final acceptance audit verifies the integrated delivery path as the default for every project."
    ),
    context_intake_agent_questions: Definition.new(
      name: :context_intake_agent_questions,
      owner: "context-intake",
      intent: "Enable LLM-generated follow-up questions during the business context wizard",
      rollout_plan: "Per-tenant opt-in via tenant_settings.features, then percentage-of-actors rollout",
      cleanup_criteria: "Remove when AI-generated questions are the default for all tenants"
    ),
    managed_subscription_runner_auth: Definition.new(
      name: :managed_subscription_runner_auth,
      owner: "runner-auth",
      intent: "Gate managed RunnerCredential authentication for subscription runners until remote cutover.",
      rollout_plan: "Shadow read-only by default; opt-in per tenant via tenant_settings.features; default-on after telemetry proves reliability versus legacy host-mounted auth.",
      cleanup_criteria: "Remove once managed auth is the default for all subscription runners and legacy host-mounted paths are documented as local-only escape hatches."
    ),
    execution_runner_enabled: Definition.new(
      name: :execution_runner_enabled,
      owner: "container-runtime",
      intent: "Route agent-run container operations through the execution runner instead of direct container provisioning.",
      rollout_plan: "Opt-in per tenant via tenant_settings.features; default-off until Phase A–C migration is complete.",
      cleanup_criteria: "Remove once all orchestration callers use the runner interface and direct Containers::Provision calls are retired."
    ),
    prompt_assembly: Definition.new(
      name: :prompt_assembly,
      owner: "prompt-assembly",
      intent: "Route PR prompt construction and runner-time goal wrappers through PromptAssembly instead of legacy prompt builders.",
      rollout_plan: "Default-off; opt in per tenant or project, then percentage-of-actors only after completion, loop, token, failure, and merge metrics improve or match legacy.",
      cleanup_criteria: "Remove only after measured A/B validation makes PromptAssembly the default for all tenants."
    ),
    prompt_assembly_shadow_compare: Definition.new(
      name: :prompt_assembly_shadow_compare,
      owner: "prompt-assembly",
      intent: "Build both legacy and PromptAssembly PR prompts for the same run input and persist a capped data-only comparison without changing the served prompt.",
      rollout_plan: "Default-off; enable only for scoped prompt investigation because it builds the alternate prompt path.",
      cleanup_criteria: "Remove once PromptAssembly parity is proven or a dedicated prompt comparison UI exists."
    ),
    runner_model_policy_form: Definition.new(
      name: :runner_model_policy_form,
      owner: "runner-config",
      intent: "Gate the runner form that derives provider choice from API keys and uses catalog-backed model selection for direct-outbound runners.",
      rollout_plan: "Default-off; opt in per tenant via tenant_settings.features, then expand after form parity metrics match or beat the legacy flow.",
      cleanup_criteria: "Remove once the catalog-backed runner model form is the default and the legacy direct-outbound form path is retired."
    ),
    intent_conformance_enforcement: Definition.new(
      name: :intent_conformance_enforcement,
      owner: "intent-conformance",
      intent: "Gate the intent-conformance auto-merge signal and Inbox decision lane behind a per-project rollout until the feature operating mode owns the policy.",
      rollout_plan: "Default-off; normal review scheduling requires this flag together with approved_intent_amendments, while read-only shadow evaluation requires intent_conformance_shadow_review alone. Expand per tenant or project via tenant_settings.features only after verdict accuracy is measured against representative accepted and intentionally drifted pull requests, and only for features with populated approved design-document paths.",
      cleanup_criteria: "Remove once the feature operating mode owns conformance enforcement instead of this standalone flag."
    ),
    intent_conformance_shadow_review: Definition.new(
      name: :intent_conformance_shadow_review,
      owner: "intent-conformance",
      intent: "Run the independent reviewer and retain its verdicts for evaluation without enabling the auto-merge signal, final merge guard, or design-amendment flow.",
      rollout_plan: "Default-off; enable only for a named project after the representative corpus is adjudicated. Keep intent_conformance_enforcement and approved_intent_amendments disabled throughout shadow evaluation.",
      cleanup_criteria: "Remove after promotion criteria are met, enforcement is enabled with its merge guard, and temporary shadow-only scheduling is no longer needed."
    ),
    approved_intent_amendments: Definition.new(
      name: :approved_intent_amendments,
      owner: "approved-intent-conformance",
      intent: "Gate the design-amendment flow: product-level drift routes through amended design PRs, human approval, and merge, pausing affected feature work when its approved revision changes.",
      rollout_plan: "Default-off; this flag and intent_conformance_enforcement together enable normal review scheduling and the final merge guard. Read-only shadow evaluation instead requires intent_conformance_shadow_review alone. Expand per tenant only after verdict accuracy is measured against representative accepted and intentionally drifted pull requests, and only for features with approved design-document paths. Fold this into the feature operating mode when it owns the policy.",
      cleanup_criteria: "Remove once the operating mode setting owns the gate and every amendment-capable project is enrolled through that mode."
    ),
    apple_verification_workers: Definition.new(
      name: :apple_verification_workers,
      owner: "apple-verification",
      intent: "Gate macOS guest verification until immutable images and the Paid-controlled network boundary pass pilot isolation checks.",
      rollout_plan: "Default-off; operators opt in selected pilot projects only after the approved worker profile, proxy, DNS, and isolation smoke tests pass.",
      cleanup_criteria: "Remove only after the closeout audit approves broad Apple-worker enablement."
    ),
    marketplace_tool_sidecars: Definition.new(
      name: :marketplace_tool_sidecars,
      owner: "marketplace-runtime",
      intent: "Gate hardened per-run tool sidecars so they provision only behind per-tenant opt-in.",
      rollout_plan: "Default-off; opt in per tenant via tenant_settings.features; expand after the hardened HostConfig, image gate, and PAID_SERVICE_HARDENING override path are exercised end-to-end.",
      cleanup_criteria: "Remove once the closeout audit verifies the hardened provisioning path is complete, image gating is enforced, and pilot tenants have run tool-attached runs without incident."
    ),
    automation_phases: Definition.new(
      name: :automation_phases,
      owner: "automation-phases",
      intent: "Gate phase project defaults, explicit continuation grants, execution enforcement, and Inbox phase relevance plus personal removal.",
      rollout_plan: "Default-off; enable a pilot project only after phase mappings, capability configuration, grant storage, and Inbox classification are validated together. Block rollback for a project with active grants until they finish or are revoked and its queued work is reconciled.",
      cleanup_criteria: "Remove after closeout verifies migration and complete execution-path coverage.",
      disable_guard: Automation::Phases::RollbackProtection
    ),
    partial_closeout_lane_read_model: Definition.new(
      name: :partial_closeout_lane_read_model,
      owner: "partial-closeout-recovery",
      intent: "Read the partial-closeout Inbox lane from a persisted display-only stall projection.",
      rollout_plan: "Default-off; enable selected projects only after projection recomputation, live-admission fallback, and Inbox parity checks pass.",
      cleanup_criteria: "Remove after the persisted projection is the default for every project and its live fallback remains covered."
    ),
    project_delegation: Definition.new(
      name: :project_delegation,
      owner: "project-delegation",
      intent: "Gate shared project-delegation read surfaces while the effective-policy projection is validated.",
      rollout_plan: "Default-off; enable selected projects only after the delegation projection and all settings, Inbox, API, and MCP consumers are verified together.",
      cleanup_criteria: "Remove after the project-delegation pilot validates surface parity and rollback behavior."
    ),
    project_delegation_expansion: Definition.new(
      name: :project_delegation_expansion,
      owner: "project-delegation",
      intent: "Gate default broadening of project delegation until pilot thresholds are met.",
      rollout_plan: "Default-off; enable only after the canonical security assessment producer supplies the admission snapshot, at least 30 completed issues over 14 days, and human review of the evidence; until that producer exists, enabling this flag fails every delegated admission closed.",
      cleanup_criteria: "Remove after the pilot closeout records an approved default posture."
    ),
    layered_verification_add_on: Definition.new(
      name: :layered_verification_add_on,
      owner: "layered-verification",
      intent: "Gate the audit-only layered-verification add-on while its authority, evidence, and operation boundaries are validated.",
      rollout_plan: "Default-off; enable selected tenant projects only after shared UI, chat, MCP, authorization, and host-check paths are verified together.",
      cleanup_criteria: "Remove only after closeout establishes a safe default and migrates any remaining tenant configuration."
    ),
    unified_work_items: Definition.new(
      name: :unified_work_items,
      owner: "unified-work-items",
      intent: "Gate provider-neutral work-item surfaces while tracker providers migrate from GitHub issue contracts.",
      rollout_plan: "Default-off; enable only for selected account and project combinations through tenant_settings.features or a project actor gate after provider identity, lifecycle, and relationship parity are verified.",
      cleanup_criteria: "Remove only after every supported tracker uses the unified work-item contract and the GitHub compatibility path is retired."
    ),
    maintenance_runs: Definition.new(
      name: :maintenance_runs,
      owner: "maintenance-runs",
      intent: "Gate manual maintenance-run admission (UI, API, and MCP) and future scheduled maintenance dispatch behind per-tenant opt-in.",
      rollout_plan: "Default-off; opt in per tenant via tenant_settings.features. Disabling admission preserves existing maintenance reports and active-run cancellation; remove only after focused audits, report outcomes, tool isolation, recurrence and deduplication, and UI/API parity are verified.",
      cleanup_criteria: "Remove only after the default posture is approved; recurring schedules stay explicitly opt-in."
    ),
    operational_supervisor: Definition.new(
      name: :operational_supervisor,
      owner: "operational-supervisor",
      intent: "Gate default-off, project-scoped shadow observation of sanitized delivery-health facts.",
      rollout_plan: "Default-off; enable only for selected projects after snapshot boundaries, incident persistence, authorization, projections, and supervisor health checks are verified. Disabling stops future observation while retaining sanitized audit evidence.",
      cleanup_criteria: "Remove only after final acceptance verifies the approved default posture, retention, reconciliation, and any separately authorized mitigation path."
    )
  }.freeze

  class << self
    def definitions
      DEFINITIONS.values
    end

    def definition(flag_name)
      DEFINITIONS.fetch(flag_name.to_sym)
    rescue KeyError
      raise UnknownFlagError, "Unknown feature flag: #{flag_name}"
    end

    def enabled?(flag_name, project: nil, actor: nil)
      enabled_value(flag_name, project:, actor:)
    end

    def partial_closeout_lane_read_model_enabled?(project:)
      enabled_value(:partial_closeout_lane_read_model, project:)
    end

    def enabled_value(flag_name, project:, actor: nil)
      tenant_value = tenant_override(flag_name, project:)
      return tenant_value unless tenant_value.nil?

      resolved_actor = resolve_actor(project:, actor:)
      return feature(flag_name).enabled? unless resolved_actor

      feature(flag_name).enabled?(resolved_actor)
    end
    private :enabled_value

    def enable!(flag_name, project: nil, actor: nil)
      resolved_actor = resolve_actor(project:, actor:)
      return feature(flag_name).enable unless resolved_actor

      feature(flag_name).enable(resolved_actor).tap do
        enqueue_partial_closeout_projection(flag_name, project)
      end
    end

    def disable!(flag_name, project: nil, actor: nil)
      resolved_actor = resolve_actor(project:, actor:)
      disable_guard = definition(flag_name).disable_guard
      # @spec AUTOMATION-PHASES-014
      return perform_disable(flag_name, resolved_actor) unless disable_guard

      disable_guard.protect_disable(project:, actor:) { perform_disable(flag_name, resolved_actor) }
    end

    def enable_percentage_of_actors(flag_name, percentage)
      update_percentage_gate(feature(flag_name), :actors, percentage)
    end

    def disable_percentage_of_actors(flag_name)
      feature(flag_name).disable_percentage_of_actors
    end

    def enable_percentage_of_time(flag_name, percentage)
      update_percentage_gate(feature(flag_name), :time, percentage)
    end

    def disable_percentage_of_time(flag_name)
      feature(flag_name).disable_percentage_of_time
    end

    def rollout_status(flag_name)
      flipper_feature = feature(flag_name)

      {
        boolean: flipper_feature.boolean_value,
        percentage_of_actors: flipper_feature.percentage_of_actors_value,
        percentage_of_time: flipper_feature.percentage_of_time_value,
        actors: flipper_feature.actors_value.to_a.sort,
        groups: flipper_feature.groups_value.to_a.sort
      }
    end

    def snapshot(project: nil, actor: nil)
      DEFINITIONS.keys.index_with do |flag_name|
        enabled?(flag_name, project:, actor:)
      end
    end

    def flipper
      Rails.configuration.x.feature_flags.flipper
    end

    private

    def perform_disable(flag_name, resolved_actor)
      unless resolved_actor
        # Flipper's boolean-gate disable already calls clear(feature), which
        # removes all gates (actor, group, percentage, etc.), so a global
        # disable is a complete rollback — no stale actor gates survive.
        return feature(flag_name).disable
      end

      feature(flag_name).disable(resolved_actor)
    end

    def enqueue_partial_closeout_projection(flag_name, project)
      return unless flag_name.to_sym == :partial_closeout_lane_read_model && project

      Issues::StalledCloseoutProjection.enqueue(project)
    end

    def feature(flag_name)
      flipper[definition(flag_name).name]
    end

    def tenant_override(flag_name, project:)
      account = project&.account || Current.account
      return nil unless account

      features = account.tenant_setting&.features
      return nil unless features.is_a?(Hash)

      value = features[definition(flag_name).name.to_s]
      return value if [ true, false ].include?(value)

      nil
    end

    def resolve_actor(project:, actor:)
      raise InvalidActorError, "Pass either project: or actor:, not both" if project && actor

      return project if project
      return actor if actor

      nil
    end

    def update_percentage_gate(flipper_feature, gate, percentage)
      value = normalize_percentage(percentage)
      return flipper_feature.public_send("disable_percentage_of_#{gate}") if value.zero?

      flipper_feature.public_send("enable_percentage_of_#{gate}", value)
    end

    def normalize_percentage(percentage)
      return 0 if percentage.nil? || percentage == ""

      value = Integer(percentage, exception: false)
      raise InvalidPercentageError, "Percentage must be an integer between 0 and 100" unless value&.between?(0, 100)

      value
    end
  end
end
