# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe Issues::EnqueueEligible do # @spec EAGER-QUEUE-020
  self.use_transactional_tests = false

  it "admits only one recovery when two sweeps verify absence concurrently" do
    account = create(:account)
    project = create(:project, account:, auto_pick_enabled: true)
    issue = create(:issue, project:, paid_state: "failed", github_state: "open")
    source = failed_producer(project, issue)
    inventory_entered = Queue.new
    release_inventory = Queue.new
    stub_inventory(project, inventory_entered, release_inventory)

    workers = Array.new(2) { recovery_thread(project, issue) }
    Timeout.timeout(10) { 2.times { inventory_entered.pop } }
    2.times { release_inventory << true }
    workers.each { |worker| expect(worker.join(15)).to eq(worker) }
    workers.each(&:value)

    successors = issue.agent_runs.where.not(id: source.id)
    expect(successors.count).to eq(1)
    expect(successors.sole.external_metadata).to include("idle_timeout_recovery_source_id" => source.id)
    expect(source.reload.status).to eq("failed")
  ensure
    2.times { release_inventory&.push(true) }
    workers&.each { |worker| worker.join(15) }
    account&.destroy!
  end

  def failed_producer(project, issue)
    create(:agent_run, :failed, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
      started_at: 2.hours.ago, completed_at: 1.hour.ago, branch_name: "paid/concurrent-recovery",
      container_host: "local", container_id: nil,
      runners_attempted: [ { "success" => true, "output_chars" => 250 } ])
  end

  def stub_inventory(project, entered, release)
    github = instance_double(GithubClient, repository: double(id: project.github_id, full_name: project.full_name),
      matching_refs: [], pull_requests: [])
    allow(GithubClient).to receive(:new).and_return(github)
    backend = Containers::Backends::LocalDocker.new
    allow(Containers).to receive(:backend_for).with("local").and_return(backend)
    allow(backend).to receive(:get_volume) do
      entered << true
      release.pop
      raise Docker::Error::NotFoundError
    end
  end

  def recovery_thread(project, issue)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantContext.with(project.account) do
          described_class.call(Issue.find(issue.id), project: Project.find(project.id), reconcile_produced_work: true)
        end
      end
    end
  end
end
