# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe PullRequests::EmptyRepairReconciliation do
  self.use_transactional_tests = false

  let(:project) { create(:project) }
  let(:source_issue) { create(:issue, project:) }
  let(:pull_request) { create(:issue, :pull_request, project:, parent_issue: source_issue, github_state: "open", github_number: 42) }
  let(:agent_run) { create(:agent_run, :completed, project:, issue: pull_request, source_pull_request_number: 42) }
  let(:client) { instance_double(GithubClient) }
  let(:base) { "a" * 40 }
  let(:head) { "b" * 40 }
  let(:files) { [] }

  before do
    allow(client).to receive(:pull_request_ref_oids).with(project.full_name, 42, named_base: true)
      .and_return({ base:, head: })
    allow(client).to receive(:detailed_pull_request_files)
      .with(project.full_name, 42, base_sha: base, head_sha: head).and_return(files)
    allow(PartialCloseouts::Assessment).to receive(:call).with(source_issue)
      .and_return(instance_double(PartialCloseouts::Assessment::Result, assessment: {}))
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call).and_return("disposition" => "track")
  end

  after do
    project.account.destroy!
  end

  it "records a withdrawn outcome for an introduced-then-reverted repair without claiming source delivery" do # @spec FOCUSED-RUN-008
    result = described_class.call(pull_request:, agent_run:, client:)

    expect(result).to have_attributes(outcome: :withdrawn, base_sha: base, head_sha: head)
  end

  it "supports no-change closeout only when the existing semantic source assessment is current and satisfied" do # @spec FOCUSED-RUN-008
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call).and_return("disposition" => "close")

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:already_represented)
  end

  it "does not classify unavailable comparison evidence as empty" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:detailed_pull_request_files).and_raise(GithubClient::IncompleteComparisonError)

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:comparison_unavailable)
  end

  it "records unavailable evidence when the initial named-ref read fails" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:pull_request_ref_oids).and_raise(GithubClient::Error, "GitHub unavailable")

    expect(described_class.call(pull_request:, agent_run:, client:)).to have_attributes(
      outcome: :comparison_unavailable, base_sha: nil, head_sha: nil
    )
  end

  it "rejects comparison evidence when the detailed read observes moved refs" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:detailed_pull_request_files).and_raise(GithubClient::ComparisonMovedError)

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:comparison_moved)
  end

  it "does not reconcile while another active owner is repairing the same PR" do # @spec FOCUSED-RUN-008
    create(:agent_run, :running, project:, issue: pull_request, source_pull_request_number: 42)

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:active_owner)
    expect(client).not_to have_received(:detailed_pull_request_files)
  end

  it "refuses reconciliation when an owner starts while source acceptance is assessed" do # @spec FOCUSED-RUN-008
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call) do
      create(:agent_run, :running, project:, issue: pull_request, source_pull_request_number: 42)
      { "disposition" => "track" }
    end

    expect(described_class.record!(pull_request:, agent_run:, client:).outcome).to eq(:active_owner)
    expect(agent_run.reload.reconciliation.dig("empty_repair_reconciliation", "outcome")).to eq("active_owner")
  end

  it "waits for concurrent owner admission before recording the reconciliation" do # @spec FOCUSED-RUN-008
    agent_run
    owner_locked = Queue.new
    release_owner = Queue.new
    reconciliation_backend = Queue.new
    owner = start_owner_admission(owner_locked, release_owner)
    Timeout.timeout(5) { owner_locked.pop }

    reconciliation = start_reconciliation(reconciliation_backend)
    wait_for_project_lock(Timeout.timeout(5) { reconciliation_backend.pop })
    release_owner << true

    expect(thread_value(reconciliation)).to have_attributes(outcome: :active_owner, base_sha: base, head_sha: head)
    expect(agent_run.reload.reconciliation.dig("empty_repair_reconciliation", "outcome")).to eq("active_owner")
  ensure
    release_owner&.push(true) if owner&.alive?
    owner&.join
    reconciliation&.join
  end

  it "does not record available non-empty comparison evidence as unavailable" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:detailed_pull_request_files).and_return([ { filename: "app/models/issue.rb" } ])

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:not_applicable)
    expect(PartialCloseouts::SourceClosureDisposition).not_to have_received(:call)
  end

  it "is repeatable without creating another repair owner or source-closure claim" do # @spec FOCUSED-RUN-008
    first = described_class.call(pull_request:, agent_run:, client:)
    second = described_class.call(pull_request:, agent_run:, client:)

    expect(second).to eq(first)
    expect(PartialCloseouts::SourceClosureDisposition).to have_received(:call).twice
  end

  def start_owner_admission(locked, release)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantContext.with_system_access do
          Project.transaction do
            Project.find(project.id).lock!
            locked << true
            create(:agent_run, :running, project:, issue: pull_request, source_pull_request_number: 42)
            release.pop
          end
        end
      end
    end
  end

  def start_reconciliation(backend)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        backend << connection.select_value("SELECT pg_backend_pid()")
        TenantContext.with_system_access do
          described_class.record!(pull_request:, agent_run:, client:)
        end
      end
    end
  end

  def wait_for_project_lock(backend_pid)
    Timeout.timeout(5) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
          SELECT EXISTS (
            SELECT 1 FROM pg_stat_activity
            WHERE pid = #{Integer(backend_pid)} AND wait_event_type = 'Lock'
          )
        SQL
        break if ActiveModel::Type::Boolean.new.cast(waiting)

        Thread.pass
      end
    end
  end

  def thread_value(thread)
    raise "Reconciliation timed out" unless thread.join(5)

    thread.value
  end
end
