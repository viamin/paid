# frozen_string_literal: true

module Ci
  # @spec AUTO-MERGE-020
  class RetryReceipt
    OBSERVATION_WINDOW = 30.minutes
    PENDING_STATUSES = %w[queued requested waiting pending in_progress].freeze

    def initialize(receipt:, head_sha:, observing:, checks:)
      current = head_sha.present? && receipt&.fetch("head_sha", nil) == head_sha ? receipt : {}
      @runs = current.fetch("runs", {})
      @prior_checks = current["prior_checks"]
      @requested_at_by_run = current.fetch("requested_at_by_run", {})
      @observing = observing
      @head_sha = head_sha
      @inventory_complete = checks.none? { |check| self.class.incomplete_inventory?(check) }
      @workflows = checks.select { |check| check[:workflow_run] && check[:head_sha] == head_sha }
        .index_by { |check| check[:workflow_run_id].to_s }
    end

    def tracked?(run_id)
      @runs.key?(run_id)
    end

    def actionable(failures)
      failures.reject do |check|
        run_id = self.class.run_id(check)
        workflow = @workflows[run_id]
        next PENDING_STATUSES.include?(workflow&.fetch(:status, nil)) unless tracked?(run_id)

        if workflow.nil? || workflow[:run_attempt].to_i < @runs.fetch(run_id)
          observing?(run_id)
        elsif workflow[:status] == "completed"
          !check[:workflow_run] && (@prior_checks.nil? || Array(@prior_checks[run_id]).include?(self.class.check_identity(check)))
        else
          PENDING_STATUSES.include?(workflow[:status]) || observing?(run_id)
        end
      end
    end

    def next_attempt(run_id)
      [ @workflows[run_id]&.fetch(:run_attempt, nil).to_i, 1 ].max + 1
    end

    def rerunnable?(check)
      return false unless @inventory_complete && @head_sha.present? && check[:app_slug] == "github-actions" && check[:head_sha] == @head_sha

      run_id = check[:workflow_run_id]&.to_s
      workflow = @workflows[run_id]
      workflow && !tracked?(run_id) && workflow[:status] == "completed" &&
        %w[failure cancelled timed_out stale].include?(workflow[:conclusion]) && workflow[:run_attempt].to_i.positive?
    end

    def observing?(run_id)
      requested_at = @requested_at_by_run[run_id]
      return @observing unless requested_at

      Time.iso8601(requested_at) > OBSERVATION_WINDOW.ago
    end
    private :observing?

    def self.incomplete_inventory?(check)
      check[:workflow_run] && check[:workflow_run_id] == 0
    end

    def self.check_identity(check)
      check[:id]&.to_s || check[:details_url]
    end

    def self.run_id(check)
      return unless check[:workflow_run] || check[:app_slug] == "github-actions"

      check[:workflow_run_id]&.to_s
    end
  end
end
