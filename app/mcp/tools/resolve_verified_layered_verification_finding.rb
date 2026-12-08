# frozen_string_literal: true

module Tools
  # @spec LAYERED-VERIFY-033 OPERATOR-INBOX-029
  class ResolveVerifiedLayeredVerificationFinding < BaseTool
    authorize :manage_issues?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "resolve_verified_layered_verification_finding"
    def self.write_operation? = true
    def self.mcp_available? = true

    def self.available_to?(user:)
      user.present? && Pundit.policy_scope!(user, Project).any? do |project|
        available_for_project?(user:, project:)
      end
    end

    def self.available_for_chat?(user:, session:)
      project = session&.project
      project.present? && available_for_project?(user:, project:)
    end

    # @spec LAYERED-VERIFY-012
    def self.available_for_project?(user:, project:)
      FeatureFlags.enabled?(:layered_verification_add_on, project:) &&
        policy_allows?(user:, record: project, query: :manage_issues?, policy_class: ProjectPolicy)
    end

    def self.description
      "Resolve a layered-verification finding only with current, targeted successful acceptance evidence. " \
        "This records an implementation repair and never changes canonical intent."
    end

    def self.input_schema
      { type: "object", properties: {
        project_id: { type: "integer" }, finding_id: { type: "integer" }, code_revision: { type: "string" },
        source_revision: { type: "string" }, check_result_ids: { type: "array", items: { type: "integer" } },
        reason: { type: "string" }, confirmed: { type: "boolean" }
      }, required: %w[project_id finding_id code_revision source_revision check_result_ids reason confirmed] }
    end

    # @spec LAYERED-VERIFY-012
    def perform(project_id:, finding_id:, code_revision:, source_revision:, check_result_ids:, reason:, confirmed: false)
      raise ArgumentError, "Confirmation required: set confirmed=true to resolve a verified repair" unless confirmed

      project = project_for(project_id)
      raise ArgumentError, "layered verification is not enabled for this project" unless FeatureFlags.enabled?(:layered_verification_add_on, project:)

      finding = project.layered_verification_findings.find(finding_id)
      resolved = Inbox::ResolveVerifiedLayeredVerificationFinding.call(
        finding:, user: current_user, code_revision:, source_revision:, check_result_ids:, reason:
      )
      { finding_id: resolved.id, status: resolved.status }
    rescue Inbox::ResolveVerifiedLayeredVerificationFinding::StaleRevisionError,
      Inbox::ResolveVerifiedLayeredVerificationFinding::InvalidEvidenceError => e
      raise ArgumentError, e.message
    end

    private

    def project_for(id) = policy_scope(Project).find(id)
  end
end
