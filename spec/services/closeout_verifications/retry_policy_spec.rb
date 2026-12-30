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

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "uses the reviewed default allowance for a new repeatable check" do
    mapping = reviewed_mapping(described_class.default_policy)
    first = failed_run(0, 61.seconds.ago)
    first.verification_result.fetch("closeout_verification")["outcome"] = "setup_failed"
    second = failed_run(1, 61.seconds.ago)
    second.verification_result.fetch("closeout_verification")["outcome"] = "setup_failed"

    first_state = described_class.for(mapping:, run: first, history: [ first ], current_result: false)
    second_state = described_class.for(mapping:, run: second, history: [ first, second ], current_result: false)

    expect(first_state.generation).to eq(1)
    expect(first_state.failure_attempts).to eq(1)
    expect(second_state.reason).to eq("failure_retry_exhausted")
    expect(second_state.failure_attempts).to eq(2)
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

  # @spec STAGED-CLOSEOUT-ADOPTION-014 STAGED-CLOSEOUT-ADOPTION-020
  it "evaluates supplied expired evidence without projecting the issue again" do
    mapping = reviewed_mapping({ "max_attempts" => 1, "max_renewals" => 1 })
    run = passed_run(0, 61.seconds.ago)
    evidence_record = { "current" => false, "evidence_truncated" => false, "receipt_integrity_recorded" => true,
                        "stale_reasons" => [ "verification_expired" ] }

    state = nil
    expect(count_queries do
      state = described_class.for(mapping:, run:, history: [ run ], current_result: evidence_record)
    end).to eq(0)
    expect(state.generation).to eq(1)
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

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  context "with explicitly reviewed failure recovery" do
    def failure_observation(outcome, generation: 0)
      run = failed_run(generation, 61.seconds.ago).with(status: "failed")
      result = run.verification_result.deep_dup
      result.fetch("closeout_verification")["outcome"] = outcome
      run.with(verification_result: result)
    end

    it "stops an unclassified native command failure despite remaining allowance" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "max_renewals" => 0 })
      run = failure_observation("failed")

      state = described_class.for(mapping:, run:, history: [ run ], current_result: false)

      expect(state.reason).to eq("failure_diagnosis_required")
      expect(state.generation).to be_nil
    end

    it "does not retry an unreviewed setup failure" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "max_renewals" => 0 })
      run = failure_observation("setup_failed")

      expect(described_class.for(mapping:, run:, history: [ run ], current_result: false).reason)
        .to eq("failure_diagnosis_required")
    end

    it "admits a reviewed transient setup failure within its failure allowance" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "max_renewals" => 0,
                                   "retryable_outcomes" => [ "setup_failed" ] })
      run = failure_observation("setup_failed")

      state = described_class.for(mapping:, run:, history: [ run ], current_result: false)

      expect(state.generation).to eq(1)
      expect(state.failure_attempts).to eq(1)
    end

    it "rejects a native command failure as a blanket retryable outcome" do
      expect(described_class.valid?("max_attempts" => 2, "max_renewals" => 0,
        "retryable_outcomes" => [ "failed" ])).to be(false)
    end

    it "rejects an unstructured retryable outcome declaration" do
      expect(described_class.valid?("max_attempts" => 2, "max_renewals" => 0,
        "retryable_outcomes" => "setup_failed")).to be(false)
    end

    it "honors an explicitly empty recovery declaration without a renewal limit" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "retryable_outcomes" => [] })
      run = failure_observation("failed")

      expect(described_class.for(mapping:, run:, history: [ run ], current_result: false).reason)
        .to eq("failure_diagnosis_required")
    end

    it "preserves a legacy total-attempt policy" do
      mapping = reviewed_mapping({ "max_attempts" => 2 })
      run = failure_observation("failed")

      expect(described_class.for(mapping:, run:, current_result: false).generation).to eq(1)
    end

    it "retains recorded setup repair before a reviewed retry" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "max_renewals" => 0,
                                   "retryable_outcomes" => [ "setup_failed" ] })
      run = failure_observation("setup_failed")
      result = run.verification_result.deep_dup
      result.fetch("closeout_verification").fetch("technical_evidence")["setup_action"] = { "kind" => "prepare_dependencies" }
      run = run.with(verification_result: result)

      expect(described_class.for(mapping:, run:, history: [ run ], current_result: false).reason)
        .to eq("failure_repair_required")
    end

    it "does not interpret version-bound recovery as legacy combined attempts" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "evidence_validity" => "version_bound" })
      run = failure_observation("failed")

      expect(described_class.for(mapping:, run:, history: [ run ], current_result: false).reason)
        .to eq("failure_diagnosis_required")
    end

    it "validates recovery backoff even without a renewal limit" do
      expect(described_class.valid?("max_attempts" => 2,
        "retryable_outcomes" => [ "setup_failed" ], "renewal_backoff_seconds" => 0)).to be(false)
    end

    it "retains the reviewed failure ceiling for classified setup failures" do
      mapping = reviewed_mapping({ "max_attempts" => 2, "max_renewals" => 0,
                                   "retryable_outcomes" => [ "setup_failed" ] })
      first = failure_observation("setup_failed")
      second = failure_observation("setup_failed", generation: 1)

      expect(described_class.for(mapping:, run: second, history: [ first, second ], current_result: false).reason)
        .to eq("failure_retry_exhausted")
    end
  end
end
