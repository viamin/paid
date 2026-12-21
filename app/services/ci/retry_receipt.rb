# frozen_string_literal: true

module Ci
  # @spec AUTO-MERGE-020
  class RetryReceipt
    def initialize(receipt:, head_sha:, observing:, checks:)
      current = head_sha.present? && receipt&.fetch("head_sha", nil) == head_sha ? receipt : {}
      @runs = current.fetch("runs", {})
      @prior_checks = current["prior_checks"]
      @observing = observing
      @workflows = checks.select { |check| check[:workflow_run] }.index_by { |check| check[:workflow_run_id].to_s }
    end

    def tracked?(run_id)
      @runs.key?(run_id)
    end

    def actionable(failures)
      failures.reject do |check|
        run_id = self.class.run_id(check)
        next false unless tracked?(run_id)

        workflow = @workflows[run_id]
        if workflow.nil? || workflow[:run_attempt].to_i < @runs.fetch(run_id)
          @observing
        elsif workflow[:status] != "completed"
          true
        else
          !check[:workflow_run] && (@prior_checks.nil? || Array(@prior_checks[run_id]).include?(self.class.check_identity(check)))
        end
      end
    end

    def next_attempt(run_id)
      [ @workflows[run_id]&.fetch(:run_attempt, nil).to_i, 1 ].max + 1
    end

    def self.check_identity(check)
      check[:id]&.to_s || check[:details_url]
    end

    def self.run_id(check)
      check[:workflow_run_id]&.to_s || FailureContext.actions_run_id_from_url(check[:details_url])
    end
  end
end
