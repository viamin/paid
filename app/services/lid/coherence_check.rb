# frozen_string_literal: true

module Lid
  class CoherenceCheck
    CHECK_TIMEOUT_SECONDS = 60
    # @spec LID-RUNS-003
    GOALS = %w[create_pr review lid_planning].freeze
    MARKER = "__PAID_LID_STATUS__"

    def self.call(...)
      new(...).call
    end

    def initialize(agent_run:, container_service:, logger: Rails.logger)
      @agent_run = agent_run
      @container_service = container_service
      @logger = logger
    end

    def call
      return skipped_result("goal_not_supported") unless GOALS.include?(agent_run.goal)

      result = container_service.execute(command, timeout: CHECK_TIMEOUT_SECONDS, stream: false, env: check_env)
      return persist_and_return(unavailable_result("exit_code_#{result[:exit_code]}")) unless result.success?

      output = [ result[:stdout], result[:stderr] ].compact.join("\n").strip

      marker_status = parse_marker(output)
      report = case marker_status
      when "skipped"
        skipped_result("not_lid_configured")
      when "unavailable"
        unavailable_result("missing_checker")
      else
        Lid::CoherenceReport.parse(output).to_h
      end

      persist_and_return(report)
    rescue StandardError => e
      report = unavailable_result("#{e.class.name}: #{e.message}")
      persist(report)
      logger.warn(
        message: "lid.coherence_check_failed",
        agent_run_id: agent_run.id,
        goal: agent_run.goal,
        error_class: e.class.name,
        error: e.message
      )
      report
    end

    private

    attr_reader :agent_run, :container_service, :logger

    # Structural inputs for the checker's spec-ID allocation collision
    # analysis: the integration target branch and the base the run's branch
    # grew from. The checker degrades to an advisory skip when either is
    # unresolvable in the container checkout — including an upstream-mode
    # project, whose merge target is the upstream repository's default
    # branch rather than the fork's, and is never reachable through the
    # container's `origin` remote (which always clones the fork).
    # @spec LID-RUNS-015
    def check_env
      {
        "LID_TARGET_BRANCH" => target_branch,
        "LID_BASE_SHA" => agent_run.base_commit_sha.presence,
        "LID_TARGET_UNREACHABLE" => unreachable_target_reason
      }.compact
    end

    def target_branch
      default_branch = agent_run.project&.default_branch
      default_branch.presence || "main"
    end

    def unreachable_target_reason
      return unless agent_run.project&.upstream_pr_target?

      "merge target is the upstream repository (#{agent_run.project.upstream_full_name}), " \
        "not reachable from the container's origin remote (the fork)"
    end

    def command
      [
        "bash",
        "-lc",
        <<~BASH
          if [ ! -f bin/coherence-check.mjs ]; then
            echo "#{MARKER} unavailable"
            exit 0
          fi

          if ! grep -q '^## LID' AGENTS.md 2>/dev/null \
            && ! grep -q '^## LID' CLAUDE.md 2>/dev/null \
            && [ ! -f docs/high-level-design.md ] \
            && [ ! -d docs/intent ]; then
            echo "#{MARKER} skipped"
            exit 0
          fi

          ./bin/coherence-check.mjs
        BASH
      ]
    end

    def parse_marker(output)
      output[/#{MARKER} (\w+)/, 1]
    end

    def skipped_result(reason)
      {
        "status" => "skipped",
        "summary_line" => "LID coherence check skipped: #{reason.tr('_', ' ')}."
      }
    end

    def unavailable_result(reason)
      {
        "status" => "unavailable",
        "summary_line" => "LID coherence check unavailable: #{reason}."
      }
    end

    def persist_and_return(report)
      persist(report)
      log_findings(report)
      report
    end

    def persist(report)
      metadata = agent_run.external_metadata.deep_dup
      metadata["lid_coherence"] = report
      agent_run.update!(external_metadata: metadata)
    end

    def log_findings(report)
      return unless report["status"] == "failed"

      agent_run.log!("system", report["summary_line"])
      logger.warn(
        message: "lid.coherence_soft_block",
        agent_run_id: agent_run.id,
        goal: agent_run.goal,
        summary: report["summary_line"]
      )
    end
  end
end
