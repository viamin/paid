# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::RetryPolicy do
  before do
    allow(CloseoutVerifications::Evidence).to receive(:renewal_blocker_for).and_return(nil)
  end

  def reviewed_mapping(policy)
    Data.define(:retry_policy, :execution_path).new(policy, "technical_prerequisite")
  end

  def passed_run(generation, completed_at)
    Data.define(:status, :closeout_verification_generation, :completed_at, :verification_result)
      .new("completed", generation, completed_at, { "closeout_verification" => {
        "outcome" => "observed", "technical_evidence" => { "cleanup" => { "completed" => true } }
      } })
  end

  def failed_run(generation, completed_at)
    Data.define(:status, :closeout_verification_generation, :completed_at, :verification_result)
      .new("completed", generation, completed_at, { "closeout_verification" => {
        "outcome" => "failed", "technical_evidence" => { "cleanup" => { "completed" => true } }
      } })
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "charges a timed-out verification to the failed-check allowance" do
    mapping = reviewed_mapping({ "max_attempts" => 1, "max_renewals" => 1 })
    timed_out = failed_run(0, 61.seconds.ago).with(status: "timeout")

    state = described_class.for(mapping:, run: timed_out, history: [ timed_out ], current_result: false)

    expect(state.failure_attempts).to eq(1)
    expect(state.reason).to eq("failure_retry_exhausted")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "refuses renewal when cleanup completion is unrecorded" do
    mapping = reviewed_mapping({ "max_attempts" => 1, "max_renewals" => 1 })
    run = passed_run(0, 61.seconds.ago).with(verification_result: { "closeout_verification" => { "outcome" => "observed" } })

    state = described_class.for(mapping:, run:, history: [ run ], current_result: false)

    expect(state.reason).to eq("cleanup_required")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "rejects separate allowances exceeding the persisted generation ceiling" do
    expect(described_class.valid?("max_attempts" => 3, "max_renewals" => 3)).to be(false)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "retains the persisted generation ceiling when earlier history is unavailable" do
    mapping = reviewed_mapping({ "max_attempts" => 1, "max_renewals" => 2 })
    run = passed_run(2, 61.seconds.ago)

    state = described_class.for(mapping:, run:, history: [ run ], current_result: false)

    expect(state.reason).to eq("retry_exhausted")
    expect(state.generation).to be_nil
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "uses the reviewed renewal allowance independently from successful evidence" do
    mapping = reviewed_mapping({ "max_attempts" => 1, "max_renewals" => 2, "renewal_backoff_seconds" => 60 })
    first = passed_run(0, 61.seconds.ago)
    second = passed_run(1, 61.seconds.ago)
    third = passed_run(2, 61.seconds.ago)

    expect(described_class.for(mapping:, run: first, history: [ first ], current_result: false).generation).to eq(1)
    expect(described_class.for(mapping:, run: second, history: [ first, second ], current_result: false).generation).to eq(2)
    expect(described_class.for(mapping:, run: third, history: [ first, second, third ], current_result: false).reason).to eq("renewal_exhausted")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "charges a failed renewal to the failed-check allowance" do
    mapping = reviewed_mapping({ "max_attempts" => 1, "max_renewals" => 2, "renewal_backoff_seconds" => 60 })
    first = passed_run(0, 61.seconds.ago)
    failed_renewal = failed_run(1, 61.seconds.ago)

    state = described_class.for(mapping:, run: failed_renewal, history: [ first, failed_renewal ], current_result: false)

    expect(state.reason).to eq("failure_retry_exhausted")
    expect(state.renewals).to eq(0)
    expect(state.failure_attempts).to eq(1)
  end
end
