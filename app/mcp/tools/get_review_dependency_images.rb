# frozen_string_literal: true

module Tools
  class GetReviewDependencyImages < BaseTool
    authorize :show?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "get_review_dependency_images"
    def self.description = "Inspect a project's prepared review dependency builds, retained receipts and registered image identities."
    def self.input_schema = { type: "object", properties: { project_id: { type: "integer" } }, required: %w[project_id] }

    def perform(project_id:)
      project = project_for(project_id)
      { project_id: project.id, enabled: FeatureFlags.enabled?(:prepared_review_dependencies, project: project),
       automatic_selection_enabled: FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project),
       preparation_enabled: FeatureFlags.enabled?(:prepared_review_dependency_builds, project: project),
       builds: ReviewDependencyBuild.where(project: project).includes(:agent_image, :execution_reservations).order(id: :desc).limit(20).map { |build|
         { id: build.id, agent_image_id: build.agent_image_id, status: build.status, source_revision: build.source_revision, manifest: build.manifest, receipt: build.receipt, image: build.agent_image&.digest_reference, image_status: build.agent_image&.status,
          execution: build.current_execution_reservation&.public_status }
       } }
    end

    private

    def project_for(id)
      @projects ||= {}
      @projects[id] ||= policy_scope(Project).find(id)
    end
  end
end
