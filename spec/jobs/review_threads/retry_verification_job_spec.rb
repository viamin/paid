# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe ReviewThreads::RetryVerificationJob do # @spec FOCUSED-RUN-020
  include ActiveSupport::Testing::TimeHelpers

  let(:project) { create(:project, auto_scan_prs: true, allowed_github_usernames: [ "viamin" ]) }
  let(:pr) do
    create(:issue, :pull_request, project:, github_number: 42, github_creator_login: "viamin",
      github_state: "open", labels: [ "paid-automation" ], pr_review_phase: "restarted")
  end
  let(:thread) { { id: "thread", is_resolved: false, comments: [ { author: "viamin", body: "Check input" } ] } }
  let(:versions) { ReviewThreads::FollowupAssessment.versions_for([ thread ], project:) }
  let(:state) do
    { "status" => "unavailable", "reason" => "github_unavailable", "head_sha" => "head",
      "thread_versions" => versions, "recorded_at" => 2.minutes.ago.iso8601 }
  end
  let!(:run) do
    create(:agent_run, project:, issue: pr, goal: "create_pr", source_pull_request_number: 42,
      status: "no_output", error_message: "no_changes", focus: "review_feedback",
      external_metadata: { "review_thread_assessment" => state, "pre_run_head_sha" => "head" })
  end
  let(:client) { instance_double(GithubClient) }
  let(:temporal_client) { instance_double(Temporalio::Client) }

  before do
    allow(Paid).to receive(:temporal_client).and_return(temporal_client)
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive_messages(pull_request_ref_oids: { head: "head", base: "base" }, review_threads: [ thread ],
      detailed_compare_files: [ { filename: "app/input.rb", patch: "+validate(input)" } ])
    allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: true,
      output: { authorized: true, head_sha: "head", resolutions: [] }.to_json, exit_code: 0, metadata: {}))
  end

  # @spec FOCUSED-RUN-020 FOCUSED-RUN-021
  shared_examples "an admitted verification retry" do
    [ "unavailable", "pending" ].each do |status|
      it "recovers an overdue #{status} assessment on the original run" do
        assessment = state.merge("status" => status, "recorded_at" => 1.hour.ago.iso8601)
        assessment["reason"] = "awaiting_assessment" if status == "pending"
        run.update!(external_metadata: run.external_metadata.merge("review_thread_assessment" => assessment))

        expect { 2.times { described_class.perform_now(run.id) } }.not_to change(AgentRun, :count)

        expect(Llm::Request).to have_received(:call).once
        expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(1)
      end
    end
  end

  context "with only a trusted feature activation label" do
    before do
      project.update!(auto_scan_prs: false)
      label = project.feature_activation_label_for("auto_scan_prs")
      pr.update!(labels: [ label ])
      stub_label_event(pr, label)
    end

    it_behaves_like "an admitted verification retry"
  end

  context "with an external author and a trusted automation label" do
    before do
      pr.update!(github_creator_login: "contributor")
      stub_label_event(pr, project.automation_label_name)
    end

    it_behaves_like "an admitted verification retry"

    it "rechecks authorization without the run row lock held" do # @spec FOCUSED-RUN-020
      depths = []
      allow(client).to receive(:issue_events).with(project.full_name, pr.github_number) do
        depths << ActiveRecord::Base.connection.open_transactions
        [ OpenStruct.new(event: "labeled", label: OpenStruct.new(name: project.automation_label_name),
          actor: OpenStruct.new(login: "viamin"), created_at: 1.hour.ago) ]
      end
      outside_job = ActiveRecord::Base.connection.open_transactions

      described_class.perform_now(run.id)

      expect(depths).not_to be_empty
      expect(depths).to all(eq(outside_job))
      expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(1)
    end
  end

  context "with an external author and a trusted feature label" do
    before do
      project.update!(auto_scan_prs: false)
      label = project.feature_activation_label_for("auto_scan_prs")
      pr.update!(github_creator_login: "contributor", labels: [ label ])
      stub_label_event(pr, label)
    end

    it_behaves_like "an admitted verification retry"
  end

  context "with a trusted catchall parent" do
    before do
      project.update!(auto_scan_prs: false)
      label = project.feature_activation_label_for("paid_in_full")
      parent = create(:issue, project:, labels: [ label ])
      pr.update!(parent_issue: parent, github_creator_login: "contributor", labels: [])
      stub_label_event(parent, label)
    end

    it_behaves_like "an admitted verification retry"
  end

  context "with a locally activated parent in ignored label mode" do
    before do
      project.update!(label_integration_mode: "ignored")
      parent = create(:issue, project:, paid_activation_state: "activated")
      pr.update!(parent_issue: parent, github_creator_login: "contributor", labels: [])
    end

    it_behaves_like "an admitted verification retry"
  end

  it "rejects an external author's label without trusted application" do # @spec FOCUSED-RUN-020
    pr.update!(github_creator_login: "contributor")
    stub_label_event(pr, project.automation_label_name, actor: "contributor")
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "rejects an untrusted feature label even on a trusted author's PR" do # @spec FOCUSED-RUN-020
    project.update!(auto_scan_prs: false)
    label = project.feature_activation_label_for("auto_scan_prs")
    pr.update!(labels: [ label ])
    stub_label_event(pr, label, actor: "contributor")
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "honors local deactivation even when the parent is activated" do # @spec FOCUSED-RUN-020
    project.update!(label_integration_mode: "ignored")
    parent = create(:issue, project:, paid_activation_state: "activated")
    pr.update!(parent_issue: parent, paid_activation_state: "deactivated")
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "keeps phase authorization mandatory for trusted feature activation" do # @spec FOCUSED-RUN-020
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(auto_scan_prs: false, automation_phase_settings: {
      "phases" => { "coding" => false }, "release" => false, "deployment" => false
    })
    label = project.feature_activation_label_for("auto_scan_prs")
    pr.update!(labels: [ label ])
    stub_label_event(pr, label)
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "surfaces a denied budget without spending verification attempts" do # @spec FOCUSED-RUN-021
    allow(CostBudgets::Check).to receive(:call).and_return({ allowed: false })
    described_class.perform_now(run.id)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
    expect(Notification.active.blocking.find_by!(subject: run, source: AgentRuns::AdmissionInbox::SOURCE).description).to include("budget")
  end

  it "does not claim a changed scope after checking the pending owner" do # @spec FOCUSED-RUN-021
    pending = state.merge("status" => "pending", "reason" => "model_request", "recorded_at" => 1.hour.ago.iso8601)
    run.update!(temporal_workflow_id: "owner", external_metadata: run.external_metadata.merge("review_thread_assessment" => pending))
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(temporal_client).to receive(:workflow_handle).and_return(handle)
    allow(handle).to receive(:describe) do
      run.update!(external_metadata: run.external_metadata.merge("review_thread_assessment" => pending.merge("head_sha" => "other")))
      instance_double(Temporalio::Client::WorkflowExecution::Description, status: Temporalio::Client::WorkflowExecutionStatus::FAILED)
    end
    described_class.perform_now(run.id)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "recovers an expired pending assessment once without starting coding" do # @spec FOCUSED-RUN-021
    pending = state.merge("status" => "pending", "reason" => "awaiting_assessment")
    run.update!(external_metadata: run.external_metadata.merge("review_thread_assessment" => pending))
    expect(described_class.due?(run)).to be false
    travel 15.minutes do
      expect { 2.times { described_class.perform_now(run.id) } }.not_to change(AgentRun, :count)
    end
    expect(Llm::Request).to have_received(:call).once
    expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(1)
  end

  it "leaves a pending assessment with its running workflow owner" do # @spec FOCUSED-RUN-021
    pending = state.merge("status" => "pending", "reason" => "model_request", "recorded_at" => 1.hour.ago.iso8601)
    run.update!(temporal_workflow_id: "owner", external_metadata: run.external_metadata.merge("review_thread_assessment" => pending))
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(temporal_client).to receive(:workflow_handle).with("owner").and_return(handle)
    allow(handle).to receive(:describe).and_return(Struct.new(:status).new(Temporalio::Client::WorkflowExecutionStatus::RUNNING))
    described_class.perform_now(run.id)
    expect(handle).to have_received(:describe)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "reassesses the original scope without creating a coding run or changing rounds" do
    expect { described_class.perform_now(run.id) }.not_to change(AgentRun, :count)
    expect(run.reload.status).to eq("no_output")
    expect(ReviewThreads::FollowupAssessment.recovery_evidence(run)).to include("source_run_id" => run.id)
    expect(pr.reload.draft_review_count).to eq(0)
  end

  # @spec FOCUSED-RUN-020
  context "when the independent verifier ran out of memory" do
    let(:requests) do
      [
        { "category" => "success", "trace" => { "attempts" => [ { "runner" => "runner:6", "outcome" => "success" } ] } },
        { "category" => "provider_unsuccessful", "exit_code" => 247, "trace" => {
          "selected_attempt_ordinal" => 1, "attempts" => [
            { "ordinal" => 1, "runner" => "runner:7", "outcome" => "unsuccessful_response", "oom_killed" => true }
          ]
        } }
      ]
    end
    let(:state) { super().merge("reason" => "provider_unsuccessful", "requests" => requests) }
    let(:fallback) { { fallback_runner_identifiers: %w[runner:7 runner:8 runner:9], per_runner_timeout: 60 } }

    before do
      allow(Llm::AssessmentFallback).to receive(:call).and_return(fallback)
      allow(client).to receive(:resolve_review_threads_batch).and_return(resolved: [ "thread" ], failed: [])
    end

    it "schedules one verification on the first unused runner and retains the original trace" do
      allow(described_class).to receive(:perform_later)
      described_class.reconcile!(run)
      expect(described_class).to have_received(:perform_later).with(run.id)
      expect { 2.times { described_class.perform_now(run.id) } }.not_to change(AgentRun, :count)
      expect(Llm::Request).to have_received(:call).with(prompt: anything, agent_run: run, runner: "runner:8", timeout: anything).once
      expect(run.reload.external_metadata.fetch(described_class::RETRY_KEY)).to include(
        "attempts" => 1, "oom_runner" => "runner:8", "oom_requests" => requests
      )
      expect(pr.reload.draft_review_count).to eq(0)
    end

    it "uses the remaining retry allowance after successive OOMs" do # @spec FOCUSED-RUN-020
      failed = AgentHarness::Response.new(output: "", error: "", exit_code: 247, duration: 1, provider: :glm)
      successful = instance_double(AgentHarness::Response, success?: true,
        output: { authorized: true, head_sha: "head", resolutions: [ { thread_id: "thread", disposition: "already_fixed", rationale: "The input is validated." } ] }.to_json, exit_code: 0, metadata: {})
      allow(Llm::Request).to receive(:call).and_return(failed, successful)
      allow(Llm::Request).to receive(:attempt_trace_for).with(failed).and_return(
        selected_attempt_ordinal: 1, attempts: [ { ordinal: 1, runner: "runner:8", oom_killed: true, outcome: "unsuccessful_response" } ]
      )
      allow(Llm::Request).to receive(:attempt_trace_for).with(successful).and_return(
        selected_attempt_ordinal: 1, attempts: [ { ordinal: 1, runner: "runner:9", outcome: "success" } ]
      )

      described_class.perform_now(run.id)
      travel 5.minutes do
        expect(described_class).to receive(:perform_later).with(run.id)
        described_class.reconcile!(run.reload)
        described_class.perform_now(run.id)
      end

      expect(Llm::Request).to have_received(:call).with(prompt: anything, agent_run: run, runner: "runner:8", timeout: anything).once
      expect(Llm::Request).to have_received(:call).with(prompt: anything, agent_run: run, runner: "runner:9", timeout: anything).once
      expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(2)
      expect(run.reload.external_metadata.fetch("review_thread_assessment")["status"]).to eq("authorized")
    end

    it "continues an older claimed OOM record with the next unused runner" do # @spec FOCUSED-RUN-020
      run.update!(external_metadata: run.external_metadata.merge(
        described_class::RETRY_KEY => { "attempts" => 1, "oom_runner" => "runner:8", "oom_requests" => requests }
      ))

      expect(described_class.retry_plan(run).fetch(:runner)).to eq("runner:9")
    end

    it "preserves OOM history when a claimed fallback advances through a generic retry" do # @spec FOCUSED-RUN-020
      oom_state = {
        "attempts" => 1, "attempted_at" => 1.hour.ago.iso8601, "oom_runner" => "runner:8",
        "oom_runners" => [ "runner:7", "runner:8" ], "oom_requests" => requests,
        "oom_claim_requests" => requests
      }
      generic_requests = [ { "category" => "success", "trace" => {
        "attempts" => [ { "ordinal" => 1, "runner" => "runner:8", "outcome" => "success" } ]
      } } ]
      generic_state = state.merge("reason" => "github_unavailable", "recorded_at" => 1.hour.ago.iso8601,
        "requests" => generic_requests)
      run.update!(external_metadata: run.external_metadata.merge(
        "review_thread_assessment" => generic_state, described_class::RETRY_KEY => oom_state
      ))

      described_class.perform_now(run.id)

      retry_state = run.reload.external_metadata.fetch(described_class::RETRY_KEY)
      expect(retry_state).to include(oom_state.except("attempts", "attempted_at", "oom_runners", "oom_requests"))
      expect(retry_state["attempts"]).to eq(2)
      expect(retry_state["oom_requests"]).to include(*generic_requests)
      expect(retry_state["oom_runners"]).to include("runner:6", "runner:7", "runner:8")
    end

    it "stops after the shared retry allowance is exhausted" do # @spec FOCUSED-RUN-021
      run.update!(external_metadata: run.external_metadata.merge(
        described_class::RETRY_KEY => {
          "attempts" => 3, "attempted_at" => 1.hour.ago.iso8601, "oom_runner" => "runner:8", "oom_requests" => requests
        }
      ))

      expect(described_class.retry_plan(run)).to be_nil
      described_class.reconcile!(run)
      expect(Notification.active.blocking.find_by!(subject: run).description).to include("Retry")
    end

    it "uses the remaining adjustment before stopping without reusing a runner" do
      failed = AgentHarness::Response.new(output: "", error: "", exit_code: 247, duration: 1, provider: :codex)
      allow(Llm::Request).to receive(:call).and_return(failed)
      allow(Llm::Request).to receive(:attempt_trace_for).with(failed).and_return(
        selected_attempt_ordinal: 1, attempts: [ { ordinal: 1, runner: "runner:8", oom_killed: true, outcome: "unsuccessful_response" } ]
      )
      described_class.perform_now(run.id)
      travel 1.hour do
        described_class.perform_now(run.id)
        described_class.reconcile!(run.reload)
      end
      expect(Llm::Request).to have_received(:call).twice
      expect(Llm::Request).to have_received(:call).with(prompt: anything, agent_run: run, runner: "runner:9", timeout: anything).once
    end

    it "respects the shared backoff and stops after a lost worker" do
      run.update!(external_metadata: run.external_metadata.merge(described_class::RETRY_KEY => { "attempts" => 1 }))
      expect(described_class.due?(run)).to be false
      travel 5.minutes do
        allow(Llm::Request).to receive(:call).and_raise(AgentHarness::CancelledError)
        expect { described_class.perform_now(run.id) }.to raise_error(AgentHarness::CancelledError)
      end
      travel 1.hour do
        described_class.perform_now(run.id)
        expect(described_class.retry_at(run.reload)).to be_nil
      end
      expect(Llm::Request).to have_received(:call).once
      expect(run.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(2)
    end

    it "does not spend an attempt when no unused runner is eligible" do
      allow(Llm::AssessmentFallback).to receive(:call).and_return(fallback_runner_identifiers: [ "runner:7" ])
      described_class.perform_now(run.id)
      described_class.reconcile!(run)
      expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
      expect(Notification.active.blocking.find_by!(subject: run).description).to include("Retry")
    end

    it "uses the owner's eligible fallback order and honors a selected-only run" do
      allow(Llm::AssessmentFallback).to receive(:call).and_call_original
      owner = project.effective_owner
      primary = owner.runners.find_or_create_by!(runner_key: "claude", auth_type: "subscription")
      alternate = create(:runner, user: owner, runner_key: "codex")
      create(:runner_credential, runner: alternate, account: project.account)
      owner.settings.update!(fallback_enabled: true, fallback_runners: [ alternate.routing_key ])
      run.update!(runner: primary, external_metadata: run.external_metadata.merge("runner_selection_mode" => "selected_only"))
      expect(described_class.retry_at(run)).to be_nil

      used_runner = primary.routing_key
      stable_requests = requests.map do |request|
        request.deep_dup.tap do |copy|
          copy.fetch("trace").fetch("attempts").each { |attempt| attempt["runner"] = used_runner }
        end
      end
      run.update!(external_metadata: run.external_metadata.except("runner_selection_mode").merge(
        "review_thread_assessment" => state.merge("requests" => stable_requests)
      ))
      described_class.perform_now(run.id)
      expect(Llm::Request).to have_received(:call).with(hash_including(runner: alternate.routing_key)).once
    end

    it "rejects a signal alone, a different selected attempt and an explicitly nonretryable failure" do
      failure = requests.last
      trace = failure.fetch("trace")
      [ failure.merge("trace" => trace.merge("attempts" => [ { "ordinal" => 1, "runner" => "runner:7", "termination_signal" => 9 } ])),
        failure.merge("trace" => trace.merge("selected_attempt_ordinal" => 2)),
        failure.merge("retryable" => false) ].each do |invalid|
        run.update!(external_metadata: run.external_metadata.merge(
          "review_thread_assessment" => state.merge("requests" => [ requests.first, invalid ])
        ))
        expect(described_class.retry_at(run)).to be_nil
      end
    end

    it "does not guess which runners are unused when the prior trace is missing" do
      run.update!(external_metadata: run.external_metadata.merge(
        "review_thread_assessment" => state.merge("requests" => [ { "category" => "success" }, requests.last ])
      ))
      expect(described_class.retry_at(run)).to be_nil
    end

    it "does not send review evidence if automation is withdrawn during collection" do
      allow(client).to receive(:detailed_compare_files) do
        pr.update!(auto_continue_paused: true)
        [ { filename: "app/input.rb", patch: "+validate(input)" } ]
      end
      described_class.perform_now(run.id)
      expect(Llm::Request).not_to have_received(:call)
      expect(run.reload.external_metadata.fetch("review_thread_assessment")).to eq(state)
    end

    it "waits for the grace period before reporting a worker lost during evidence collection" do
      allow(client).to receive(:detailed_compare_files).and_raise(AgentHarness::CancelledError)
      expect { described_class.perform_now(run.id) }.to raise_error(AgentHarness::CancelledError)
      described_class.reconcile!(run.reload)
      expect(Notification.active.blocking.exists?(subject: run)).to be false

      travel 16.minutes do
        described_class.perform_now(run.id)
        described_class.reconcile!(run.reload)
      end
      expect(client).to have_received(:detailed_compare_files).once
      expect(Notification.active.blocking.find_by!(subject: run).description).to include("Retry")
    end

    it "checks the fallback order once before locking the run and once before dispatch" do
      depths = []
      allow(Llm::AssessmentFallback).to receive(:call) do
        depths << ActiveRecord::Base.connection.open_transactions
        fallback
      end
      outside_job = ActiveRecord::Base.connection.open_transactions
      described_class.perform_now(run.id)
      expect(depths).to eq([ outside_job, outside_job ])
    end

    it "rechecks eligibility after the claim before sending review evidence" do
      allow(client).to receive(:detailed_compare_files) do
        allow(Llm::AssessmentFallback).to receive(:call).and_return({})
        [ { filename: "app/input.rb", patch: "+validate(input)" } ]
      end
      described_class.perform_now(run.id)
      expect(Llm::Request).not_to have_received(:call)
      expect(described_class.retry_at(run.reload)).to be_nil
    end
  end

  it "retries timed-out verification within the shared allowance" do
    run.update!(external_metadata: run.external_metadata.merge(
      "review_thread_assessment" => state.merge("reason" => "verification_timeout")
    ))
    described_class.perform_now(run.id)
    expect(Llm::Request).to have_received(:call).once
    expect(ReviewThreads::FollowupAssessment.recovery_evidence(run.reload)).to include("source_run_id" => run.id)
  end

  it "rechecks a diff budget failure once even when the compact format still cannot fit" do
    run.update!(external_metadata: run.external_metadata.merge(
      "review_thread_assessment" => state.merge("reason" => "diff_budget_exceeded")
    ))
    allow(client).to receive(:detailed_compare_files).and_return([ { filename: "a" * 31_000, patch: "+change" } ])
    described_class.perform_now(run.id)
    travel 1.hour do
      described_class.perform_now(run.id)
    end
    expect(client).to have_received(:detailed_compare_files).once
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata.dig("review_thread_assessment", "reason")).to eq("diff_budget_exceeded")
  end

  it "uses the normal resolution checks for a supported finding" do
    response = { authorized: true, head_sha: "head", resolutions: [
      { thread_id: "thread", disposition: "already_fixed", rationale: "The input is validated." }
    ] }
    allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: true,
      output: response.to_json, exit_code: 0, metadata: {}))
    allow(client).to receive(:resolve_review_threads_batch).with([ "thread" ]).and_return(resolved: [ "thread" ], failed: [])
    described_class.perform_now(run.id)
    expect(client).to have_received(:resolve_review_threads_batch).once
    expect(run.reload.external_metadata.dig("review_thread_assessment", "resolution", "resolved_thread_ids")).to eq([ "thread" ])
  end

  it "bounds duplicate deliveries and backs off after transient failures" do
    allow(client).to receive(:detailed_compare_files).and_raise(GithubClient::ApiError.new("unavailable", status: 503))
    freeze_time do
      2.times { described_class.perform_now(run.id) }
      expect(client).to have_received(:detailed_compare_files).once
      travel 5.minutes
      described_class.perform_now(run.id)
      travel 15.minutes
      described_class.perform_now(run.id)
      travel 1.hour
      described_class.perform_now(run.id)
    end
    expect(client).to have_received(:detailed_compare_files).exactly(3).times
    expect(Llm::Request).not_to have_received(:call)
  end

  it "does not assess changed thread versions or a moved head" do
    allow(client).to receive(:review_threads).and_return([ thread.merge(comments: [ { author: "viamin", body: "New" } ]) ])
    described_class.perform_now(run.id)
    travel 5.minutes do
      allow(client).to receive_messages(pull_request_ref_oids: { head: "new", base: "base" }, review_threads: [ thread ])
      described_class.perform_now(run.id)
    end
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata.fetch("review_thread_assessment")).to eq(state)
  end

  it "does not act on a paused PR or a superseded follow-up" do
    pr.update!(auto_continue_paused: true)
    described_class.perform_now(run.id)
    pr.update!(auto_continue_paused: false)
    create(:agent_run, :queued, project:, issue: pr, source_pull_request_number: 42, goal: "create_pr")
    described_class.perform_now(run.id)
    expect(client).not_to have_received(:pull_request_ref_oids)
  end

  it "does not resolve feedback after automation is withdrawn during assessment" do
    allow(Llm::Request).to receive(:call) do
      pr.update!(auto_continue_paused: true)
      output = { authorized: true, head_sha: "head", resolutions: [
        { thread_id: "thread", disposition: "already_fixed", rationale: "The input is validated." }
      ] }.to_json
      instance_double(AgentHarness::Response, success?: true, output:, exit_code: 0, metadata: {})
    end
    allow(client).to receive(:resolve_review_threads_batch)
    described_class.perform_now(run.id)
    expect(client).not_to have_received(:resolve_review_threads_batch)
  end

  it "does not retry a permanent comparison failure or a missing activation label" do
    allow(client).to receive(:detailed_compare_files).and_raise(GithubClient::IncompleteComparisonError)
    pr.update!(labels: [])
    described_class.perform_now(run.id)
    expect(client).not_to have_received(:pull_request_ref_oids)
    pr.update!(labels: [ "paid-automation" ])
    described_class.perform_now(run.id)
    expect(described_class.due?(run.reload)).to be(false)
  end

  def stub_label_event(record, label, actor: "viamin")
    event = OpenStruct.new(event: "labeled", label: OpenStruct.new(name: label),
      actor: OpenStruct.new(login: actor), created_at: 1.hour.ago)
    allow(client).to receive(:issue_events).with(project.full_name, record.github_number).and_return([ event ])
  end
end
