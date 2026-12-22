# frozen_string_literal: true

require "timeout"

module ReviewDependencyImages
  # Resolve an environment or join its existing scheduler-owned build.
  # @spec CONTAINER-RUNTIME-083 CONTAINER-RUNTIME-084
  class Admission
    DEADLINE_SECONDS = 60
    DeadlineExceeded = Class.new(StandardError)
    PENDING_BUILD_STATUSES = %w[pending_admission queued running].freeze

    Result = Data.define(:status, :reason, :dependency_key, :build_id, :agent_image_id) do
      def ready? = status == :ready
      def waiting? = status == :waiting
      def unavailable? = status == :unavailable
      def blocked? = !ready?
    end

    def self.call(project:, revision:, backend:, client: nil)
      new(project, revision, backend, client).call
    end

    def initialize(project, revision, backend, client)
      @project, @revision, @backend, @client = project, revision, backend, client
    end

    def call
      Timeout.timeout(DEADLINE_SECONDS, DeadlineExceeded) do
        raise ArgumentError, "Unsupported prepared review environment" unless
          !Rails.env.production? && @project.full_name == "viamin/paid" &&
          @backend.is_a?(Containers::Backends::LocalDocker)

        manifest = Requirements.call(project: @project, revision: @revision, backend: @backend, client: @client)
        @dependency_key = manifest.key
        build = ReviewDependencyBuild.find_by(project: @project, dependency_key: manifest.key)
        return result(:unavailable, "incompatible_host", build) if build && build.container_host != @backend.identifier
        selected = Selection.compatible(project: @project, manifest: manifest, backend: @backend)
        return result(:ready, nil, build) if selected
        return result(:waiting, "registration_required", build) if build&.status == "succeeded"
        return result(:waiting, "preparation_pending", build) if build && PENDING_BUILD_STATUSES.include?(build.status)
        return result(:unavailable, "compatible_image_unavailable", build) if build

        request_preparation
      end
    rescue Pundit::NotAuthorizedError
      result(:unavailable, "authority_revoked")
    rescue Prepare::DeferredError
      result(:waiting, "preparation_deferred")
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, GithubClient::Error,
      Github::AppInstallation::Error, Faraday::Error, Docker::Error::DockerError, DeadlineExceeded
      result(:unavailable, "dependency_inputs_unavailable")
    end

    private

    def request_preparation
      return result(:unavailable, "preparation_disabled") unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: @project)
      return result(:unavailable, "central_admission_disabled") unless FeatureFlags.enabled?(:central_execution_admission, project: @project)

      user = @project.effective_owner
      return result(:unavailable, "authority_revoked") unless user && ProjectPolicy.new(user, @project).update?

      build = Prepare.call(project: @project, user: user, revision: @revision, backend: @backend, input_client: @client)
      # Prepare rechecks current requirements and can observe a newly moved base.
      @dependency_key = build.dependency_key
      result(:waiting, "preparation_pending", build)
    end

    def result(status, reason, build = nil)
      Result.new(status: status, reason: reason, dependency_key: @dependency_key,
        build_id: build&.id, agent_image_id: build&.agent_image_id)
    end
  end
end
