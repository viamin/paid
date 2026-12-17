# frozen_string_literal: true

require "timeout"

module ReviewDependencyImages
  # Reuses the image trust boundary after normal native admission. This does
  # not create a run, build an image or change execution authority.
  # @spec NATIVE-CLOSEOUT-VALIDATION-001 NATIVE-CLOSEOUT-VALIDATION-002 CONTAINER-RUNTIME-090
  class CloseoutSelection
    KEY = "closeout_dependency_environment"
    INPUT_TIMEOUT_SECONDS = 60
    InputDeadlineExceeded = Class.new(StandardError)

    def self.call(run:, container_host: nil, backend: nil, input_client: nil)
      return unless Selection.closeout_run?(run)
      return if run.container_id.present?
      return unless run.external_metadata.to_h[Selection::KEY].present? ||
        FeatureFlags.enabled?(:prepared_closeout_dependencies, project: run.project)

      host = container_host.presence || run.external_metadata["planned_container_host"].presence ||
        backend&.identifier || Containers.backend.identifier
      new(run:, host:, backend:, client: input_client).call
    end

    def self.identity_for!(run)
      run.reload
      raise Selection::UnavailableError, "Native closeout ownership is unavailable" unless Selection.closeout_run?(run) && run.status == "running"

      project = run.project.reload
      issue = run.issue&.reload
      if !Project.active.where(id: project.id).exists? || project.paused? || project.scheduler_paused? ||
          project.quality_paused? || project.account.scheduler_paused?
        raise Selection::UnavailableError, "Native closeout authority is paused"
      end
      unless CostBudgets::Check.call(project, agent_run: run)[:allowed]
        raise Selection::UnavailableError, "Native closeout execution budget is unavailable"
      end
      mapping = project.staged_closeout_mappings.find_by(id: run.closeout_mapping_id, issue_id: issue&.id)
      valid = mapping && mapping.stage == "merged_revision" && mapping.execution_path == "technical_prerequisite" &&
        mapping.criterion_key == run.closeout_criterion_key && mapping.target_version == run.closeout_recipe_version &&
        mapping.target_digest == run.closeout_recipe_digest &&
        StagedCloseoutAdoption::Mappings.eligible_for(mapping:, project:, issue:, observed_merge: true).eligible?
      raise Selection::UnavailableError, "Reviewed native mapping or recipe changed" unless valid

      source = project.issues.find_by(github_number: run.source_pull_request_number, is_pull_request: true)
      unless run.base_commit_sha.to_s.match?(/\A[0-9a-f]{40}\z/) && source&.merged_commit_sha == run.base_commit_sha
        raise Selection::UnavailableError, "Immutable native closeout target changed"
      end

      { "version" => 1, "run_id" => run.id, "mapping_id" => mapping.id, "mapping_revision" => mapping.revision,
        "criterion_key" => mapping.criterion_key, "recipe_key" => mapping.target_key,
        "recipe_version" => mapping.target_version, "recipe_digest" => mapping.target_digest,
        "source_pr_number" => run.source_pull_request_number, "target_revision" => run.base_commit_sha }
    end

    def self.validate_current!(run, snapshot:)
      state = run.external_metadata.to_h[KEY]
      identity = identity_for!(run)
      unless state.is_a?(Hash) && state["status"] == "selected" && state.slice(*identity.keys) == identity &&
          state["container_host"] == snapshot["host"] && state["agent_image_id"] == snapshot["agent_image_id"] &&
          state["dependency_key"] == Manifest.new(snapshot.fetch("manifest")).key
        raise Selection::UnavailableError, "Prepared closeout selection identity changed"
      end
      true
    end

    def initialize(run:, host:, backend:, client:)
      @run = run
      @host = host
      @backend = backend
      @client = client
      @reason = "Prepared closeout dependency inputs unavailable"
    end

    def call
      Timeout.timeout(INPUT_TIMEOUT_SECONDS, InputDeadlineExceeded) do
        identity = self.class.identity_for!(@run)
        if @run.external_metadata.to_h[Selection::KEY].present?
          selected = Selection.current!(@run)
          raise Selection::UnavailableError, "Prepared image is unavailable on selected host" unless selected["host"] == @host

          Selection.verify_local!(selected, @backend || Containers.backend_for(@host))
          return selected
        end

        @backend ||= Containers.backend_for(@host)
        unless !Rails.env.production? && @run.project.full_name == "viamin/paid" &&
            @backend.is_a?(Containers::Backends::LocalDocker) && @backend.identifier == @host
          raise Selection::UnavailableError, "Unsupported prepared native environment"
        end
        @client ||= @run.project.client
        raise Selection::UnavailableError, "Repository credentials unavailable for native inputs" unless @client

        manifest = Requirements.call(project: @run.project, revision: identity.fetch("target_revision"), backend: @backend, client: @client)
        @reason = "No compatible registered image for the merged target inputs"
        selected = Selection.compatible(project: @run.project, manifest:, backend: @backend, mode: :closeout)
        raise Selection::UnavailableError, @reason unless selected

        @run.with_lock do
          raise Selection::UnavailableError, "Native closeout identity changed during selection" unless self.class.identity_for!(@run) == identity
          raise Selection::UnavailableError, "Native closeout environment was already claimed" if @run.container_id.present?
          raise Selection::UnavailableError, "Prepared selection changed during lookup" if @run.external_metadata.to_h[Selection::KEY].present?

          @run.update!(external_metadata: @run.external_metadata.except(AgentRun::RUNTIME_IMAGE_KEY).merge(
            Selection::KEY => selected,
            KEY => identity.merge("status" => "selected", "container_host" => @host,
              "dependency_key" => manifest.key, "agent_image_id" => selected.fetch("agent_image_id"))
          ))
        end
        selected
      end
    rescue Selection::UnavailableError => error
      record_unavailable!
      raise error
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, GithubClient::Error,
      Github::AppInstallation::Error, Faraday::Error, Docker::Error::DockerError, InputDeadlineExceeded
      record_unavailable!
      raise Selection::UnavailableError, @reason
    end

    private

    def record_unavailable!
      @run.with_lock do
        return if @run.status == "cancelled"

        state = @run.external_metadata.to_h[KEY]
        state = {} unless state.is_a?(Hash)
        @run.update!(external_metadata: @run.external_metadata.merge(
          KEY => state.merge("version" => 1, "status" => "unavailable")
        ))
      end
    end
  end
end
