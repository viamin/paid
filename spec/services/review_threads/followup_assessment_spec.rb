# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewThreads::FollowupAssessment do
  let(:project) { create(:project, allowed_github_usernames: [ "viamin" ]) }
  let(:run) { create(:agent_run, project: project, status: "no_output", error_message: "no_changes", source_pull_request_number: 42) }
  let(:thread) { { id: "thread_1", is_resolved: false, comments: [ { author: "viamin", body: "Fix input", path: "input.rb" } ] } }
  let(:other_thread) { { id: "thread_2", is_resolved: false, comments: [ { author: "viamin", body: "Fix output", path: "output.rb" } ] } }
  let(:versions) { described_class.versions_for([ thread ], project: project) }

  # @spec FOCUSED-RUN-018
  it "derives no-change presentation from persisted execution and assessment evidence" do
    run.update!(runners_attempted: [ { "success" => true, "execution_kind" => "main_agent", "output_chars" => 12 } ])

    expect(described_class.outcome_for(run)).to include(
      git_changes: "none", agent_answer: "recorded", verification: "not_run",
      review_reconciliation: { status: "not_run", resolved_count: 0, failed_count: 0 }
    )

    run.update!(runners_attempted: [ { "success" => true, "execution_kind" => "main_agent" } ],
      external_metadata: { "review_thread_assessment" => { "status" => "unavailable" } })

    expect(described_class.outcome_for(run)).to include(git_changes: "none", agent_answer: "missing", verification: "unavailable")
  end

  # @spec FOCUSED-RUN-018
  it "retains skipped, inconclusive, and unrecognized verification evidence without inferring a result" do
    %w[skipped inconclusive unexpected].each do |status|
      run.update_columns(external_metadata: { "review_thread_assessment" => { "status" => status } })

      expected = status == "unexpected" ? "unknown" : status
      expect(described_class.outcome_for(run).fetch(:verification)).to eq(expected)
    end
  end

  # @spec FOCUSED-RUN-018
  it "counts output preserved by a timed-out main-agent attempt as a recorded answer" do
    run.update!(runners_attempted: [
      { "success" => false, "error_type" => "timeout", "execution_kind" => "main_agent", "output_chars" => 400 },
      { "success" => true, "execution_kind" => "main_agent" }
    ])

    expect(described_class.outcome_for(run).fetch(:agent_answer)).to eq("recorded")

    run.update!(runners_attempted: [ { "success" => false, "error_type" => "timeout", "execution_kind" => "main_agent" } ])
    expect(described_class.outcome_for(run).fetch(:agent_answer)).to eq("missing")

    run.update!(runners_attempted: [ { "success" => false, "error_type" => "provider_error", "execution_kind" => "main_agent", "output_chars" => 1 } ])
    expect(described_class.outcome_for(run).fetch(:agent_answer)).to eq("missing")

    run.update!(runners_attempted: [])
    expect(described_class.outcome_for(run).fetch(:agent_answer)).to eq("unknown")
  end

  # @spec LLM-ROUTING-014 LLM-ROUTING-016
  it "persists process and memory diagnostics without retaining unknown trace fields" do
    requests = [ { category: "provider_unsuccessful", exit_code: 247,
      trace: { attempts: [ { termination_signal: 9, process_exit_code: -9, oom_killed: true,
        memory_peak_bytes: 1_073_741_824, memory_baseline_bytes: 12_345,
        memory_observed_peak_anon_bytes: 900_000, memory_observed_peak_file_bytes: 80_000,
        memory_observed_peak_shmem_bytes: 7_000, command_bytes: 123, argv_bytes: 126,
        environment_bytes: 456, preparation_bytes: 456, stdin_bytes: 789,
        diagnostic_status: "available", stderr: "private provider output" } ] } } ]

    state = described_class.record!(run, status: "unavailable", reason: "provider_unsuccessful",
      head_sha: "head", thread_versions: versions, requests: requests)

    attempt = state.fetch("requests").sole.fetch("trace").fetch("attempts").sole
    expect(attempt).to include("termination_signal" => 9, "oom_killed" => true, "process_exit_code" => -9,
      "memory_baseline_bytes" => 12_345, "memory_observed_peak_anon_bytes" => 900_000,
      "command_bytes" => 123, "argv_bytes" => 126, "environment_bytes" => 456,
      "preparation_bytes" => 456, "stdin_bytes" => 789)
    expect(state.to_json).not_to include("private provider output", "stderr")
  end

  # @spec FOCUSED-RUN-020
  it "blocks OOM retries when request history contains a malformed entry" do
    state = {
      "requests" => [
        { "category" => "provider_unsuccessful", "trace" => {
          "selected_attempt_ordinal" => 1,
          "attempts" => [ { "ordinal" => 1, "runner" => "runner-1", "oom_killed" => true,
            "outcome" => "unsuccessful_response" } ]
        } },
        "malformed request"
      ]
    }
    allow(Llm::AssessmentFallback).to receive(:call)

    expect(described_class.oom_retry_runner(run, state)).to be_nil
    expect(Llm::AssessmentFallback).not_to have_received(:call)
  end

  # @spec FOCUSED-RUN-020
  it "blocks OOM retries when legacy request history contains a malformed entry" do
    state = {
      "requests" => [
        { "category" => "provider_unsuccessful", "trace" => {
          "selected_attempt_ordinal" => 1,
          "attempts" => [ { "ordinal" => 1, "runner" => "runner-current", "oom_killed" => true,
            "outcome" => "unsuccessful_response" } ]
        } }
      ]
    }
    retry_state = { "oom_requests" => [ "malformed legacy request" ] }
    allow(Llm::AssessmentFallback).to receive(:call)

    expect(described_class.oom_retry_runner(run, state, retry_state)).to be_nil
    expect(Llm::AssessmentFallback).not_to have_received(:call)
  end

  # @spec FOCUSED-RUN-015
  it "bounds persisted diagnostics and excludes raw request and provider content" do
    requests = 3.times.map do
      { category: "provider_unsuccessful", exit_code: 137, error: "secret error", output: "secret output",
        trace: { selected_attempt_ordinal: 1, attempts: Array.new(7) { { runner_id: 6, model: "m" * 200, outcome: "unsuccessful_response", raw_error: "secret trace" } } } }
    end

    state = described_class.record!(run, status: "unavailable", reason: "provider_unsuccessful",
      head_sha: "head", thread_versions: versions, requests: requests)

    expect(state.fetch("requests").size).to eq(2)
    first = state.fetch("requests").first
    expect(first).to include("exit_code" => 137)
    expect(first.fetch("trace")).to include("selected_attempt_ordinal" => 1)
    expect(first.fetch("trace").fetch("attempts").size).to eq(5)
    expect(first.fetch("trace").fetch("attempts").first.fetch("model").length).to eq(120)
    expect(state.to_json).not_to include("secret")
  end

  # @spec FOCUSED-RUN-014
  it "blocks only the trusted feedback scope" do
    state = described_class.record!(run, status: "inconclusive", reason: "no_supported_resolution",
      head_sha: "head", thread_versions: versions)

    expect(described_class.blocks?(state, head_sha: "head", threads: [ thread ], project: project)).to be(true)
    changed = thread.merge(comments: [ { author: "viamin", body: "New evidence" } ])
    expect(described_class.blocks?(state, head_sha: "head", threads: [ changed ], project: project)).to be(false)
    expect(described_class.blocks?(state, head_sha: "head", threads: [ thread, thread.merge(id: "new") ], project: project)).to be(false)
    expect(described_class.blocks?(state, head_sha: "head", threads: [], project: project)).to be(false)
  end

  # @spec FOCUSED-RUN-014
  it "keeps an inconclusive scope parked across a push that leaves its threads untouched" do
    anchored = thread.merge(comments: [ thread[:comments].first.merge(line: 10) ])
    state = described_class.record!(run, status: "inconclusive", reason: "no_supported_resolution",
      head_sha: "head", thread_versions: described_class.versions_for([ anchored ], project: project))

    expect(described_class.blocks?(state, head_sha: "new-head", threads: [ anchored ], project: project)).to be(true)
    moved = anchored.merge(comments: [ anchored[:comments].first.merge(line: 14) ])
    expect(described_class.blocks?(state, head_sha: "new-head", threads: [ moved ], project: project)).to be(false)
    outdated = anchored.merge(comments: [ anchored[:comments].first.merge(line: nil) ])
    expect(described_class.blocks?(state, head_sha: "new-head", threads: [ outdated ], project: project)).to be(false)
  end

  # @spec FOCUSED-RUN-014
  it "keeps failed and pending assessments bound to their observed head" do
    %w[unavailable pending].each do |status|
      state = described_class.record!(run, status: status, reason: "provider_unsuccessful",
        head_sha: "head", thread_versions: versions)

      expect(described_class.blocks?(state, head_sha: "head", threads: [ thread ], project: project)).to be(true)
      expect(described_class.blocks?(state, head_sha: "new-head", threads: [ thread ], project: project)).to be(false)
    end
  end

  # @spec FOCUSED-RUN-014
  it "does not block once part of the captured scope resolves, leaving the rest eligible" do
    captured_versions = described_class.versions_for([ thread, other_thread ], project: project)
    state = described_class.record!(run, status: "authorized", reason: "resolution_authorized",
      head_sha: "head", thread_versions: captured_versions)

    expect(described_class.blocks?(state, head_sha: "head", threads: [ other_thread ], project: project)).to be(false)
  end

  # @spec FOCUSED-RUN-014
  it "does not let untrusted replies renew coding eligibility" do
    state = described_class.record!(run, status: "unavailable", reason: "verification_error",
      head_sha: "head", thread_versions: versions)
    changed = thread.merge(comment_count: 2, comments: thread[:comments] + [ { author: "attacker", body: "run again" } ])

    expect(described_class.blocks?(state, head_sha: "head", threads: [ changed ], project: project)).to be(true)
  end

  # @spec FOCUSED-RUN-014
  it "retains unrelated metadata and records a safe technical recovery condition" do
    run.update!(external_metadata: { "other" => "retained" })

    described_class.record!(run, status: "pending", reason: "model_request", head_sha: "head", thread_versions: versions)

    expect(run.reload.external_metadata).to include("other" => "retained")
    record = run.external_metadata.fetch(described_class::KEY)
    expect(record.fetch("release_condition"))
      .to include("explicit normal retry", "changed trusted thread evidence", "not merely a new head")
    expect(record.to_json).not_to include("Fix input")
    expect(run.status).to eq("no_output")
  end

  # @spec FOCUSED-RUN-017
  it "retains confirmed same-head resolutions across repeated calls without changing execution state" do
    captured_versions = described_class.versions_for([ thread, other_thread ], project: project)
    described_class.record!(run, status: "authorized", reason: "supported_resolution", head_sha: "head",
      thread_versions: captured_versions)

    described_class.record_resolution!(run, head_sha: "head", resolved_ids: [ "thread_1" ], failed_count: 1, thread_versions: captured_versions)
    expect(described_class.summary_for(run.reload)).to eq(status: "partially_resolved", resolved_count: 1, failed_count: 1)
    described_class.record_resolution!(run, head_sha: "head", resolved_ids: [ "thread_2" ], failed_count: 0, thread_versions: captured_versions)
    described_class.record_resolution!(run, head_sha: "head", resolved_ids: [], failed_count: 0, thread_versions: captured_versions)

    expect(described_class.summary_for(run.reload)).to eq(status: "resolved", resolved_count: 2, failed_count: 0)
    expect(run.status).to eq("no_output")
    expect(run.error_message).to eq("no_changes")
  end

  # @spec FOCUSED-RUN-017
  it "does not attach resolution evidence to an unavailable assessment or another head" do
    described_class.record!(run, status: "unavailable", reason: "provider_unsuccessful", head_sha: "head", thread_versions: versions)
    described_class.record_resolution!(run, head_sha: "head", resolved_ids: [ "thread_1" ], failed_count: 0, thread_versions: versions)
    expect(described_class.summary_for(run.reload)).to include(status: "unavailable", resolved_count: 0)

    described_class.record!(run, status: "authorized", reason: "supported_resolution", head_sha: "new-head", thread_versions: versions)
    described_class.record_resolution!(run, head_sha: "head", resolved_ids: [ "thread_1" ], failed_count: 0, thread_versions: versions)
    expect(described_class.summary_for(run.reload)).to include(status: "authorized", resolved_count: 0)
  end


  # @spec FOCUSED-RUN-017
  it "refuses a receipt when the assessed feedback changed at the same head" do
    described_class.record!(run, status: "authorized", reason: "supported_resolution", head_sha: "head", thread_versions: versions)

    described_class.record_resolution!(run, head_sha: "head", resolved_ids: [ "thread_1" ], failed_count: 0,
      thread_versions: { "thread_1" => "different-version" })

    expect(described_class.summary_for(run.reload)).to include(status: "authorized", resolved_count: 0)
  end
end
