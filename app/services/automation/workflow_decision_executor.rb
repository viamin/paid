# frozen_string_literal: true

module Automation
  class WorkflowDecisionExecutor
    def self.call(workflow:, project_id:, result:, require_followup_admission: false)
      new(workflow:, project_id:, require_followup_admission:).call(result)
    end

    # @spec AUTO-MERGE-019
    def self.admitted_followup?(result)
      return false unless result

      return true if result[:queued]
      return result[:same_admission] if result.key?(:same_admission)

      # Previously recorded activity results lack the admission marker.
      result[:duplicate] && result[:cross_goal] == false && result[:agent_run_id].present?
    end

    def initialize(workflow:, project_id:, require_followup_admission:)
      @workflow = workflow
      @project_id = project_id
      @create_pr_queue_results = {}
      @require_followup_admission = require_followup_admission
    end

    def call(result)
      Array(result[:decisions]).each do |decision|
        execute(decision.deep_symbolize_keys)
      end
    end

    private

    attr_reader :workflow, :project_id

    def execute(decision)
      return skip_record_pr_followup?(decision) if decision[:type] == "record_pr_followup"

      result = workflow.execute_automation_decision(project_id:, decision:)
      record_create_pr_queue_result(decision, result)
      result
    end

    def record_create_pr_queue_result(decision, result)
      return unless decision[:type] == "queue_create_pr_run"

      @create_pr_queue_results[decision[:issue_id]] = result
    end

    def skip_record_pr_followup?(decision)
      issue_id = decision[:issue_id]
      return workflow.execute_automation_decision(project_id:, decision:) unless @create_pr_queue_results.key?(issue_id)

      queue_result = @create_pr_queue_results[issue_id]
      if @require_followup_admission
        return unless self.class.admitted_followup?(queue_result)

        return workflow.execute_automation_decision(project_id:, decision:)
      end

      return nil if queue_result.nil?
      return workflow.execute_automation_decision(project_id:, decision:) if queue_result[:queued]
      return workflow.execute_automation_decision(project_id:, decision:) unless queue_result[:cross_goal]

      nil
    end
  end
end
