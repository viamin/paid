# frozen_string_literal: true

require "timeout"

module ReviewDependencyImages
  # Coordinates the dependency environment one review needs.
  #
  # A review either reuses a verified compatible image or joins one
  # scheduler-admitted preparation for the required immutable environment
  # identity. Missing prepared capacity is neither a review finding nor an
  # executed agent failure, so the admission reports a bounded, classified
  # outcome instead of failing the review.
  #
  # Every waiting review and every update-triggered request for the same
  # account/project/host/environment fingerprint joins the same preparation
  # request: the build identity is unique per project and fingerprint, and the
  # scheduler owns its reservation, permissions, profile, expiry, fairness,
  # concurrency, cost and cleanup contracts.
  # @spec CONTAINER-RUNTIME-083 CONTAINER-RUNTIME-084 EXECUTION-ADMISSION-012
  class Admission
    READY = :ready
    WAITING = :waiting
    UNAVAILABLE = :unavailable

    DEADLINE_SECONDS = 60
    DeadlineExceeded = Class.new(StandardError)

    # Build states that still own an unspent preparation attempt.
    PENDING_BUILD_STATUSES = %w[pending_admission queued running].freeze

    Result = Data.define(:status, :reason, :dependency_key, :build_id, :agent_image_id) do
      def ready? = status == :ready
      def waiting? = status == :waiting
      def unavailable? = status == :unavailable
      def blocked? = !ready?
    end

    def self.call(project:, revision:, backend:, client: nil, host: nil)
      new(project: project, revision: revision, backend: backend, client: client, host: host).call
    end

    def initialize(project:, revision:, backend:, client:, host:)
      @project = project
      @revision = revision
      @backend = backend
      @client = client
      @host = host.presence || backend.identifier
      @dependency_key = nil
    end

    def call
      Timeout.timeout(DEADLINE_SECONDS, DeadlineExceeded) do
        manifest = requirements
        @dependency_key = manifest.key
        build = existing_build
        return unavailable("incompatible_host", build) if build && build.container_host != @host
        return ready(build) if verified_image(build, manifest)
        return waiting("registration_required", build) if build&.status == "succeeded"
        return waiting("preparation_pending", build) if build && PENDING_BUILD_STATUSES.include?(build.status)
        return unavailable("compatible_image_unavailable", build) if build

        request_preparation
      end
    rescue DeadlineExceeded
      unavailable("dependency_inputs_unavailable")
    rescue Pundit::NotAuthorizedError
      unavailable("authority_revoked")
    rescue Prepare::DeferredError
      waiting("preparation_deferred", nil)
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, GithubClient::Error,
      Github::AppInstallation::Error, Faraday::Error, Docker::Error::DockerError
      unavailable("dependency_inputs_unavailable")
    end

    private

    def requirements
      raise ArgumentError, "Unsupported prepared review environment" unless
        !Rails.env.production? && @project.full_name == "viamin/paid" &&
        @backend.is_a?(Containers::Backends::LocalDocker) && @backend.identifier == @host

      Requirements.call(project: @project, revision: @revision, backend: @backend, client: @client)
    end

    def existing_build
      ReviewDependencyBuild.find_by(project: @project, dependency_key: @dependency_key)
    end

    def verified_image(build, manifest)
      return nil unless build&.status == "succeeded" && build.agent_image_id && build.manifest == manifest.data

      snapshot = Selection.snapshot(project: @project, image_id: build.agent_image_id)
      return nil unless snapshot["build_id"] == build.id && snapshot["manifest"] == manifest.data

      snapshot
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound
      nil
    end

    # Requests or joins the single scheduler-admitted preparation for this
    # fingerprint. A consumed attempt, a disabled preparation guard and a
    # revoked actor are deterministic: they never start another build.
    def request_preparation
      return unavailable("preparation_disabled") unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: @project)
      return unavailable("central_admission_disabled") unless FeatureFlags.enabled?(:central_execution_admission, project: @project)

      user = @project.effective_owner
      return unavailable("authority_revoked") unless user && ProjectPolicy.new(user, @project).update?

      build = Prepare.call(project: @project, user: user, revision: @revision, backend: @backend, input_client: @client)
      waiting("preparation_pending", build)
    rescue Pundit::NotAuthorizedError
      unavailable("authority_revoked")
    rescue Prepare::DeferredError
      waiting("preparation_deferred", nil)
    rescue ArgumentError => error
      raise unless error.message.include?("Consumed dependency attempts")

      unavailable("compatible_image_unavailable")
    end

    def ready(build)
      Result.new(status: READY, reason: nil, dependency_key: @dependency_key,
        build_id: build.id, agent_image_id: build.agent_image_id)
    end

    def waiting(reason, build)
      Result.new(status: WAITING, reason: reason, dependency_key: @dependency_key,
        build_id: build&.id, agent_image_id: build&.agent_image_id)
    end

    def unavailable(reason, build = nil)
      Result.new(status: UNAVAILABLE, reason: reason, dependency_key: @dependency_key,
        build_id: build&.id, agent_image_id: build&.agent_image_id)
    end
  end
end
