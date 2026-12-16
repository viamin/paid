# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::RequestSourceClosureRecovery, ".call" do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account:) }
  let(:project) { create(:project, account:) }
  let(:run) { create(:agent_run, project:, status: "waiting_recovery") }

  after do
    account.destroy!
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "serializes acceptance with a state change at the enqueue boundary" do
    competing_run = AgentRun.find(run.id)
    original_perform_later = SourceClosureRecoveryJob.method(:perform_later)
    allow(SourceClosureRecoveryJob).to receive(:perform_later) do |*arguments, **options|
      lock_error = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantContext.with(account) do
            competing_run.with_lock("FOR UPDATE NOWAIT") { competing_run.update!(status: "completed") }
          end
        rescue ActiveRecord::LockWaitTimeout => error
          error
        end
      end.value
      expect(lock_error).to be_a(ActiveRecord::LockWaitTimeout)
      original_perform_later.call(*arguments, **options)
    end

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_queued
    expect(run.reload).to be_waiting_recovery
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to exist
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "keeps the accepted delivery when audit SQL fails" do
    with_persistent_queue do
      allow(Audit::RecordEvent).to receive(:call) do
        ActiveRecord::Base.connection.execute("SELECT 1 / 0")
      end

      result = described_class.call(agent_run: run, actor: user, boundary: "ui")

      expect(result).to be_queued_without_audit
      expect(pending_recovery_jobs).to exist
      expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
      expect(ActiveRecord::Base.connection.select_value("SELECT 1")).to eq(1)
    end
  end

  # @spec PARTIAL-CLOSEOUT-065 PARTIAL-CLOSEOUT-072
  it "refuses an operator without current run permission" do
    viewer = create(:user, :viewer, account:)

    result = described_class.call(agent_run: run, actor: viewer, boundary: "ui")

    expect(result).to be_unavailable
    expect(result.reason).to include("grant this operator permission to run agents")
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "preserves inherited adapters after persistent queue capture" do
    previous_adapter = ActiveJob::Base.queue_adapter
    replacement = ActiveJob::QueueAdapters::TestAdapter.new
    with_persistent_queue { }

    ActiveJob::Base.queue_adapter = replacement

    expect(SourceClosureRecoveryJob.queue_adapter).to equal(replacement)
  ensure
    ActiveJob::Base.queue_adapter = previous_adapter
  end

  def with_persistent_queue
    allow(SourceClosureRecoveryJob).to receive(:queue_adapter).and_return(GoodJob::Adapter.new(execution_mode: :external))
    yield
  ensure
    allow(SourceClosureRecoveryJob).to receive(:queue_adapter).and_call_original
    pending_recovery_jobs.destroy_all
  end

  def pending_recovery_jobs
    GoodJob::Job.unfinished.where(job_class: SourceClosureRecoveryJob.name)
      .where("serialized_params -> 'arguments' ->> 0 = ?", run.id.to_s)
  end
end
