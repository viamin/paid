# frozen_string_literal: true

module PreCommitRequirements
  # Evaluates pre-commit requirements for an agent run by executing configured
  # checks and collecting results. Supports auto-fix mode where a failing check
  # can be retried after running its fix command.
  #
  # Called from RunAgentActivity after the agent commits changes and before
  # the branch is pushed. Blocking failures prevent the PR from being created.
  #
  # @example
  #   result = PreCommitRequirements::Evaluate.call(agent_run: agent_run)
  #   result[:passed]     # => true/false
  #   result[:results]    # => [{ requirement: ..., passed: true/false, output: "..." }, ...]
  #   result[:blocking]   # => true if any blocking check failed
  class Evaluate
    MAX_AUTO_FIX_ATTEMPTS = 3

    attr_reader :agent_run

    def initialize(agent_run:)
      @agent_run = agent_run
    end

    def self.call(...)
      new(...).call
    end

    def self.requirements_for(agent_run)
      PreCommitRequirement.resolve(
        project: agent_run.project,
        user: agent_run.settings_user
      ).select(&:run_before_commit?).reject { |requirement| requirement.check_type == "performance_measurement" }
    end

    def call # @spec QUALITY-LOOPS-002 QUALITY-LOOPS-010 PARTIAL-CLOSEOUT-042
      requirements = self.class.requirements_for(agent_run)

      return { passed: true, results: [], blocking: false } if requirements.empty?

      results = requirements.map { |req| evaluate_requirement(req) }
      blocking = results.any? { |r| r[:blocking] && !r[:passed] }

      {
        passed: results.all? { |r| r[:passed] || !r[:blocking] },
        results: results,
        blocking: blocking
      }
    end

    private

    def evaluate_requirement(requirement)
      result = run_check(requirement)

      if !result[:passed] && requirement.auto_fix? && requirement.fix_command.present?
        result = attempt_auto_fix(requirement)
      end

      log_result(requirement, result)

      {
        requirement_id: requirement.id,
        name: requirement.name,
        check_type: requirement.check_type,
        passed: result[:passed],
        output: result[:output],
        quality_feedback: result[:quality_feedback],
        blocking: requirement.blocking?,
        failure_behavior: requirement.failure_behavior,
        auto_fixed: result[:auto_fixed] || false
      }
    end

    def run_check(requirement)
      directory = mutation_results_directory(requirement)
      clear_stale_mutation_result if directory
      return attach_quality_feedback(requirement, { passed: false, output: "No container available" }) unless agent_run.container_id.present?

      command = resolve_command(requirement, directory:)

      result = agent_run.execute_in_execution_environment(command, stream: false)
      passed = container_result_success?(result)
      output = container_result_output(result)
      check = { passed: passed, output: output.to_s.truncate(10_000) }
      return container_mutation_feedback(check, directory, result[:exit_code]) if directory

      attach_quality_feedback(requirement, check)
    rescue Containers::Provision::ExecutionError => e
      error_output = execution_error_output(e)
      attach_quality_feedback(requirement, { passed: false, output: error_output.truncate(10_000) })
    rescue Containers::Provision::Error => e
      attach_quality_feedback(requirement, { passed: false, output: normalize_output_text(e.message).truncate(10_000) })
    end

    def attempt_auto_fix(requirement)
      unless agent_run.container_id.present?
        return { passed: false, output: "No container available for auto-fix", auto_fixed: false }
      end

      MAX_AUTO_FIX_ATTEMPTS.times do |attempt|
        fix_result = agent_run.execute_in_execution_environment(requirement.fix_command, stream: false)

        unless container_result_success?(fix_result)
          fix_output = container_result_output(fix_result).to_s.truncate(10_000)
          return { passed: false, output: "Auto-fix failed: #{fix_output}".truncate(10_000), auto_fixed: false }
        end

        result = run_check(requirement)
        if result[:passed]
          return result.merge(auto_fixed: true)
        end

        log_auto_fix_attempt(requirement, attempt + 1, result)
      rescue Containers::Provision::ExecutionError => e
        error_output = execution_error_output(e)
        return { passed: false, output: "Auto-fix failed: #{error_output}".truncate(10_000), auto_fixed: false }
      rescue Containers::Provision::Error => e
        error_message = normalize_output_text(e.message)
        return { passed: false, output: "Auto-fix failed: #{error_message}".truncate(10_000), auto_fixed: false }
      end

      { passed: false, output: "Auto-fix exhausted after #{MAX_AUTO_FIX_ATTEMPTS} attempts", auto_fixed: false }
    end

    def container_result_success?(result)
      result.success?
    end

    def resolve_command(requirement, directory: nil) # @spec QUALITY-LOOPS-003
      return requirement.command unless requirement.check_type == "mutation_test"

      MutantResultsReader.with_results_dir(requirement.command, directory: directory || MutantResultsReader::RESULTS_DIRECTORY)
    end

    # Extracts stdout, stderr, and exit_code from an ExecutionError for
    # richer diagnostic output than e.message alone.
    def execution_error_output(error)
      parts = [ normalize_output_text(error.stdout), normalize_output_text(error.stderr) ].reject(&:blank?)
      output = parts.join("\n")
      return output if output.present?

      error.exit_code ? "Command exited with code #{error.exit_code}" : normalize_output_text(error.message)
    end

    def container_result_output(result)
      stdout = normalize_output_text(result[:stdout])
      stderr = normalize_output_text(result[:stderr])

      combined = [ stdout, stderr ].reject(&:blank?).join("\n")
      return combined if combined.present?

      exit_code = result[:exit_code]
      exit_code ? "Command exited with code #{exit_code}" : ""
    end

    include OutputSanitizer

    # @spec QUALITY-LOOPS-014
    def container_mutation_feedback(result, directory, exit_code)
      return result unless [ 0, 1 ].include?(exit_code)

      report = MutantResultsReader.read_in_container(directory:, &agent_run.method(:execute_in_execution_environment))
      rejection = MutantResultsReader.scoring_rejection(report, exit_code: exit_code)
      # A failed command without a report keeps its own diagnostic.
      return result if report.nil? && !result[:passed]
      return result.merge(passed: false, output: "Mutation check #{rejection}") if rejection

      record_mutation_result(report)
      feedback = QualityFeedback::ParseMutant.from_report(report)
      return apply_mutation_feedback(result, feedback) if feedback.errors.any?
      return result.merge(passed: false, output: "Mutation check reported surviving mutants") if report[:killed_mutations] < report[:total_mutations]

      result
    end

    # Container-backed mutation checks publish their report inside the
    # container workspace, so each check needs its own results directory.
    def mutation_results_directory(requirement)
      return unless container_backed_mutation_check?(requirement)

      File.join(MutantResultsReader::RESULTS_DIRECTORY, SecureRandom.hex(16))
    end

    def container_backed_mutation_check?(requirement)
      requirement.check_type == "mutation_test" &&
        agent_run.worktree_path == Containers::Provision::WORKSPACE_MOUNT
    end

    def clear_stale_mutation_result
      return unless agent_run.external_metadata["mutation_result"].present?

      record_mutation_result(nil)
    end

    def record_mutation_result(report)
      counts = report&.slice(:total_mutations, :killed_mutations)&.stringify_keys
      agent_run.with_lock do
        agent_run.update!(external_metadata: agent_run.external_metadata.merge("mutation_result" => counts))
      end
    end

    def attach_quality_feedback(requirement, result)
      return result unless requirement.check_type == "mutation_test"
      return result if agent_run.worktree_path.blank?
      # A container workspace path has no host-side report to read.
      return result if agent_run.worktree_path == Containers::Provision::WORKSPACE_MOUNT

      feedback = QualityFeedbackService.new(
        worktree_path: agent_run.worktree_path,
        language: "ruby"
      ).mutation_result
      apply_mutation_feedback(result, feedback)
    end

    def apply_mutation_feedback(result, feedback)
      return result if feedback.errors.empty?

      messages = feedback.errors.map do |error|
        location = [ error[:file].presence, error[:line] ].compact.join(":")
        "#{location} #{error[:message]}".strip
      end

      result.merge(
        passed: false,
        output: messages.join("\n").truncate(10_000),
        quality_feedback: feedback
      )
    end

    def log_result(requirement, result)
      status = result[:passed] ? "passed" : "failed"
      agent_run.log!(
        "system",
        "Pre-commit check '#{requirement.name}' #{status}",
        metadata: {
          event: "pre_commit_check",
          requirement_id: requirement.id,
          check_type: requirement.check_type,
          passed: result[:passed],
          failure_behavior: requirement.failure_behavior,
          auto_fixed: result[:auto_fixed] || false,
          quality_feedback: result[:quality_feedback]&.to_h,
          output_preview: result[:output].to_s.truncate(500)
        }
      )
    end

    def log_auto_fix_attempt(requirement, attempt, result)
      agent_run.log!(
        "system",
        "Auto-fix attempt #{attempt}/#{MAX_AUTO_FIX_ATTEMPTS} for '#{requirement.name}' did not resolve the issue",
        metadata: {
          event: "pre_commit_check",
          requirement_id: requirement.id,
          attempt: attempt,
          output_preview: result[:output].to_s.truncate(500)
        }
      )
    end
  end
end
