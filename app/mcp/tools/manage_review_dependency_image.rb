# frozen_string_literal: true

module Tools
  class ManageReviewDependencyImage < BaseTool
    authorize :update?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "manage_review_dependency_image"
    def self.write_operation? = true
    def self.mcp_available? = true
    def self.description = "Prepare or cancel a scheduler-managed dependency image build, reconcile owned cleanup or a lost commit artifact, or register a published artifact for opt-in PR reviews. Requires project administration and explicit confirmation. Cancellation retains ownership until cleanup is verified. Does not publish images or start reviews."

    def self.input_schema
      { type: "object", properties: { project_id: { type: "integer" }, action: { type: "string", enum: %w[prepare cancel register reconcile] }, source_revision: { type: "string" }, build_id: { type: "integer" }, local_image_id: { type: "string" }, published_reference: { type: "string" }, confirmed: { type: "boolean" } }, required: %w[project_id action confirmed] }
    end

    def perform(project_id:, action:, confirmed: false, source_revision: nil, build_id: nil, published_reference: nil, local_image_id: nil)
      raise ArgumentError, "Confirmation required" unless confirmed == true

      project = project_for(project_id)
      case action
      when "prepare"
        build = ReviewDependencyImages::Prepare.call(project: project, user: user, revision: source_revision.to_s)
        { build_id: build.id, status: build.status, receipt: build.receipt }
      when "cancel"
        build = ReviewDependencyBuild.where(project: project).find(build_id)
        reservation = ExecutionAdmission::CancelImage.call(build: build, user: user)
        { build_id: build.id, status: build.reload.status, execution: reservation.public_status }
      when "reconcile"
        build = ReviewDependencyBuild.where(project: project).find(build_id)
        ReviewDependencyImages::Reconcile.call(build: build, user: user, local_image_id: local_image_id)
        { build_id: build.id, status: build.status, receipt: build.receipt }
      when "register"
        build = ReviewDependencyBuild.where(project: project).find(build_id)
        image = ReviewDependencyImages::Register.call(build: build, user: user, reference: published_reference.to_s)
        { agent_image_id: image.id, reference: image.digest_reference }
      else
        raise ArgumentError, "Unknown preparation action"
      end
    end

    private

    def project_for(id)
      @projects ||= {}
      @projects[id] ||= policy_scope(Project).find(id)
    end
  end
end
