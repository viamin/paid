# frozen_string_literal: true

module Tools
  class UpdateProjectSettings < BaseTool
    authorize :update?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    # Operational and automation settings safe to change from chat. Excludes
    # repo identity (name/owner/repo/github_id), credentials (github_token_id,
    # github_installation_id, webhook_secret, git_push_fallback_token_id), and
    # counter/timestamp bookkeeping columns.
    #
    # PR target selection (issue #4076): +pr_target+ and +upstream_full_name+
    # are exposed so chat can switch a project to upstream mode. Selecting
    # upstream is subject to the same server-side automation gates as the
    # settings form, so chat cannot bypass the disabled controls.
    # @spec LABEL-INTEGRATION-003
    PERMITTED_ATTRIBUTES = %i[
      active
      label_integration_mode
      paused
      auto_pick_enabled
      automation_on_label_enabled
      auto_fix_merge_conflicts
      auto_add_labels_enabled
      auto_enhance_enabled
      knowledge_evolution_enabled
      inherit_priority_labels
      allow_bot_authored_pr_auto_merge
      auto_merge_mode
      auto_release_granularity
      merge_method
      owner_reviewer_login
      review_settings
      quality_gate_settings
      interop_settings
      auto_pick_skip_labels
      priority_labels
      model_preferences
      fitness_settings
      data_classification
      max_execution_seconds
      acceptance_audit_max_attempts
      source_closure_automatic_max_attempts
      source_closure_operator_max_attempts
      max_tokens_per_run
      plan_review_timeout_hours
      max_draft_review_rounds
      max_pr_followup_runs
      max_pr_auto_continue_tokens
      pr_escalation_limits_suspended_until
      token_limit_warning_threshold
      poll_interval_seconds
      intent_threshold
      technical_threshold
      pr_target
      upstream_full_name
      new_feature_delivery_policy
      confidence_delivery_enrollment_enabled
      question_exploration_enabled
      automation_phase_settings
    ].freeze

    def self.tool_name = "update_project_settings"
    def self.write_operation? = true
    def self.mcp_available? = true

    def self.description
      "Update operational and automation settings for a project."
    end

    def self.input_schema
      {
        type: "object",
        properties: {
          project_id: { type: "integer", description: "The project ID" },
          settings: { type: "object" },
          confirmed: { type: "boolean" }
        },
        required: %w[project_id settings confirmed]
      }
    end

    def self.available_to?(user:)
      return false if user.blank?

      Pundit.policy_scope!(user, Project).any? do |project|
        policy_allows?(user:, record: project, query: :update?, policy_class: ProjectPolicy)
      end
    rescue Pundit::NotAuthorizedError
      false
    end

    # @spec PR-ESCALATION-030 PR-ESCALATION-031 PARTIAL-CLOSEOUT-CONFIG-002
    def perform(project_id:, settings:, confirmed:)
      raise ArgumentError, "Confirmation required: set confirmed=true to update project settings" unless confirmed
      raise ArgumentError, "settings must be an object" unless settings.is_a?(Hash)

      project = project_for(project_id)
      attrs = settings.symbolize_keys.slice(*PERMITTED_ATTRIBUTES)
      # Upstream mode (#4078): the chat path must not bypass the form's
      # disabled inputs — gated settings cannot be turned on while the
      # project targets PRs at the upstream repository. The model
      # validation remains the authority; this guard gives the chat a
      # precise, actionable error. @spec UPSTREAM-GATE-005
      violations = project.upstream_gated_setting_violations(attrs)
      if violations.any?
        raise ArgumentError,
          "Cannot enable #{violations.join(', ')} while the project targets PRs at the upstream repository"
      end

      phase_settings = attrs.delete(:automation_phase_settings)
      phase_result = Project.transaction do
        changed_fields = []
        if attrs.any?
          project.update!(attrs)
          changed_fields.concat(project.saved_changes.except("updated_at").keys)
        end
        result = Automation::PhaseSettings::Update.call(project:, params: phase_settings, user:) if phase_settings
        changed_fields.concat(project.saved_changes.except("updated_at").keys) if phase_settings
        record_activity!(project, changed_fields:) if changed_fields.any?
        result
      end
      serialize(project).merge(automation_phase_settings: phase_result&.settings&.to_h || Automation::PhaseSettings.call(project).to_h,
        enabled_transitions: phase_result&.enabled_transitions || [])
    end

    private

    def project_for(project_id)
      @projects_by_id ||= {}
      @projects_by_id[project_id] ||= policy_scope(Project).find(project_id)
    end

    def record_activity!(project, changed_fields:)
      metadata = { changed_fields: changed_fields.uniq }
      if changed_fields.include?("pr_escalation_limits_suspended_until")
        metadata[:pr_escalation_limits_suspended_until] = project.pr_escalation_limits_suspended_until&.utc&.iso8601(6)
      end
      Accounts::RecordActivity.call(
        account:,
        actor: user,
        action: "project.settings_changed",
        subject: project,
        metadata: metadata
      )
    end

    def serialize(project)
      PERMITTED_ATTRIBUTES.each_with_object({ id: project.id,
        effective_acceptance_audit_max_attempts: project.effective_acceptance_audit_max_attempts,
        effective_source_closure_automatic_max_attempts: project.effective_source_closure_automatic_max_attempts,
        effective_source_closure_operator_max_attempts: project.effective_source_closure_operator_max_attempts }) do |attribute, hash|
        hash[attribute] = project.public_send(attribute)
      end
    end
  end
end
