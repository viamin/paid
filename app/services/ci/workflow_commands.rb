# frozen_string_literal: true

module Ci
  # Derives the commands a failing GitHub Actions check runs from the
  # repository's own CI workflow file at the PR head. That file is the trusted
  # source for what the check executes: the GitHub Checks API exposes no
  # per-check command, and the runner log is missing exactly when a check
  # failed during setup.
  #
  # @spec FOCUSED-RUN-023
  class WorkflowCommands
    MAX_COMMANDS = 12
    MAX_COMMAND_CHARS = 200

    # @param check_names [Array<String>] the failing checks' names
    # @param workflow_files [Array<Hash>] workflow files as +{ path:, content: }+
    # @return [Hash] check name => +{ path: String, commands: Array<String> }+
    def self.call(check_names:, workflow_files:)
      new(check_names:, workflow_files:).call
    end

    def initialize(check_names:, workflow_files:)
      @check_names = Array(check_names).filter_map { |name| name.to_s.strip.presence }.uniq
      @documents = Array(workflow_files).filter_map { |file| document_for(file) }
    end

    def call
      @check_names.index_with { |name| commands_for(name) }
    end

    private

    def document_for(file)
      jobs = parse_jobs(file[:content])
      jobs.empty? ? nil : { path: file[:path], jobs: }
    end

    def commands_for(name)
      @documents.each do |document|
        job = matching_job(document[:jobs], name)
        next if job.nil?

        commands = commands_in(job)
        return { path: document[:path], commands: } if commands.any?
      end

      { path: nil, commands: [] }
    end

    def parse_jobs(content)
      document = YAML.safe_load(content.to_s, aliases: false, permitted_classes: [], symbolize_names: false)
      return {} unless document.is_a?(Hash)

      jobs = document["jobs"]
      jobs.is_a?(Hash) ? jobs : {}
    rescue Psych::Exception
      {}
    end

    # GitHub names a check after its job: the job's declared name when it has
    # one, otherwise the job id. A matrix job appends its values.
    def matching_job(jobs, name)
      jobs.filter_map { |job_id, job| job if matches_check?(job_id, job, name) }.first
    end

    def matches_check?(job_id, job, name)
      return false unless job.is_a?(Hash)

      job_names(job_id, job).any? { |candidate| name_matches?(candidate, name) }
    end

    def job_names(job_id, job)
      [ job["name"], job_id ].compact.map(&:to_s).reject(&:blank?).uniq
    end

    def name_matches?(candidate, name)
      return true if name.casecmp?(candidate)

      name.downcase.start_with?("#{candidate.downcase} (")
    end

    def commands_in(job)
      steps = job["steps"]
      return [] unless steps.is_a?(Array)

      steps.filter_map { |step| command_in(step) }.uniq.first(MAX_COMMANDS)
    end

    # A multi-line script step is a script, not one rerunnable command, so it
    # is not listed as a command the agent can rerun on its own.
    def command_in(step)
      return nil unless step.is_a?(Hash)

      run = step["run"]
      return nil unless run.is_a?(String)

      command = run.strip
      return nil unless Ci::RepairEvidence.bounded_command?(command)
      return nil if command.length > MAX_COMMAND_CHARS

      command
    end
  end
end
