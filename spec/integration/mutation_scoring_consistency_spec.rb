# frozen_string_literal: true

require "rails_helper"

# The scheduled sweep and the pre-commit evaluator both decide whether a Mutant
# report can carry a score. They share one rule set, so a report that one
# surface refuses to score must be refused by the other for the same reason.
# @spec QUALITY-LOOPS-014
RSpec.describe "Mutation report scoring across the sweep and pre-commit surfaces", type: :model do
  let(:account) { create(:account) }
  let(:project) { create(:project, account: account, primary_language: "Ruby") }
  let(:services) { instance_double(Containers::ServiceProvisioner, provision: {}, cleanup: nil) }
  let(:container_service) { instance_double(Containers::Provision) }
  let(:success) { Containers::Provision::Result.success(stdout: "PAID_BUNDLE=configured\n", stderr: "", exit_code: 0) }
  let(:agent_run) do
    create(:agent_run, project: project, container_id: "container-123").tap do |run|
      run.update!(worktree_path: Containers::Provision::WORKSPACE_MOUNT)
    end
  end

  before do
    create(:pre_commit_requirement, :mutation_test, project: project, account: account, name: "mutant",
      failure_behavior: "warn")
    allow(Containers::ServiceProvisioner).to receive(:new).and_return(services)
    allow(Containers::GitOperations).to receive(:new)
      .and_return(instance_double(Containers::GitOperations, head_sha: "a" * 40, clone_and_checkout_branch: nil))
    allow(Containers::Provision).to receive(:with_container).and_yield(container_service)
    allow(QualityMetrics::EvaluateGate).to receive(:call)
    allow(QualityAlerts::CheckGate).to receive(:call)
    allow(agent_run).to receive(:log!)
  end

  def sweep_rejection(report, exit_code)
    allow(MutantResultsReader).to receive(:read_in_container).and_return(report)
    allow(container_service).to receive(:execute).and_return(success,
      Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: exit_code))
    MutationSweeps::Run.call(project:)
    nil
  rescue StandardError => e
    e.message[/Scheduled mutation sweep (.*) \(exit code/, 1]
  end

  def pre_commit_rejection(report, exit_code)
    allow(MutantResultsReader).to receive(:read_in_container).and_return(report)
    allow(agent_run).to receive(:execute_in_execution_environment)
      .and_return(Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: exit_code))
    check = PreCommitRequirements::Evaluate.call(agent_run:)[:results].first
    check[:output].to_s[/Mutation check (.*)/, 1]
  end

  def mutant_report(total, killed, errored: 0)
    { total_mutations: total, killed_mutations: killed, errored: errored,
      alive_mutations: [], source_path: ".mutant/results/run.yml" }
  end

  it "refuses to score the same reports for the same reason" do
    cases = {
      "a missing report" => [ nil, 0, "produced no valid mutant results" ],
      "an errored report" => [ mutant_report(4, 3, errored: 1), 0, "reported execution errors" ],
      "a report without mutations" => [ mutant_report(0, 0), 0, "reported zero total mutations" ],
      "a failing exit code without survivors" => [ mutant_report(4, 4), 1, "reported no survivors with a failing exit code" ]
    }

    cases.each do |description, (report, exit_code, expected)|
      expect(sweep_rejection(report, exit_code)).to eq(expected), "scheduled sweep: #{description}"
      expect(pre_commit_rejection(report, exit_code)).to eq(expected), "pre-commit check: #{description}"
    end
  end
end
