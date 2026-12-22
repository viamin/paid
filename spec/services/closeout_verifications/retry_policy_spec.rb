# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::RetryPolicy do
  def passed_run(generation, completed_at)
    Data.define(:status, :closeout_verification_generation, :completed_at, :verification_result)
      .new("completed", generation, completed_at, { "closeout_verification" => { "outcome" => "observed" } })
  end

  def failed_run(generation, completed_at)
    Data.define(:status, :closeout_verification_generation, :completed_at, :verification_result)
      .new("completed", generation, completed_at, { "closeout_verification" => { "outcome" => "failed" } })
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "uses the reviewed renewal allowance independently from successful evidence" do
    mapping = Data.define(:retry_policy).new({ "max_attempts" => 1, "max_renewals" => 2, "renewal_backoff_seconds" => 60 })
    first = passed_run(0, 61.seconds.ago)
    second = passed_run(1, 61.seconds.ago)
    third = passed_run(2, 61.seconds.ago)

    stale_reasons = [ "verification_expired" ]
    expect(described_class.for(mapping:, run: first, history: [ first ], current_result: false, stale_reasons:).generation).to eq(1)
    expect(described_class.for(mapping:, run: second, history: [ first, second ], current_result: false, stale_reasons:).generation).to eq(2)
    expect(described_class.for(mapping:, run: third, history: [ first, second, third ], current_result: false, stale_reasons:).reason).to eq("renewal_exhausted")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "charges a failed renewal to the failed-check allowance" do
    mapping = Data.define(:retry_policy).new({ "max_attempts" => 1, "max_renewals" => 2, "renewal_backoff_seconds" => 60 })
    first = passed_run(0, 61.seconds.ago)
    failed_renewal = failed_run(1, 61.seconds.ago)

    state = described_class.for(mapping:, run: failed_renewal, history: [ first, failed_renewal ], current_result: false)

    expect(state.reason).to eq("failure_retry_exhausted")
    expect(state.renewals).to eq(0)
    expect(state.failure_attempts).to eq(1)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "does not renew successful evidence whose receipt integrity changed" do
    mapping = Data.define(:retry_policy).new({ "max_attempts" => 1, "max_renewals" => 1 })
    run = passed_run(0, 2.minutes.ago)

    state = described_class.for(mapping:, run:, history: [ run ], current_result: false,
      stale_reasons: [ "receipt_integrity_changed" ])

    expect(state.generation).to be_nil
    expect(state.reason).to eq("receipt_integrity_changed")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "rejects a blank failed-check allowance" do
    expect(described_class.valid?({ "max_attempts" => "", "max_renewals" => 1 })).to be(false)
    expect(described_class.valid?({ "max_attempts" => nil, "max_renewals" => 1 })).to be(false)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "requires full history for separate-budget evaluation" do
    mapping = Data.define(:retry_policy).new({ "max_attempts" => 2, "max_renewals" => 1 })

    expect(described_class.for(mapping:, run: passed_run(1, 2.minutes.ago)).reason)
      .to eq("retry_history_required")
  end
end
