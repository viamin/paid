# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::ManualRunRetryPolicy do
  describe "#assess" do
    [
      { result_commit_sha: "b" * 40 },
      { runners_attempted: [ { "runner" => "codex", "success" => true, "execution_kind" => "main_agent", "output_chars" => 250 } ] }
    ].each do |output|
      # @spec MANUAL-RUN-RETRY-003
      it "refuses produced output #{output.keys.first} without renewing the retry allowance" do
        run = create(:agent_run, :failed, :manual, :with_custom_prompt, goal: "create_pr", iterations: 0, **output)

        expect(described_class.new.assess(run)).to have_attributes(eligible?: false, reason: :implementation_work_produced, attempt: 1)
        expect(run.reload.manual_retry_attempt).to eq(0)
      end
    end

    # @spec MANUAL-RUN-RETRY-003
    it "retains ordinary retry eligibility when no output exists" do
      run = create(:agent_run, :failed, :manual, :with_custom_prompt, goal: "create_pr", iterations: 0,
        result_commit_sha: nil, unpublished_result_commit_sha: nil, runners_attempted: [])

      expect(described_class.new.assess(run)).to have_attributes(eligible?: true, reason: :eligible, attempt: 1)
    end

    # @spec MANUAL-RUN-RETRY-003
    it "refuses an unpublished retained commit before execution counters record work" do
      run = create(:agent_run, :failed, :manual, :with_custom_prompt, goal: "create_pr",
        result_commit_sha: nil, unpublished_result_commit_sha: "a" * 40, iterations: 0, runners_attempted: [])

      expect(run).to be_no_observable_work
      expect(described_class.new.assess(run)).to have_attributes(
        eligible?: false,
        reason: :implementation_work_produced,
        attempt: 1
      )
    end
  end

  describe "#build_successor!" do
    # @spec MAINT-015 MAINT-OPT-008 — retries preserve the maintenance context snapshot.
    it "carries the maintenance context verbatim onto the successor run" do
      original = create(:agent_run, goal: "maintenance", status: "failed", issue: nil,
        custom_prompt: "Audit workflow A", trigger_type: "manual",
        maintenance_type: "future_type", maintenance_objective: "unnecessary_code",
        maintenance_recipe_version: "1",
        maintenance_guidance: "Audit workflow A", maintenance_scope: "app/workflows/a.rb",
        maintenance_scope_kind: "named", maintenance_pinned_revision: "main",
        maintenance_limits: { "max_execution_seconds" => 7200 },
        base_commit_sha: "a" * 40)

      successor = described_class.new.build_successor!(original, 1)

      expect(successor).to have_attributes(
        maintenance_type: "future_type",
        maintenance_objective: "unnecessary_code",
        maintenance_recipe_version: "1",
        maintenance_guidance: "Audit workflow A",
        maintenance_scope: "app/workflows/a.rb",
        maintenance_scope_kind: "named",
        maintenance_pinned_revision: "main",
        base_commit_sha: "a" * 40
      )
      expect(successor.maintenance_limits).to eq("max_execution_seconds" => 7200)
    end
  end
end
