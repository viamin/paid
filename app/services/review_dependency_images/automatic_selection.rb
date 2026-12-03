# frozen_string_literal: true

require "timeout"
require "rbconfig"

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
  class AutomaticSelection
    KEY = "automatic_review_dependencies"
    INPUT_TIMEOUT_SECONDS = 60
    InputDeadlineExceeded = Class.new(StandardError)

    def self.call(run:, container_host: nil, backend: nil, input_client: nil)
      return unless run.goal == "review" && run.source_pull_request_number.present? && run.trigger_type == "automatic"
      return if run.container_id.present? || run.external_metadata.to_h[Selection::KEY].present?
      return unless FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: run.project)

      host = container_host.presence || run.container_host.presence || run.external_metadata["planned_container_host"].presence || backend&.identifier || Containers.backend.identifier
      new(run, backend, input_client, host).call
    end

    # @spec CONTAINER-RUNTIME-081
    def self.recovery_available?(project:, pr_number:, head_sha:, backend: nil, input_client: nil)
      return false unless FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project)
      return false unless head_sha.to_s.match?(/\A[0-9a-f]{40}\z/)

      Timeout.timeout(INPUT_TIMEOUT_SECONDS, InputDeadlineExceeded) do
        backend ||= Containers.backend
        run = project.agent_runs.new(goal: "review", source_pull_request_number: pr_number)
        new(run, backend, input_client, backend.identifier).recovery_available?(head_sha)
      end
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, GithubClient::Error, Github::AppInstallation::Error, Faraday::Error, Docker::Error::DockerError, InputDeadlineExceeded
      false
    end

    def self.record_unavailable!(run, reason:)
      run.with_lock do
        state = run.external_metadata.to_h[KEY]
        return unless state.is_a?(Hash) && state["version"] == 1
        return if state["status"] == "unavailable"

        run.update!(external_metadata: run.external_metadata.merge(KEY => state.merge("status" => "unavailable", "reason" => reason)))
      end
    end

    def self.blocked?(project:, pr_number:, head_sha:)
      return false unless project && pr_number

      latest = project.agent_runs.where(goal: "review", source_pull_request_number: pr_number).order(created_at: :desc, id: :desc).first
      state = latest&.external_metadata.to_h[KEY]
      state.is_a?(Hash) && state["version"] == 1 && state["status"] == "unavailable" &&
        (state["head_sha"].blank? || state["head_sha"] == head_sha)
    end

    def initialize(run, backend, client, host)
      @run = run
      @project = run.project
      @backend = backend
      @client = client
      @host = host
      @state = { "version" => 1, "status" => "unavailable", "container_host" => host }
      @reason = "dependency_inputs_unavailable"
    end

    def call
      snapshot = compatible_snapshot
      @run.with_lock do
        return if @run.container_id.present? || @run.external_metadata.to_h[Selection::KEY].present?

        @run.update!(external_metadata: @run.external_metadata.merge(
          KEY => @state.merge("status" => "selected", "agent_image_id" => snapshot.fetch("agent_image_id")),
          Selection::KEY => snapshot
        ))
      end
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, GithubClient::Error, Github::AppInstallation::Error, Faraday::Error, Docker::Error::DockerError, InputDeadlineExceeded
      @run.with_lock do
        return if @run.container_id.present? || @run.external_metadata.to_h[Selection::KEY].present?

        @run.update!(external_metadata: @run.external_metadata.merge(KEY => @state.merge("reason" => @reason)))
      end
      raise Selection::UnavailableError, "Automatic prepared review environment unavailable: #{@reason}"
    end

    def recovery_available?(head_sha)
      snapshot = compatible_snapshot(expected_head: head_sha)
      return false unless @state["head_sha"] == head_sha

      attempted = @project.agent_runs.where(goal: "review", source_pull_request_number: @run.source_pull_request_number)
        .where("external_metadata @> :admission::jsonb OR (base_commit_sha = :head AND external_metadata @> :selection::jsonb)",
          admission: { KEY => { "head_sha" => head_sha, "agent_image_id" => snapshot.fetch("agent_image_id") } }.to_json,
          head: head_sha, selection: { Selection::KEY => { "agent_image_id" => snapshot.fetch("agent_image_id") } }.to_json).exists?
      return false if attempted && !verified_review_retry?(head_sha, snapshot)

      image = @backend.get_image(snapshot.fetch("image"))
      image.id == snapshot.fetch("local_image_id") && image.info["Architecture"] == snapshot.dig("manifest", "architecture")
    end

    private

    def verified_review_retry?(head_sha, snapshot)
      latest = @project.agent_runs.where(goal: "review", source_pull_request_number: @run.source_pull_request_number)
        .order(created_at: :desc, id: :desc).first
      return false unless latest&.trigger_type == "automatic" && latest.base_commit_sha == head_sha && latest.review_posted_at.blank?
      return false unless Reviews::AutomaticRunHistory::RETRYABLE_FAILURE_STATUSES.include?(latest.status)

      metadata = latest.external_metadata.to_h
      state = metadata[KEY]
      selected = metadata[Selection::KEY]
      capability = metadata["review_dependency_capability"]
      state.is_a?(Hash) && state["version"] == 1 && state["status"] == "selected" && state["head_sha"] == head_sha &&
        state["agent_image_id"] == snapshot.fetch("agent_image_id") && selected.is_a?(Hash) &&
        selected["selection_mode"] == "automatic" && selected["agent_image_id"] == snapshot.fetch("agent_image_id") &&
        capability.is_a?(Hash) && capability["status"] == "available"
    end

    def compatible_snapshot(expected_head: nil)
      Timeout.timeout(INPUT_TIMEOUT_SECONDS, InputDeadlineExceeded) do
        @reason = "unsupported_environment"
        @backend ||= Containers.backend_for(@host)
        raise ArgumentError, "Unsupported prepared review environment" unless !Rails.env.production? && @project.full_name == "viamin/paid" && @backend.is_a?(Containers::Backends::LocalDocker) && @backend.identifier == @host
        @reason = "dependency_inputs_unavailable"
        @client ||= @project.client
        raise ArgumentError, "GitHub credentials unavailable" unless @client
        refs = @client.pull_request_ref_oids(@project.full_name, @run.source_pull_request_number)
        @state["head_sha"] = refs[:head] if refs.is_a?(Hash)
        unless @state["head_sha"].to_s.match?(/\A[0-9a-f]{40}\z/)
          @state.delete("head_sha")
          raise ArgumentError, "Missing current head"
        end

        raise ArgumentError, "PR head changed during recovery" if expected_head && @state["head_sha"] != expected_head

        base = @backend.get_image(Containers::ImageResolver::BASE_IMAGE)
        manifest = expected_manifest(base)
        @state["dependency_key"] = manifest.key
        @reason = "compatible_image_unavailable"
        build = ReviewDependencyBuild.find_by(project: @project, dependency_key: manifest.key, container_host: @host, status: "succeeded")
        raise ArgumentError, "No compatible registered image" unless build&.agent_image_id && build.manifest == manifest.data

        Selection.for_automatic_review(project: @project, image_id: build.agent_image_id)
      end
    end

    def expected_manifest(base)
      inputs = Rails.cache.fetch([ "review-dependency-inputs-v1", @project.account_id, @project.id, @state.fetch("head_sha") ], expires_in: 1.hour) do
        ReadInputs.call(project: @project, revision: @state.fetch("head_sha"), client: @client)
      end
      architecture = base.info.fetch("Architecture")
      raise ArgumentError, "Unsupported prepared review architecture" unless %w[arm64 amd64].include?(architecture)

      Manifest.new(
        "version" => 1, "project_id" => @project.id, "repository" => @project.full_name,
        "inputs" => inputs, "base_image" => base.id, "ruby_version" => RUBY_VERSION,
        "ruby_abi" => RbConfig::CONFIG.fetch("ruby_version"),
        "platform" => (architecture == "arm64" ? "aarch64-linux" : "x86_64-linux"),
        "architecture" => architecture, "recipe" => Build.recipe_digest
      )
    end
  end
end
