# frozen_string_literal: true

module MutationSweeps
  # @spec QUALITY-LOOPS-014
  class Run
    include Containers::QualityHooks

    SWEEP_TIMEOUT = 90.minutes
    # Any Bundler-based sweep resolves its gems from the locked bundle, so the
    # dependency stage prepares it. Other commands manage their own runtime.
    BUNDLER_COMMAND = /(?:\A|\s)bundle\s+exec(?:\s|\z)/.freeze

    def self.call(...)
      new(...).call
    end

    def initialize(project:, sweep_date: Date.current)
      @project = project
      @sweep_date = sweep_date.to_date
    end

    def call
      return unless command

      agent_run = create_agent_run!
      metric_recorded = false

      results = execute_sweep(agent_run)
      metric = record_metric!(agent_run:, results:)
      metric_recorded = true
      finalize_agent_run!(agent_run, status: "completed")
      metric
    rescue StandardError => e
      record_failed_metric!(agent_run:, error: e) if agent_run && !metric_recorded
      finalize_agent_run!(agent_run, status: "failed", error_message: e.message) if agent_run
      raise
    end

    private

    attr_reader :project, :sweep_date

    def command
      @command ||= resolve_scheduled_mutation_command(
        project,
        project.effective_owner,
        Prompts::LanguageCommands.test_languages(project)
      )
    end

    def execute_sweep(agent_run)
      @stage = "services"
      services = Containers::ServiceProvisioner.new
      services.provision(agent_run, network: NetworkPolicy::NETWORK_NAME)

      @stage = "provision"
      Containers::Provision.with_container(agent_run:, provider_credentials: false) do |container|
        @stage = "checkout"
        git_env = Containers::GitOperations::NETWORK_GIT_ENV.merge(
          "AGENT_RUN_ID" => agent_run.id.to_s, "PROXY_TOKEN" => agent_run.proxy_token)
        git = Containers::GitOperations.new(container_service: container, agent_run:, network_git_env: git_env)
        git.clone_and_checkout_branch(branch_name: project.default_branch, persist: false)
        @revision = git.head_sha
        prepare_bundle(container) if bundler_command?

        @stage = "mutation"
        directory = File.join(MutantResultsReader::RESULTS_DIRECTORY, SecureRandom.hex(16))
        sweep_command = MutantResultsReader.with_results_dir(command, directory:)
        result = container.execute(sweep_command, timeout: SWEEP_TIMEOUT, stream: true)
        @exit_code = result[:exit_code]
        raise "Scheduled mutation sweep failed with exit code #{@exit_code}" unless [ 0, 1 ].include?(@exit_code)

        @stage = "results"
        results = MutantResultsReader.read_in_container(directory:, &container.method(:execute))
        rejection = MutantResultsReader.scoring_rejection(results, exit_code: @exit_code)
        raise "Scheduled mutation sweep #{rejection} (exit code #{@exit_code})" if rejection

        results
      end
    ensure
      cleanup_services(services, agent_run) if services
    end

    def cleanup_services(services, agent_run)
      original_failure = $!
      services.cleanup(agent_run)
    rescue StandardError => error
      raise unless original_failure

      Rails.logger.error(message: "scheduled_mutation_sweep.cleanup_failed", agent_run_id: agent_run.id,
        error_class: error.class.name)
    end

    def bundler_command?
      command.match?(BUNDLER_COMMAND)
    end

    def prepare_bundle(container)
      @stage = "dependencies"
      # The restricted sweep network has no package-registry route; locked gems
      # must therefore be supplied by the runtime or a local cache.
      result = container.execute([ "sh", "-ec", <<~'SH' ], timeout: 5.minutes, stream: true)
        test -f Gemfile || exit 10
        test -f Gemfile.lock || exit 11
        grep -Eq '^    mutant \(' Gemfile.lock || exit 12
        export BUNDLE_FROZEN=true
        bundle check || bundle install --local --jobs 1 --retry 0
      SH
      return if result.success?

      @exit_code = result[:exit_code]
      message = case @exit_code
      when 10 then "Gemfile is missing from the checkout"
      when 11 then "Gemfile.lock is missing from the checkout"
      when 12 then "Gemfile.lock does not include mutant"
      else "Locked mutation dependencies are unavailable in the execution runtime; the runtime must " \
        "provide the locked gems (installed bundle path, vendored cache, or prepared dependency image)"
      end
      raise "#{message} (exit code #{@exit_code})"
    end

    def create_agent_run!
      AgentRun.create!(
        project: project,
        agent_type: "api",
        status: "running",
        goal: "create_pr",
        focus: "general",
        trigger_type: "automatic",
        custom_prompt: "Scheduled mutation sweep against #{project.default_branch}",
        started_at: Time.current
      )
    end

    def record_metric!(agent_run:, results:)
      total_mutations = results.fetch(:total_mutations)
      killed_mutations = results.fetch(:killed_mutations)
      kill_rate = (killed_mutations.to_f / total_mutations).round(4)

      metric = QualityMetric.create!(
        agent_run: agent_run,
        metric_type: "automated",
        feedback_source: "system",
        source: QualityMetric::SCHEDULED_MUTATION_SWEEP_SOURCE,
        mutation_kill_rate: kill_rate,
        scores: { "mutation_kill_rate" => kill_rate },
        metadata: {
          "command" => command,
          "revision" => @revision,
          "exit_code" => @exit_code,
          "sweep_date" => sweep_date.iso8601,
          "total_mutations" => total_mutations,
          "killed_mutations" => killed_mutations,
          "source_path" => results[:source_path]
        }
      )

      QualityMetrics::EvaluateGate.call(quality_metric: metric)
      QualityAlerts::CheckGate.call(project: project) if project.quality_gates_enabled?
      metric
    end

    def record_failed_metric!(agent_run:, error:)
      QualityMetric.find_or_create_by!(agent_run:, metric_type: "automated") do |metric|
        metric.feedback_source = "system"
        metric.source = QualityMetric::SCHEDULED_MUTATION_SWEEP_SOURCE
        metric.metadata = {
          "command" => command,
          "revision" => @revision,
          "exit_code" => @exit_code,
          "sweep_date" => sweep_date.iso8601,
          "failed" => true,
          "stage" => @stage,
          "error_class" => error.class.name,
          "error_message" => error.message
        }
      end
    end

    def finalize_agent_run!(agent_run, status:, error_message: nil)
      completed_at = Time.current
      duration_seconds = if agent_run.started_at
        (completed_at - agent_run.started_at).round
      end

      agent_run.update_columns(
        status: status,
        completed_at: completed_at,
        duration_seconds: duration_seconds,
        error_message: error_message
      )
    end
  end
end
