# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-011
RSpec.describe ReassessConflictRepairScopeJob do
  let(:project) { create(:project) }
  let(:requester) { create(:user, :member, account: project.account) }
  let(:run) { create(:agent_run, project:) }

  context "when tenant setup stalls" do
    around do |example|
      original = described_class.perform_timeout
      described_class.perform_timeout = 1
      example.run
    ensure
      described_class.perform_timeout = original
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "bounds the complete perform and restores the caller's tenant context" do
      job = described_class.new(run.id, requested_by_id: requester.id)
      allow(job).to receive(:notify_terminal_failure)
      allow(job).to receive(:tenant_account) do
        Queue.new.pop
      rescue StandardError
        Queue.new.pop
      end
      original = [ Current.account, TenantContext.bypass_enabled? ]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect {
        Timeout.timeout(4, Class.new(Exception)) { job.perform_now }
      }.to raise_error(ApplicationJob::PerformTimeoutError)

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
      expect([ Current.account, TenantContext.bypass_enabled? ]).to eq(original)
    end
  end

  it "reauthorizes the requester at execution time" do
    requester.membership_for(project.account).update!(role: :viewer)

    expect {
      described_class.perform_now(run.id, requested_by_id: requester.id)
    }.to raise_error(Pundit::NotAuthorizedError, /no longer authorized/)
  end

  it "rejects a retry without a requesting actor" do
    expect {
      described_class.perform_now(run.id, requested_by_id: nil)
    }.to raise_error(Pundit::NotAuthorizedError, /no longer authorized/)
  end

  it "does not reassess a manual producer" do
    run.update!(trigger_type: "manual")
    expect(ConflictRepairs::ReassessScope).not_to receive(:call)

    described_class.perform_now(run.id, requested_by_id: requester.id)
  end
end
