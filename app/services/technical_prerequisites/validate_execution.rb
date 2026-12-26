# frozen_string_literal: true

require "digest"

module TechnicalPrerequisites
  # Runs a bounded prerequisite check in an AgentRun's isolated execution
  # environment. This is deliberately not a host diagnostic: placement is
  # checked through the scheduler, and every command executes only after the
  # normal runner/container provision path has established its isolation.
  #
  # The caller supplies commands from a reviewed analyzer recipe, never from an
  # Inbox free-text field. The marketplace tool is not a second recipe input:
  # a tool sidecar carries an image, a port, and its own environment, so the
  # attached tool is exercised by provisioning it and publishing its endpoint
  # to the analyzer. The run's verification_result is the durable,
  # revision-bound evidence record consumed by closeout assessment.
  # @spec PARTIAL-CLOSEOUT-032 PARTIAL-CLOSEOUT-050 PARTIAL-CLOSEOUT-057 PARTIAL-CLOSEOUT-072 STAGED-CLOSEOUT-ADOPTION-011
  class ValidateExecution
    MAX_OUTPUT_BYTES = 20_000
    COMMAND_TIMEOUT = 5.minutes
    Result = Data.define(:status, :evidence, :setup_action) do
      def success? = status == "completed"
    end

    def self.call(...) = new(...).call

    def initialize(agent_run:, native_command:, execution_runner: nil, native_timeout_seconds: COMMAND_TIMEOUT.to_i)
      @agent_run = agent_run
      @native_command = validate_command!(native_command)
      @native_timeout_seconds = validate_native_timeout!(native_timeout_seconds)
      @execution_runner = execution_runner
      @evidence = {}
    end

    # @spec PARTIAL-CLOSEOUT-067
    def call
      inspection = CapabilityInspection.call(agent_run:, performance_recipe:)
      return persist_unavailable(inspection) unless inspection.runnable?

      capacity_key = ExecutionAdmission.capacity_key(agent_run)
      if (host = agent_run.external_metadata.dig(capacity_key, "host")).present?
        unless inspection.compatible_hosts.include?(host)
          return persist_terminal("unavailable", error: "The admitted execution host is no longer compatible or available.")
        end
        inspection = inspection.with(host:)
      end

      execute_validation(inspection)
    rescue ReviewDependencyImages::Selection::UnavailableError => error
      return cancelled_result if cancelled?

      # A rejected prepared environment is honest unavailable setup evidence:
      # never a silent substitution and never a passed source test.
      # @spec NATIVE-CLOSEOUT-VALIDATION-002
      persist_terminal("unavailable", error: error.message)
    rescue Containers::ServiceProvisioner::Error => error
      return cancelled_result if cancelled?

      persist_terminal("failed", error: "Project services unavailable (#{error.class.name}); restore configured services before retrying.")
    rescue ReviewDependencyImages::Selection::UnavailableError => error
      return cancelled_result if cancelled?

      # @spec NATIVE-CLOSEOUT-VALIDATION-002
      persist_unavailable(error: error.message, cleanup: { "attempted" => @environment_provisioned == true })
    rescue Containers::Provision::Error, Containers::GitOperations::Error,
      ExecutionRunners::Error, Containers::McpProvisioner::Error,
      AgentRuns::Verification::Error => error
      return cancelled_result if cancelled?

      persist_terminal("failed", error: error.message)
    ensure
      capture_environment_identity
      cleanup
    end

    private

    attr_reader :agent_run, :evidence, :native_command, :native_timeout_seconds

    # @spec PARTIAL-CLOSEOUT-059
    def validate_native_timeout!(limit)
      unless limit.is_a?(Integer) && limit.between?(1, PreCommitRequirement::MAX_NATIVE_TIMEOUT_SECONDS)
        raise ArgumentError, "Native execution limit must be an integer from 1 through #{PreCommitRequirement::MAX_NATIVE_TIMEOUT_SECONDS} seconds."
      end
      limit
    end

    def execute_validation(inspection)
      persist_planned_host(inspection.host)
      return cancelled_result if cancelled?

      # Provisioning can create the named workspace volume before a container
      # identifier is persisted. Mark cleanup required first so its safety-net
      # volume removal runs even if provisioning raises partway through.
      @environment_provisioned = true
      provision_project_services
      return cancelled_result if cancelled?

      agent_run.provision_execution_environment(container_host: inspection.host)
      capture_environment_identity
      return cancelled_result if cancelled?

      evidence["checkout"] = prepare_checkout
      return cancelled_result if cancelled?

      verify_prepared_environment unless local_snapshot?
      return cancelled_result if cancelled?

      provision_browser
      provision_sidecars
      record_tool_evidence
      return cancelled_result if cancelled?

      return execute_performance_measurement if performance_measurement?

      native = capture(native_command, env: command_environment)
      persist_terminal(status_for(native), native:)
    end

    def provision_project_services
      return unless agent_run.project.service_containers.exists?

      @services_provisioned = true
      execution_runner.provision_services(agent_run:,
        network: Containers::Provision.network_for(agent_run:))
    ensure
      if @services_provisioned
        evidence["services"] = {
          "container_ids" => agent_run.service_container_ids,
          "environment_keys" => agent_run.service_environment.to_h.keys.sort
        }
      end
    end

    def cancelled? = agent_run.reload.status == "cancelled"

    def cancelled_result
      Result.new(status: "cancelled", evidence: evidence.stringify_keys, setup_action: nil)
    end

    # The inspected host must also be the host the container is created on.
    # `workspace_volume_host` resolves the admitted host, so the planned host
    # is persisted before provisioning instead of being passed as a hint.
    def persist_planned_host(host)
      return if host.blank?

      agent_run.update!(external_metadata: agent_run.external_metadata.merge("planned_container_host" => host))
    end

    def capture_environment_identity
      agent_run.reload
      environment = { "container_id" => agent_run.container_id, "container_host" => agent_run.container_host }.compact
      evidence["environment"] = environment if environment.present?
    rescue ActiveRecord::RecordNotFound
      # A deleted run must not prevent cleanup using the in-memory resource handle.
      @run_available = false
      nil
    end

    def prepare_checkout
      execution_environment = Containers::Provision.reconnect(
        agent_run:, container_id: agent_run.container_id, worktree_path: agent_run.worktree_path
      )
      git_operations = Containers::GitOperations.new(container_service: execution_environment, agent_run:)
      git_operations.clone_and_checkout_pinned_commit(
        branch_name: agent_run.branch_name, base_commit_sha: agent_run.base_commit_sha
      )
      return git_operations.head_sha unless local_snapshot?

      patch = recipe.fetch("patch")
      expected = recipe.fetch("patch_sha256")
      raise Containers::GitOperations::Error, "Local snapshot digest changed before execution" unless Digest::SHA256.hexdigest(patch).casecmp?(expected)

      git_operations.apply_unified_patch(patch)
      verify_prepared_checkout(execution_environment)
      { "parent_revision" => agent_run.base_commit_sha, "patch_sha256" => expected, "tested_files" => recipe.fetch("tested_files") }
    end

    # Verifies the actual prepared environment inside the provisioned
    # container before any repository command runs: real image identity,
    # nonroot execution, the checkout's dependency inputs and the frozen
    # bundle. No selection means an ordinary environment and no check.
    # @spec NATIVE-CLOSEOUT-VALIDATION-003
    def verify_prepared_environment
      selection = agent_run.external_metadata.to_h[ReviewDependencyImages::Selection::KEY]
      return unless selection.is_a?(Hash) && selection["selection_mode"] == "closeout"

      verify_closeout_prepared_environment
    ensure
      record_prepared_environment if selection.is_a?(Hash) && selection["selection_mode"] == "closeout"
    end

    def verify_closeout_prepared_environment
      raise ReviewDependencyImages::Selection::UnavailableError, "Prepared checkout does not match the immutable native target" unless
        evidence["checkout"] == agent_run.base_commit_sha

      execution_environment = Containers::Provision.reconnect(
        agent_run:, container_id: agent_run.container_id, worktree_path: agent_run.worktree_path
      )
      ReviewDependencyImages::Verify.call(run: agent_run, container_service: execution_environment)
    end

    # @spec NATIVE-CLOSEOUT-VALIDATION-004
    def record_prepared_environment
      snapshot = agent_run.reload.external_metadata.to_h[ReviewDependencyImages::Selection::KEY]
      evidence["prepared_environment"] = snapshot.slice(
        "agent_image_id", "build_id", "image", "local_image_id", "host", "source_revision", "selection_mode"
      ) if snapshot.is_a?(Hash)
      if evidence["prepared_environment"]
        evidence["prepared_environment"]["selection"] = agent_run.external_metadata.to_h[ReviewDependencyImages::CloseoutSelection::KEY]
        evidence["prepared_environment"]["capability"] = agent_run.external_metadata.to_h["review_dependency_capability"]
      end
    rescue ActiveRecord::RecordNotFound
      # Cleanup still owns the in-memory execution handle after deletion.
      nil
    end

    def verify_prepared_checkout(execution_environment)
      return unless agent_run.external_metadata.key?(ReviewDependencyImages::Selection::KEY)

      ReviewDependencyImages::Verify.call(run: agent_run, container_service: execution_environment)
    end

    def local_snapshot? = recipe["source_kind"] == "local_snapshot"

    def recipe = agent_run.external_metadata.to_h[RECIPE_KEY].to_h

    def provision_sidecars
      execution_runner.provision_mcp_servers(
        agent_run:,
        network: Containers::Provision.network_for(agent_run:)
      )
    end

    # @spec PARTIAL-CLOSEOUT-042
    def provision_browser
      return unless performance_recipe&.fetch("requires_browser", false)

      result = execution_runner.provision_browser_container(
        agent_run:,
        network: Containers::Provision.network_for(agent_run:),
        logger: Rails.logger
      )
      evidence["browser"] = { "container_id" => result.container_id, "cdp_url" => result.cdp_url }
    end

    def record_tool_evidence
      agent_run.reload
      evidence["tool_endpoints"] = agent_run.tool_sidecar_endpoints
      evidence["tool_sidecars"] = agent_run.tool_sidecar_container_ids
      evidence["mcp_sidecars"] = agent_run.mcp_sidecar_container_ids
    end

    def command_environment
      endpoints = agent_run.tool_sidecar_endpoints
      selected = agent_run.external_metadata.to_h[ReviewDependencyImages::Selection::KEY]
      environment = selected.is_a?(Hash) && selected["selection_mode"] == "closeout" ? ReviewDependencyImages::Verify::CLOSEOUT_ENV.dup : {}
      environment["PAID_TOOL_SIDECAR_ENDPOINTS"] = endpoints.to_json if endpoints.present?
      environment["PAID_BROWSER_CDP_URL"] = evidence.dig("browser", "cdp_url") if evidence["browser"]
      environment
    end

    def performance_measurement? = performance_recipe.present?

    def performance_recipe
      @performance_recipe ||= agent_run.external_metadata.dig(RECIPE_KEY, "performance_measurement")
    end

    # A command is run from each pinned checkout for every reviewed sample. Its
    # stdout is retained as bounded raw evidence; only numeric JSON fields named
    # by the reviewed recipe enter the mechanical comparison.
    def execute_performance_measurement
      @measurement_deadline = monotonic_now + performance_recipe.fetch("budget_seconds").to_f
      baseline = measure_revision(performance_recipe.fetch("baseline_commit_sha"))
      current = measure_revision(performance_recipe.fetch("current_commit_sha"))
      comparison = current_revision? ? compare_measurements(baseline:, current:) : changed_head_comparison
      status = comparison["status"] == "complete" ? "completed" : "failed"
      persist_terminal(status, error: comparison["reason"], performance_measurement: {
        "recipe" => performance_recipe, "baseline" => baseline, "current" => current,
        "comparison" => comparison, "environment" => runtime_environment
      })
    end

    # A checkout/fetch failure for one revision must not abort the whole
    # measurement: the other revision's samples (and this revision's
    # provenance) remain durable evidence that compare_measurements resolves
    # to an "unknown" comparison rather than losing the record entirely.
    def measure_revision(revision)
      checkout_revision(revision)
      { "revision" => revision, "samples" => collect_samples(revision) }
    rescue Containers::GitOperations::Error => error
      { "revision" => revision, "samples" => [], "error" => error.message }
    end

    # Both revisions draw from one shared measurement budget. Sampling stops as
    # soon as that deadline is exhausted so the whole comparison stays within
    # the job's perform_timeout; a comparison left short simply remains unknown
    # evidence that execute_performance_measurement still persists.
    def collect_samples(revision)
      performance_recipe.fetch("samples").times.each_with_object([]) do |sample, collected|
        break collected unless budget_remaining.positive?

        collected << capture(native_command, timeout: sample_timeout, env: command_environment.merge(
          "PAID_MEASUREMENT_REVISION" => revision, "PAID_MEASUREMENT_SAMPLE" => (sample + 1).to_s
        ))
      end
    end

    def sample_timeout = [ budget_remaining.seconds, native_timeout_seconds ].min

    def budget_remaining = @measurement_deadline - monotonic_now

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def checkout_revision(revision)
      execution_environment = Containers::Provision.reconnect(
        agent_run:, container_id: agent_run.container_id, worktree_path: agent_run.worktree_path
      )
      Containers::GitOperations.new(container_service: execution_environment, agent_run:).checkout_commit(revision)
    end

    # @spec PARTIAL-CLOSEOUT-042
    def current_revision?
      source_run = AgentRun.find_by(id: agent_run.external_metadata.dig(RECIPE_KEY, "source_run_id"))
      pull_request_number = source_run&.pull_request_number.presence || source_run&.source_pull_request_number
      pull_request = source_run&.project&.issues&.find_by(github_number: pull_request_number, is_pull_request: true)
      pull_request&.last_scanned_head_sha.to_s.casecmp?(performance_recipe.fetch("current_commit_sha"))
    end

    def changed_head_comparison
      { "status" => "unknown", "reason" => "The linked pull request head changed during measurement." }
    end

    def compare_measurements(baseline:, current:)
      parsed = [ baseline, current ].to_h { |measurement| [ measurement.fetch("revision"), parsed_samples(measurement) ] }
      return { "status" => "unknown", "reason" => "A baseline, current, or raw metric sample was unavailable." } unless parsed.values.all? { |samples| samples.size == performance_recipe.fetch("samples") }

      metrics = performance_recipe.fetch("metrics").to_h do |metric|
        baseline_values = parsed.fetch(baseline.fetch("revision")).filter_map { |sample| numeric(sample[metric]) }
        current_values = parsed.fetch(current.fetch("revision")).filter_map { |sample| numeric(sample[metric]) }
        return { "status" => "unknown", "reason" => "Metric #{metric} was unavailable from a complete sample set." } unless complete_metric_samples?(baseline_values, current_values)

        [ metric, { "baseline" => percentiles(baseline_values), "current" => percentiles(current_values) } ]
      end
      { "status" => "complete", "metrics" => metrics }
    end

    # @spec PARTIAL-CLOSEOUT-042
    def complete_metric_samples?(baseline_values, current_values)
      expected_samples = performance_recipe.fetch("samples")
      baseline_values.size == expected_samples && current_values.size == expected_samples
    end

    def parsed_samples(measurement)
      measurement.fetch("samples").filter_map do |sample|
        parsed = JSON.parse(sample["stdout"].to_s) if sample["exit_code"] == 0
        parsed if parsed.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end
    end

    def numeric(value)
      parsed = Float(value)
      parsed if parsed.finite?
    rescue ArgumentError, TypeError
      nil
    end

    def percentiles(values)
      sorted = values.sort
      { "p50" => percentile(sorted, 0.5), "p95" => percentile(sorted, 0.95) }
    end

    def percentile(sorted, fraction)
      index = fraction * (sorted.length - 1)
      lower = sorted[index.floor]
      upper = sorted[index.ceil]
      lower + ((upper - lower) * (index - index.floor))
    end

    def runtime_environment
      { "container_host" => agent_run.container_host, "image" => base_evidence["image"], "identity" => performance_recipe["environment"] }
    end

    def execution_runner
      @execution_runner ||= ExecutionRunners.resolve_for(agent_run)
    end

    def capture(command, env:, timeout: native_timeout_seconds)
      result = agent_run.execute_in_execution_environment(command, timeout:, stream: false, env:)
      output(result[:stdout], result[:stderr], result[:exit_code])
    rescue Containers::Provision::ExecutionError => error
      output(error.stdout, error.stderr, error.exit_code)
    end

    def output(stdout, stderr, exit_code)
      {
        "stdout" => bounded(stdout),
        "stderr" => bounded(stderr),
        "exit_code" => exit_code,
        "output_truncated" => [ stdout, stderr ].any? { |text| text.to_s.bytesize > MAX_OUTPUT_BYTES || !text.to_s.valid_encoding? }
      }
    end

    # Bounds captured output by bytes and repairs the cut so a multi-byte
    # character split by the boundary cannot make the evidence unencodable.
    def bounded(text)
      text.to_s.byteslice(0, MAX_OUTPUT_BYTES).to_s.scrub("")
    end

    def status_for(native)
      native["exit_code"] == 0 ? "completed" : "failed"
    end

    def persist_unavailable(inspection = nil, error: nil,
      cleanup: { "attempted" => false, "reason" => "environment_not_provisioned" })
      persist_terminal("unavailable", error:, inspection: inspection&.to_h, setup_action: inspection&.setup_action,
        cleanup:)
    end

    def persist_terminal(status, error: nil, **attributes)
      record = base_evidence.merge("status" => status)
        .merge(evidence.stringify_keys).merge(attributes.compact.stringify_keys)
      record["error"] = error.to_s if error
      agent_run.update!(verification_result: agent_run.verification_result.merge(EVIDENCE_KEY => record))
      Evidence.record!(agent_run:, record:)
      Result.new(status:, evidence: record, setup_action: record["setup_action"])
    end

    def base_evidence
      {
        "recorded_at" => Time.current.iso8601,
        "native_timeout_seconds" => native_timeout_seconds,
        **runtime_image_evidence,
        "requested_checkout" => agent_run.base_commit_sha,
        "criterion" => agent_run.external_metadata.dig(RECIPE_KEY, "criterion"),
        "technical_authorization_id" => agent_run.external_metadata.dig(RECIPE_KEY, "technical_authorization_id"),
        "checkout" => nil,
        "tool_identity" => agent_run.tool_sidecar_snapshot.map { |tool| tool.slice("name", "image", "version") },
        "mcp_identity" => agent_run.mcp_server_snapshot.map { |server| server.slice("name", "transport", "install_type", "image") },
        "cleanup" => { "attempted" => true }
      }
    end

    def runtime_image_evidence
      recorded_selection = agent_run.reload.runtime_image_selection
      selection = if recorded_selection.is_a?(Hash)
        recorded_selection
      elsif recorded_selection.present?
        { "resolved_image" => recorded_selection }
      else
        {}
      end
      {
        "image" => selection["resolved_image"] || selection["requested_image"] || Containers::Provision::DEFAULTS[:image],
        "image_digest" => selection["digest"],
        "image_selection" => selection.presence
      }.compact
    end

    def cleanup
      return unless @environment_provisioned

      errors = cleanup_errors
      write_cleanup_evidence(completed: errors.empty?, errors:)
    end

    def cleanup_errors
      [
        -> { execution_runner.cleanup_mcp_servers(agent_run:, persist: run_available?) },
        -> { agent_run.cleanup_execution_environment(force: true, persist: run_available?) },
        -> { execution_runner.cleanup_services(agent_run:, persist: run_available?) if @services_provisioned }
      ].filter_map do |cleanup_step|
        cleanup_step.call
        nil
      rescue Containers::ServiceProvisioner::Error => error
        { "class" => error.class.name, "message" => "Project service cleanup failed; restore configured services before retrying." }
      rescue Containers::Provision::Error, ExecutionRunners::Error, Containers::McpProvisioner::Error => error
        { "class" => error.class.name, "message" => error.message }
      end
    end

    def write_cleanup_evidence(completed:, errors: [])
      return unless run_available?

      record = evidence.stringify_keys.merge(agent_run.verification_result.fetch(EVIDENCE_KEY, {}))
      cleanup = { "attempted" => true, "completed" => completed }
      cleanup["errors"] = errors if errors.any?
      agent_run.update!(verification_result: agent_run.verification_result.merge(
        EVIDENCE_KEY => record.merge("cleanup" => cleanup)
      ))
      Evidence.record!(agent_run:, record: record.merge("cleanup" => cleanup))
    end

    def run_available? = @run_available != false

    def validate_command!(command)
      return command if command.is_a?(String) && command.present?
      return command if command.is_a?(Array) && command.any? && command.all? { |part| part.is_a?(String) && part.present? }

      raise ArgumentError, "validation commands must be non-empty strings or argument arrays"
    end
  end
end
