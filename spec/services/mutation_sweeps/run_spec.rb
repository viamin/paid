# frozen_string_literal: true

require "rails_helper"

RSpec.describe MutationSweeps::Run do # @spec QUALITY-LOOPS-014
  describe ".call" do
    let(:project) { create(:project, primary_language: "Ruby") }
    let(:git) { instance_double(Containers::GitOperations, head_sha: "a" * 40) }
    let(:services) { instance_double(Containers::ServiceProvisioner, provision: {}, cleanup: nil) }
    let(:success) { Containers::Provision::Result.success(stdout: "PAID_BUNDLE=configured\n", stderr: "", exit_code: 0) }
    let(:report) { { total_mutations: 20, killed_mutations: 19, source_path: ".mutant/results/run.yml" } }
    let(:container_service) { instance_double(Containers::Provision) }

    before do
      create(:pre_commit_requirement, :mutation_test, project: project, account: project.account, name: "mutant")
      allow(Containers::ServiceProvisioner).to receive(:new).and_return(services)
      allow(Containers::GitOperations).to receive(:new).and_return(git)
      allow(git).to receive(:clone_and_checkout_branch)
      allow(Containers::Provision).to receive(:with_container).and_yield(container_service)
      allow(container_service).to receive(:execute).and_return(success)
      allow(MutantResultsReader).to receive(:read_in_container).with(directory: a_string_starting_with(".mutant/results/")).and_return(report)
      allow(QualityMetrics::EvaluateGate).to receive(:call)
      allow(QualityAlerts::CheckGate).to receive(:call)
    end

    it "records a scheduled mutation sweep quality metric" do
      metric = described_class.call(project: project, sweep_date: Date.new(2026, 5, 27))

      expect(metric).to be_persisted
      expect(Containers::Provision).to have_received(:with_container).with(
        agent_run: metric.agent_run, provider_credentials: false)
      expect(Containers::GitOperations).to have_received(:new).with(
        container_service:, agent_run: metric.agent_run,
        network_git_env: hash_including("AGENT_RUN_ID" => metric.agent_run.id.to_s, "PROXY_TOKEN" => metric.agent_run.proxy_token))
      expect(git).to have_received(:clone_and_checkout_branch).with(branch_name: project.default_branch, persist: false)
      expect(services).to have_received(:provision).with(metric.agent_run, network: anything)
      expect(services).to have_received(:cleanup).with(metric.agent_run)
      expect(metric.metadata).to include("revision" => "a" * 40)
    end

    it "uses the reported counts for the quality gate" do
      metric = described_class.call(project:)
      expect(metric.source).to eq("scheduled_mutation_sweep")
      expect(metric.mutation_kill_rate.to_f).to eq(0.95)
      expect(metric.scores).to include("mutation_kill_rate" => 0.95)
      expect(QualityMetrics::EvaluateGate).to have_received(:call).with(quality_metric: metric)
    end

    it "identifies an unsupported bundle before attempting the mutation command" do
      failure = Containers::Provision::Result.failure(error: "failed", stderr: "", exit_code: 12)
      allow(container_service).to receive(:execute).and_return(failure)
      expect { described_class.call(project:) }.to raise_error(/Gemfile.lock does not include mutant/)
      expect(QualityMetric.last.metadata).to include("stage" => "dependencies", "exit_code" => 12)
      expect(container_service).to have_received(:execute).once
      expect(services).to have_received(:cleanup)
    end

    it "reports an unmet runtime dependency prerequisite without scoring the sweep" do
      failure = Containers::Provision::Result.failure(error: "failed", stderr: "Could not find gem", exit_code: 1)
      allow(container_service).to receive(:execute).and_return(failure)

      expect { described_class.call(project:) }.to raise_error(/Locked mutation dependencies are unavailable/)
      expect(QualityMetric.last.metadata).to include("stage" => "dependencies", "failed" => true)
      expect(QualityMetric.last.mutation_kill_rate).to be_nil
    end

    it "prepares the locked dependencies for a Bundler sweep that does not run mutant directly" do
      PreCommitRequirement.find_by(name: "mutant").update!(command: "bundle exec rake mutant")

      described_class.call(project:)

      expect(container_service).to have_received(:execute)
        .with(array_including("sh", "-ec"), hash_including(timeout: 5.minutes, stream: true,
          env: { "GIT_ALLOW_PROTOCOL" => "file" })).once
    end

    it "runs a bundled wrapper with the verified image bundle and frozen lockfile" do
      PreCommitRequirement.find_by(name: "mutant").update!(command: "bundle exec rake mutant")
      prepared = Containers::Provision::Result.success(stdout: "PAID_BUNDLE=system\n\xFF\nPAID_BUNDLE=image\n", exit_code: 0)
      allow(container_service).to receive(:execute).and_return(prepared, success)

      described_class.call(project:)

      expect(container_service).to have_received(:execute).with(
        a_string_including("bundle exec rake mutant"),
        hash_including(env: { "BUNDLE_PATH" => "/usr/local/bundle", "BUNDLE_FROZEN" => "true" }))
    end

    it "removes the workspace path when using system gems for the mutation command" do
      prepared = Containers::Provision::Result.success(stdout: "PAID_BUNDLE=system\n", exit_code: 0)
      allow(container_service).to receive(:execute).and_return(prepared, success)

      described_class.call(project:)

      expect(container_service).to have_received(:execute).with(
        a_string_including("unset BUNDLE_PATH", "bundle exec mutant run"),
        hash_including(env: { "BUNDLE_PATH__SYSTEM" => "true", "BUNDLE_FROZEN" => "true" }))
    end

    it "rejects an unrecognized bundle selection without using a checkout-supplied path" do
      prepared = Containers::Provision::Result.success(stdout: "PAID_BUNDLE=/workspace/untrusted\n", exit_code: 0)
      allow(container_service).to receive(:execute).and_return(prepared)

      expect { described_class.call(project:) }.to raise_error(/bundle selection/)
      expect(container_service).to have_received(:execute).once
      expect(QualityMetric.last.metadata).to include("stage" => "dependencies")
      expect(QualityMetric.last.mutation_kill_rate).to be_nil
    end

    it "skips the dependency stage for a sweep command that does not use Bundler" do
      PreCommitRequirement.find_by(name: "mutant").update!(command: "bin/mutant run")

      described_class.call(project:)

      expect(container_service).to have_received(:execute).once
      expect(container_service).not_to have_received(:execute).with(array_including("sh", "-ec"), anything)
    end

    it "rejects a report without any mutation" do
      allow(MutantResultsReader).to receive(:read_in_container).and_return(report.merge(total_mutations: 0))
      expect { described_class.call(project:) }.to raise_error(/reported zero total mutations/)
      expect(QualityMetric.last.mutation_kill_rate).to be_nil
    end

    it "preserves the failed command status when no report was produced" do
      failure = Containers::Provision::Result.failure(error: "failed", stderr: "Could not locate Gemfile", exit_code: 10)
      allow(container_service).to receive(:execute).and_return(success, failure)
      allow(MutantResultsReader).to receive(:read_in_container).and_return(nil)

      expect { described_class.call(project:) }.to raise_error(/exit code 10/)
      expect(QualityMetric.last.metadata).to include("failed" => true, "exit_code" => 10)
      expect(QualityMetric.last.mutation_kill_rate).to be_nil
      expect(services).to have_received(:cleanup)
    end

    it "scores completed sweeps with surviving mutants even when Mutant exits one" do
      failure = Containers::Provision::Result.failure(error: "survivor", stderr: "", exit_code: 1)
      allow(container_service).to receive(:execute).and_return(success, failure)
      expect(described_class.call(project:).mutation_kill_rate.to_f).to eq(0.95)
    end

    it "retains the mutation failure when service cleanup also fails" do
      allow(container_service).to receive(:execute).and_raise(StandardError, "mutant exploded")
      allow(services).to receive(:cleanup).and_raise(StandardError, "cleanup failed")
      expect { described_class.call(project:) }.to raise_error(StandardError, "mutant exploded")
      expect(QualityMetric.last.metadata).to include("failed" => true, "error_message" => "mutant exploded")
    end

    it "rejects a report with execution errors" do
      allow(MutantResultsReader).to receive(:read_in_container).and_return(report.merge(errored: 1))
      expect { described_class.call(project:) }.to raise_error(/execution errors/)
      expect(QualityMetric.last.mutation_kill_rate).to be_nil
    end

    it "records a failed scheduled sweep marker when execution raises" do
      allow(container_service).to receive(:execute).and_raise(StandardError, "mutant exploded")

      expect {
        described_class.call(project: project, sweep_date: Date.new(2026, 5, 27))
      }.to raise_error(StandardError, "mutant exploded")

      metric = QualityMetric.last
      agent_run = AgentRun.last

      expect(metric.agent_run).to eq(agent_run)
      expect(metric.source).to eq("scheduled_mutation_sweep")
      expect(metric.mutation_kill_rate).to be_nil
      expect(metric.metadata).to include(
        "failed" => true,
        "error_class" => "StandardError",
        "error_message" => "mutant exploded",
        "sweep_date" => "2026-05-27"
      )
      expect(agent_run.reload.status).to eq("failed")
      expect(QualityMetrics::EvaluateGate).not_to have_received(:call)
      expect(QualityAlerts::CheckGate).not_to have_received(:call)
    end
  end
end
