# frozen_string_literal: true

require "timeout"

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
  class AutomaticSelection
    KEY = "automatic_review_dependencies"
    REVIEWED_HEAD_SQL = "COALESCE(NULLIF(expected_remote_head_sha, ''), " \
      "NULLIF(external_metadata ->> 'pre_run_head_sha', ''), " \
      "NULLIF(external_metadata -> :key ->> 'head_sha', ''))"
    private_constant :REVIEWED_HEAD_SQL
    INPUT_TIMEOUT_SECONDS = 60
    InputDeadlineExceeded = Class.new(StandardError)

    def self.call(run:, container_host: nil, backend: nil, input_client: nil)
      return unless run.goal == "review" && run.source_pull_request_number.present? && run.trigger_type == "automatic"
      return if run.container_id.present?

      selected = run.external_metadata.to_h[Selection::KEY]
      return if selected.present? && !(selected.is_a?(Hash) && selected["selection_mode"] == "automatic")
      state = run.external_metadata.to_h[KEY]
      return if selected.blank? && state.is_a?(Hash) && state["version"] == 1 && state["status"] == "fallback"

      unless FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: run.project)
        return record_fallback!(run, reason: "automatic_selection_disabled")
      end
      return if selected.present?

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
        return unless state["status"] == "selected"

        run.update!(external_metadata: run.external_metadata.merge(KEY => state.merge("status" => "unavailable", "reason" => reason)))
      end
    end

    def self.fallback_attempted?(project:, pr_number:, head_sha:)
      project.agent_runs.where(goal: "review", trigger_type: "automatic", source_pull_request_number: pr_number)
        .where("external_metadata @> ?::jsonb", { KEY => { "version" => 1, "status" => "fallback" } }.to_json)
        .where("#{REVIEWED_HEAD_SQL} = :head", head: head_sha, key: KEY)
        .exists?
    end

    def self.unavailable_at_head?(project:, pr_number:, head_sha:)
      latest = project.agent_runs.where(goal: "review", source_pull_request_number: pr_number)
        .order(created_at: :desc, id: :desc).first
      state = latest&.external_metadata.to_h[KEY]
      state.is_a?(Hash) && state["version"] == 1 && state["status"] == "unavailable" &&
        (state["head_sha"].blank? || state["head_sha"] == head_sha)
    end

    def self.record_fallback!(run, reason:, state: {}, rejected_selection: nil)
      run.with_lock do
        return if run.container_id.present?

        selected = run.external_metadata.to_h[Selection::KEY]
        if selected.present?
          return unless selected.is_a?(Hash) && selected["selection_mode"] == "automatic" &&
            (!FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: run.project) || selected == rejected_selection)
        end

        metadata = run.external_metadata.except(Selection::KEY)
        metadata.delete(AgentRun::RUNTIME_IMAGE_KEY) if selected.present?
        run.update!(external_metadata: metadata.merge(
          KEY => state.merge("version" => 1, "status" => "fallback", "reason" => reason)
        ))
      end
    end

    def initialize(run, backend, client, host)
      @run = run
      @project = run.project
      @backend = backend
      @client = client
      @host = host
      @state = { "version" => 1, "container_host" => host }
      @reason = "dependency_inputs_unavailable"
    end

    def call
      snapshot = compatible_snapshot
      @run.with_lock do
        return if @run.container_id.present? || @run.external_metadata.to_h[Selection::KEY].present?
        state = @run.external_metadata.to_h[KEY]
        return if state.is_a?(Hash) && state["version"] == 1 && state["status"] == "fallback"

        @run.update!(external_metadata: @run.external_metadata.except(AgentRun::RUNTIME_IMAGE_KEY).merge(
          KEY => @state.merge("status" => "selected", "agent_image_id" => snapshot.fetch("agent_image_id")),
          Selection::KEY => snapshot
        ))
      end
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, GithubClient::Error, Github::AppInstallation::Error, Faraday::Error, Docker::Error::DockerError, InputDeadlineExceeded
      self.class.record_fallback!(@run, reason: @reason, state: @state)
    end

    def recovery_available?(head_sha)
      snapshot = compatible_snapshot(expected_head: head_sha)

      attempted = @project.agent_runs.where(goal: "review", source_pull_request_number: @run.source_pull_request_number)
        .where("#{REVIEWED_HEAD_SQL} = :head", head: head_sha, key: KEY)
        .where("external_metadata @> :admission::jsonb OR external_metadata @> :selection::jsonb",
          admission: { KEY => { "agent_image_id" => snapshot.fetch("agent_image_id") } }.to_json,
          selection: { Selection::KEY => { "agent_image_id" => snapshot.fetch("agent_image_id") } }.to_json).exists?
      return false if attempted && !verified_review_retry?(head_sha, snapshot)

      true
    end

    private

    def verified_review_retry?(head_sha, snapshot)
      latest = @project.agent_runs.where(goal: "review", source_pull_request_number: @run.source_pull_request_number)
        .order(created_at: :desc, id: :desc).first
      return false unless latest&.trigger_type == "automatic" && latest.review_posted_at.blank?
      return false unless Reviews::AutomaticRunHistory::RETRYABLE_FAILURE_STATUSES.include?(latest.status)

      metadata = latest.external_metadata.to_h
      state = metadata[KEY]
      selected = metadata[Selection::KEY]
      capability = metadata["review_dependency_capability"]
      reviewed_head = latest.expected_remote_head_sha.presence || metadata["pre_run_head_sha"].presence ||
        (state["head_sha"].presence if state.is_a?(Hash))
      reviewed_head == head_sha && state.is_a?(Hash) && state["version"] == 1 && state["status"] == "selected" &&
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

        manifest = Requirements.call(project: @project, revision: @state.fetch("head_sha"), backend: @backend, client: @client)
        @state["dependency_key"] = manifest.key
        @reason = "compatible_image_unavailable"
        Selection.compatible(project: @project, manifest: manifest, backend: @backend) ||
          raise(Selection::UnavailableError, "No compatible registered image")
      end
    end
  end
end
