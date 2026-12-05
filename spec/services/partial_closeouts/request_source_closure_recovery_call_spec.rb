# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::RequestSourceClosureRecovery, ".call" do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }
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
          TenantContext.with_system_access do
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
end
