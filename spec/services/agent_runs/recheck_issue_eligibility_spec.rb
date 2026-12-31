# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::RecheckIssueEligibility do # @spec EAGER-QUEUE-005 @spec EAGER-QUEUE-006
  let(:project) { create(:project, auto_pick_enabled: true) }

  # Builds a queued auto-pick run for +issue+. The issue is created in its
  # target state BEFORE the run so update callbacks (closed/paused label
  # sync, orphan-run cancellation) don't fire — this isolates the recheck.
  def queued_auto_pick_run(issue:, goal: "create_pr", **attrs)
    create(
      :agent_run,
      :queued,
      project: project,
      issue: issue,
      goal: goal,
      trigger_type: "automatic",
      auto_pick: true,
      **attrs
    )
  end

  # @spec CONTAINER-RUNTIME-096
  it "resolves an earlier generic notice when rechecking an interrupted run" do
    producer = create(:agent_run, :failed, project:, goal: "create_pr",
      external_metadata: { "interrupted_docker_exec" => { "operation" => "read_output" } })
    notice = AgentRuns::DockerInterruption.publish(producer)
    AgentRuns::AdmissionInbox.publish(producer, "Preserved implementation work", "Inspect retained work")
    expect(Notifications::Resolve).not_to receive(:call)

    AgentRuns::AdmissionInbox.preserved_work(producer)

    expect(Notification.active.blocking.where(subject: producer)).to contain_exactly(notice)
  end

  # @spec CONTAINER-RUNTIME-096
  it "preserves an unrelated admission notice on an interrupted run" do
    producer = create(:agent_run, :failed, project:, goal: "create_pr",
      external_metadata: { "interrupted_docker_exec" => { "operation" => "launch" } })
    other = AgentRuns::AdmissionInbox.publish(producer, "Automation authorization withdrawn", "Check policy")

    AgentRuns::AdmissionInbox.preserved_work(producer)

    expect(other.reload).to be_active
  end

  # @spec CONTAINER-RUNTIME-096
  it "resolves the title-matched generic notice directly" do
    producer = create(:agent_run, :failed, project:, goal: "create_pr",
      external_metadata: { "interrupted_docker_exec" => { "operation" => "launch" } })
    generic = AgentRuns::AdmissionInbox.publish(producer, "Preserved implementation work", "Inspect retained work")
    expect(Notifications::Resolve).not_to receive(:call)

    AgentRuns::AdmissionInbox.preserved_work(producer)

    expect(generic.reload).not_to be_active
  end

  # @spec CONTAINER-RUNTIME-096
  it "does not resolve a replaced admission hold when retrying an interrupted run" do
    producer = create(:agent_run, :failed, project:, goal: "create_pr",
      external_metadata: { "interrupted_docker_exec" => { "operation" => "launch" } })
    generic = AgentRuns::AdmissionInbox.publish(producer, "Preserved implementation work", "Inspect retained work")
    generic.update!(title: "Automation authorization withdrawn for run ##{producer.id}", description: "Check policy")

    producer.retry!

    expect(generic.reload).to be_active
  end

  # @spec CONTAINER-RUNTIME-096 EAGER-QUEUE-018
  it "keeps one specific interruption notice when a replacement is rejected" do
    issue = create(:issue, project:, github_state: "open")
    producer = create(:agent_run, :failed, project:, issue:, goal: "create_pr",
      external_metadata: { "interrupted_docker_exec" => { "operation" => "read_output" } })
    notice = AgentRuns::DockerInterruption.publish(producer)
    replacement = queued_auto_pick_run(issue:)

    expect(Notifications::Publish).not_to receive(:call)
    expect(described_class.call(replacement)).to be(true)
    expect(Notification.active.blocking.where(subject: producer)).to contain_exactly(notice)
    expect(notice.reload.title).to include("output")

    producer.retry!
    expect(Notification.active.blocking.where(subject: producer)).to be_empty
  end

  context "with queued technical acceptance work" do # @spec AUTO-MERGE-012
    let(:pr_issue) { create(:issue, :pull_request, project:) }
    let(:run) do
      create(:agent_run, :queued, :automatic, project:, issue: pr_issue, goal: "create_pr",
        source_pull_request_number: pr_issue.github_number,
        external_metadata: { "technical_merge_blocker_followup" => {
          "head_sha" => "a" * 40, "entries" => [], "checks" => [] } })
    end
    let(:repository) { instance_double(Automation::Providers::Github::RepositoryProvider) }

    before do
      allow(Automation::Providers::Resolver).to receive(:repository_for).with(project).and_return(repository)
      allow(repository).to receive(:fetch_pull_request).and_return(Struct.new(:head_sha).new("b" * 40))
      allow(Rails.logger).to receive(:warn)
      allow(Rails.logger).to receive(:error)
    end

    it "cancels stale unstarted work without clearing a merge blocker" do
      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
    end

    it "defers unavailable provider data without cancelling the queued owner" do
      allow(repository).to receive(:fetch_pull_request)
        .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "Provider unavailable")
      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("queued")
      expect(Rails.logger).to have_received(:warn).with(hash_including(
        message: "process_run_queue.technical_followup_deferred", agent_run_id: run.id))
      expect(Rails.logger).not_to have_received(:error)
    end

    it "defers authentication failures without cancelling the queued owner" do
      allow(repository).to receive(:fetch_pull_request)
        .and_raise(GithubClient::AuthenticationError, "Token expired")

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("queued")
      expect(Rails.logger).to have_received(:error).with(hash_including(
        message: "process_run_queue.recheck_eligibility_failed", agent_run_id: run.id))
      expect(Rails.logger).not_to have_received(:warn)
    end

    it "releases its unstarted claim when provider data becomes unavailable after claim" do
      run.update!(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
      allow(repository).to receive(:fetch_pull_request)
        .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "Provider unavailable")

      expect(described_class.call(run, after_claim: true)).to be(true)
      expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil, started_at: nil)
      expect(Rails.logger).to have_received(:warn).with(hash_including(
        message: "process_run_queue.technical_followup_deferred", agent_run_id: run.id))
      expect(Rails.logger).not_to have_received(:error)
    end

    it "releases its unstarted claim when authentication fails after claim" do
      run.update!(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
      allow(repository).to receive(:fetch_pull_request)
        .and_raise(GithubClient::AuthenticationError, "Token expired")

      expect(described_class.call(run, after_claim: true)).to be(true)
      expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil, started_at: nil)
      expect(Rails.logger).to have_received(:error).with(hash_including(
        message: "process_run_queue.recheck_eligibility_failed", agent_run_id: run.id))
      expect(Rails.logger).not_to have_received(:warn)
    end

    it "preserves a real workflow that acquired ownership during provider lookup" do
      run.update!(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
      allow(repository).to receive(:fetch_pull_request) do
        run.update!(status: "running", started_at: Time.current, temporal_workflow_id: "actual-owner")
        raise Automation::Providers::RepositoryProvider::ProviderError, "Provider unavailable"
      end
      expect(described_class.call(run, after_claim: true)).to be(true)
      expect(run.reload).to have_attributes(status: "running", temporal_workflow_id: "actual-owner")
    end

    it "does not redispatch a workflow that acquired ownership during a successful head lookup" do
      run.update!(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
      allow(repository).to receive(:fetch_pull_request) do
        run.update!(status: "running", started_at: Time.current, temporal_workflow_id: "actual-owner")
        Struct.new(:head_sha).new("b" * 40)
      end

      expect(described_class.call(run, after_claim: true)).to be(true)
      expect(run.reload).to have_attributes(status: "running", temporal_workflow_id: "actual-owner")
    end

    it "never cancels a running owner" do
      run.update!(status: "running", started_at: Time.current, temporal_workflow_id: "actual-workflow")
      expect(described_class.call(run)).to be(false)
      expect(run.reload.status).to eq("running")
    end
  end

  it "does not cancel an eligible issue's run and returns false" do
    issue = create(:issue, project: project, github_state: "open")
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be false

    run.reload
    expect(run.status).to eq("queued")
    expect(run.temporal_workflow_id).to be_nil
  end

  # @spec AUTOMATION-ACTIVATION-004
  context "when automatic work targets a paused pull request" do
    let(:pr_issue) { create(:issue, :pull_request, project:, paused: true) }

    before do
      labels_url = %r{\Ahttps://api\.github\.com/repos/#{Regexp.escape(project.full_name)}/issues/\d+/labels}
      stub_request(:post, labels_url).to_return(status: 200, body: "[]",
        headers: { "Content-Type" => "application/json" })
      stub_request(:delete, labels_url).to_return(status: 204)
    end

    it "defers an unclaimed repair without changing its identity or queue age" do
      run = create(:agent_run, :queued, :automatic, project:, issue: pr_issue,
        goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number)
      original = run.attributes

      expect(described_class.call(run)).to be true
      expect(run.reload.attributes).to eq(original)
      expect(Notification.active.blocking.exists?(subject: run)).to be true # @spec AGENT-RETRY-020
      pr_issue.update!(paused: false)
      expect(described_class.call(run)).to be false
      expect(Notification.active.blocking.exists?(subject: run)).to be false
    end

    it "rechecks the PR rather than its paused source issue" do
      source = create(:issue, project:, paused: true)
      pr_issue.update!(paused: false)
      run = create(:agent_run, :queued, :automatic, project:, issue: source,
        goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number)

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    it "defers a repair whose issue association is the source issue" do
      source = create(:issue, project:)
      run = create(:agent_run, :queued, :automatic, project:, issue: source,
        goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number)

      expect(described_class.call(run)).to be true
      expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
    end

    it "preserves explicit manual authority" do
      run = create(:agent_run, :queued, project:, issue: pr_issue, trigger_type: "manual",
        initiating_user: project.created_by, goal: "create_pr", auto_pick: false,
        source_pull_request_number: pr_issue.github_number)

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    it "defers an automatic repair that inherited manual queue priority" do
      run = create(:agent_run, :queued, project:, issue: pr_issue, trigger_type: "manual",
        initiating_user: nil, goal: "create_pr", auto_pick: false,
        source_pull_request_number: pr_issue.github_number)
      original = run.attributes

      expect(described_class.call(run)).to be true
      expect(run.reload.attributes).to eq(original)
    end

    it "defers an automatic follow-up even when it carries its initiating user" do
      run = create(:agent_run, :queued, project:, issue: pr_issue, trigger_type: "manual",
        initiating_user: project.created_by, goal: "create_pr", auto_pick: false,
        source_pull_request_number: pr_issue.github_number,
        external_metadata: { "automatic_authorization" => true })
      original = run.attributes

      expect(described_class.call(run)).to be true
      expect(run.reload.attributes).to eq(original)
    end

    it "observes a newly synchronized pause despite a cached issue association" do
      pr_issue.update_columns(paused: false, paused_at: nil)
      run = create(:agent_run, :queued, :automatic, project:, issue: pr_issue,
        goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number)
      expect(run.issue.paused?).to be false

      fetcher = Activities::FetchIssuesActivity.new
      expect(fetcher.send(:sync_paused_state, project,
        [ { id: pr_issue.id, github_state: "open", labels: [ Issue::PAUSED_LABEL ] } ])).to be true

      expect(run.issue.paused?).to be false
      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("queued")
    end

    it "preserves an already queued review without cancelling its authority" do
      run = create(:agent_run, :queued, :automatic, project:, issue: pr_issue,
        goal: "review", auto_pick: false, source_pull_request_number: pr_issue.github_number)
      original = run.attributes

      expect(described_class.call(run)).to be false
      expect(run.reload.attributes).to eq(original)
    end

    it "preserves an already claimed workflow owner" do
      run = create(:agent_run, :queued, :automatic, project:, issue: pr_issue,
        goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number,
        temporal_workflow_id: "existing-pr-repair-workflow")
      original = run.attributes

      expect(described_class.call(run, after_claim: true)).to be false
      expect(run.reload.attributes).to eq(original)
    end

    it "lets the same queued repair proceed after the PR resumes" do
      run = create(:agent_run, :queued, :automatic, project:, issue: pr_issue,
        goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number)
      expect(described_class.call(run)).to be true

      pr_issue.update!(paused: false)

      expect(described_class.call(run)).to be false
      expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
    end

    context "when a local and upstream PR share a number" do
      let(:upstream_pr) do
        create(:issue, :pull_request, project:, github_number: pr_issue.github_number,
          source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
          github_html_url: "https://github.com/upstream/repository/pull/#{pr_issue.github_number}")
      end

      before do
        pr_issue.update!(paused: false)
        upstream_pr.update_columns(paused: true)
      end

      it "does not defer a local repair because the upstream PR is paused" do
        source = create(:issue, project:)
        run = create(:agent_run, :queued, :automatic, project:, issue: source,
          goal: "create_pr", auto_pick: false, source_pull_request_number: pr_issue.github_number)

        expect(described_class.call(run)).to be false
        expect(run.reload.status).to eq("queued")
      end

      it "defers the repair associated with the paused upstream PR" do
        run = create(:agent_run, :queued, :automatic, project:, issue: upstream_pr,
          goal: "create_pr", auto_pick: false, source_pull_request_number: upstream_pr.github_number)

        expect(described_class.call(run)).to be true
        expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
      end
    end
  end

  # @spec EAGER-QUEUE-018
  it "retires an unclaimed automatic non-auto-pick replacement while preserving a manual pushed result" do
    issue = create(:issue, project:, github_state: "open")
    producer = create(:agent_run, :failed, project:, issue:, goal: "create_pr", trigger_type: "manual",
      auto_pick: false, branch_name: "paid/5273-preserved-result", result_commit_sha: "a" * 40)
    replacement = create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: false)

    expect(described_class.call(replacement)).to be(true)

    expect(replacement.reload).to have_attributes(status: "cancelled", temporal_workflow_id: nil)
    expect(replacement.error_message).to include(producer.result_commit_sha, producer.branch_name)
    expect(producer.reload).to have_attributes(status: "failed", result_commit_sha: "a" * 40)
  end

  # @spec EAGER-QUEUE-018
  it "cancels a claimed automatic replacement during the produced-work race before it starts" do
    issue = create(:issue, project:, github_state: "open")
    create(:agent_run, :failed, project:, issue:, goal: "create_pr", trigger_type: "manual", auto_pick: false,
      result_commit_sha: "a" * 40)
    replacement = create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: false)
    replacement.update_columns(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)

    expect(described_class.call(replacement, after_claim: true)).to be(true)
    expect(replacement.reload.status).to eq("cancelled")
  end

  # @spec EAGER-QUEUE-018
  it "keeps an ordinary automatic PR repair queued when the PR has no producer" do
    pr_issue = create(:issue, :pull_request, project:, github_state: "open")
    repair = create(:agent_run, :queued, :automatic, project:, issue: pr_issue, goal: "create_pr",
      auto_pick: false, source_pull_request_number: pr_issue.github_number)

    expect(described_class.call(repair)).to be false

    expect(repair.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
  end

  # @spec EAGER-QUEUE-018
  it "does not treat a failed PR repair's pushed result as replacement coding" do
    pr_issue = create(:issue, :pull_request, project:, github_state: "open")
    create(:agent_run, :failed, :automatic, project:, issue: pr_issue, goal: "create_pr",
      auto_pick: false, source_pull_request_number: pr_issue.github_number, result_commit_sha: "b" * 40)
    repair = create(:agent_run, :queued, :automatic, project:, issue: pr_issue, goal: "create_pr",
      auto_pick: false, source_pull_request_number: pr_issue.github_number)

    expect(described_class.call(repair)).to be false

    expect(repair.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
  end

  # @spec EAGER-QUEUE-018
  it "points a rate-limit-recovery hold at the in-place re-queue instead of a published result" do
    issue = create(:issue, project:, github_state: "open")
    producer = create(:agent_run, :rate_limited, :automatic, project:, issue:, goal: "create_pr", auto_pick: true)
    replacement = create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: false)

    expect(described_class.call(replacement)).to be(true)

    expect(replacement.reload.error_message).to include("rate-limit recovery", "run #{producer.id}")
    expect(replacement.error_message).not_to include("publish and review")
  end

  it "cancels the run when the issue carries an auto-pick skip label" do
    issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be true

    run.reload
    expect(run.status).to eq("cancelled")
    expect(run.error_message).to eq("This issue is no longer eligible for automatic work. It will be queued again when it becomes eligible.")
    expect(run.error_message).not_to match(/RDR-\d{3}/)
  end

  # @spec FEATURE-APPROVAL-023
  it "cancels a previously queued manual implementation run when its feature is held" do
    issue = create(:issue, project: project, github_state: "open")
    feature = create(:feature_intent, project: project, status: "approved_waiting_for_merge")
    create(:feature_intent_issue, feature_intent: feature, issue: issue)
    run = build(:agent_run, :queued, project: project, issue: issue,
      goal: "create_pr", trigger_type: "manual", auto_pick: false,
      base_commit_sha: nil)
    run.save!(validate: false)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
    expect(run.error_message).to eq("This feature is awaiting approval and release. Approve and release the feature to start this run.")
    expect(run.error_message).not_to match(/RDR-\d{3}/)
  end

  # @spec FEATURE-APPROVAL-023
  it "cancels a queued implementation run with dependency recovery guidance" do
    issue = create(:issue, project: project, github_state: "open")
    feature = create(:feature_intent, project: project)
    create(:feature_intent_issue, feature_intent: feature, issue: issue)
    blocker = create(:issue, project: project, github_state: "open")
    create(:issue_dependency, issue: issue, depends_on_issue: blocker)
    run = build(:agent_run, :queued, project: project, issue: issue,
      goal: "create_pr", trigger_type: "manual", auto_pick: false,
      base_commit_sha: nil)
    run.save!(validate: false)

    expect(described_class.call(run)).to be true

    run.reload
    expect(run.status).to eq("cancelled")
    expect(run.error_message).to eq("This issue has unresolved dependencies. Complete or remove its dependencies to start this run.")
    expect(run.error_message).not_to match(/RDR-\d{3}/)
  end

  it "keeps the run queued when only its internal Paid state changed" do # @spec AUTO-PICK-QUEUE-008
    issue = create(:issue, project: project, github_state: "open", paid_state: "needs_input")
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "cancels the run when the issue is blocked by an open dependency" do
    dependent = create(:issue, project: project, github_state: "open")
    blocker = create(:issue, project: project, github_state: "open")
    create(:issue_dependency, issue: dependent, depends_on_issue: blocker)
    run = queued_auto_pick_run(issue: dependent)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
  end

  it "cancels a queued run when an open completed PR becomes a prerequisite" do # @spec DEPENDENCY-DECLARATIONS-011
    dependent = create(:issue, project: project, github_state: "open")
    run = queued_auto_pick_run(issue: dependent)
    pr = create(:issue, :pull_request, :completed, project: project, github_state: "open")
    create(:issue_dependency, issue: dependent, depends_on_issue: pr)

    expect(described_class.call(run)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  %w[completed recommend_close].each do |paid_state|
    it "cancels a queued run when a tracked external open #{paid_state} PR becomes a prerequisite" do # @spec DEPENDENCY-DECLARATIONS-011
      dependent = create(:issue, project: project, github_state: "open")
      run = queued_auto_pick_run(issue: dependent)
      sibling_project = create(:project, account: project.account, owner: "viamin", repo: "agent-harness")
      create(:issue, :pull_request, project: sibling_project, github_number: 42,
        github_state: "open", paid_state: paid_state)
      create(:issue_dependency, issue: dependent, depends_on_issue: nil,
        depends_on_owner: "viamin", depends_on_repo: "agent-harness", depends_on_number: 42)

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
    end
  end

  it "cancels the run when the issue is closed on GitHub" do
    issue = create(:issue, project: project, github_state: "closed")
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
  end

  it "cancels the run when the issue is paused" do
    issue = create(:issue, project: project, github_state: "open")
    # Bypass the after_commit paid-paused label sync to GitHub — the
    # recheck only cares about the local flag.
    issue.update_columns(paused: true, paused_at: Time.current)
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
  end

  it "does not cancel a manual run even when its issue is ineligible" do
    issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
    run = create(:agent_run, :queued, project: project, issue: issue,
      trigger_type: "manual", auto_pick: false)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "cancels an automatic enhancement recheck with auto_pick disabled when a hold appears" do # @spec ISSUE-ENHANCEMENT-018
    issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
    run = create(:agent_run, :queued, project: project, issue: issue,
      goal: "enhance_issue", trigger_type: "automatic", auto_pick: false)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
  end

  it "cancels an ignored-mode automatic enhancement recheck for a local exclusion" do # @spec ISSUE-ENHANCEMENT-018 LABEL-CONTROL-008
    project.update!(label_integration_mode: "ignored")
    issue = create(:issue, project: project, github_state: "open", auto_pick_excluded_reason: "Operator hold")
    run = create(:agent_run, :queued, project: project, issue: issue,
      goal: "enhance_issue", trigger_type: "automatic", auto_pick: false)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
  end

  it "does not cancel a claimed automatic enhancement recheck" do # @spec ISSUE-ENHANCEMENT-018
    issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
    run = create(:agent_run, :queued, project: project, issue: issue,
      goal: "enhance_issue", trigger_type: "automatic", auto_pick: false)
    run.update_columns(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "does not cancel a run with no issue" do
    run = create(:agent_run, :queued, :automatic, :with_custom_prompt,
      project: project, auto_pick: true)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "does not cancel a review goal run" do
    run = create(:agent_run, :queued, :automatic, :review_goal,
      project: project, auto_pick: true)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "does not cancel a run that was already claimed (race protection)" do
    issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
    run = queued_auto_pick_run(issue: issue)
    run.update_columns(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "keeps an eligible run queued for a completed issue awaiting re-seed" do
    # A completed issue with no PR-producing run is still auto-pick
    # eligible (infrastructure failure recovery), so its queued run must
    # not be cancelled.
    issue = create(:issue, project: project, github_state: "open", paid_state: "completed")
    create(:agent_run, :completed, :automatic, project: project, issue: issue,
      goal: "create_pr", auto_pick: true, pull_request_number: nil, pull_request_url: nil)
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be false
    expect(run.reload.status).to eq("queued")
  end

  it "cancels a queued run when a completed source run has an open unlinked PR after the grace window" do # @spec EAGER-QUEUE-009
    issue = create(:issue, project: project, github_state: "open", paid_state: "completed")
    create(:agent_run, :completed, project: project, issue: issue, goal: "create_pr",
      pull_request_number: 42, pull_request_url: "https://example.test/pr/42",
      completed_at: Automation::Strategies::AutoPick::DefaultCandidateSource::PR_SYNC_GRACE_PERIOD.ago - 1.minute)
    create(:issue, :pull_request, project: project, github_number: 42, github_state: "open",
      parent_issue_id: nil, github_html_url: "https://example.test/pr/42")
    run = queued_auto_pick_run(issue: issue)

    expect(described_class.call(run)).to be true
    expect(run.reload.status).to eq("cancelled")
  end

  # @spec PARTIAL-CLOSEOUT-005 — scoped continuation authorization is honored
  # at dequeue/run start even though the run is manual-trigger.
  describe "continuation runs" do
    let(:user) { create(:user, :member, account: project.account) }

    def continuation_run(issue:, request:)
      create(
        :agent_run,
        :queued,
        project: project,
        issue: issue,
        goal: "create_pr",
        trigger_type: "manual",
        auto_pick: false,
        continuation_request: request
      )
    end

    def automatic_continuation_run(issue:, request:)
      create(
        :agent_run,
        :queued,
        project: project,
        issue: issue,
        goal: "create_pr",
        trigger_type: "automatic",
        auto_pick: true,
        continuation_request: request
      )
    end

    def merged_partial_pr(issue:, number:)
      create(
        :issue,
        :pull_request,
        project: project,
        github_number: number,
        github_state: "closed",
        pr_review_phase: "merged",
        parent_issue_id: issue.id,
        created_at: 2.days.ago
      )
    end

    def enable_bounded_implementation_choice
      FeatureFlags.enable!(:automation_phases, project: project)
      FeatureFlags.enable!(:project_delegation, project: project)
      create(:project_delegation_posture, project: project, level: "bounded_delivery", selected_by: user)
    end

    def delegated_implementation_request(issue:, gap:)
      source_revision = PartialCloseouts::Assessment.source_revision_for(issue)
      intent_revision = PartialCloseouts::Assessment.intent_revision_for(issue)
      create(:agent_run, :completed, project:, issue:, goal: "analyze_issue",
        pull_request_url: nil, pull_request_number: nil, reconciliation: {
        "assessment" => { "source_revision" => source_revision, "intent_revision" => intent_revision, "gaps" => [ gap ] }
      })
      assessment = PartialCloseouts::Assessment.call(issue)
      authority = {
        "action" => "bounded_implementation_choice",
        "source_revision" => source_revision,
        "intent_revision" => intent_revision,
        "acceptance_revision" => Automation::DelegatedActionAdmission.acceptance_revision_for(assessment),
        "evidence_revision" => source_revision,
        "gap_identity" => PartialCloseouts::ImplementationAuthority.gap_identity(
          gap:, source_revision:, intent_revision:
        ),
        "policy_signature" => ProjectDelegation::Posture.resolve(project).policy_signature,
        "posture_level" => "bounded_delivery",
        "enabled_action_class" => "bounded_implementation_choice",
        "lineage" => Automation::DelegatedActionAdmission.lineage_issue_ids(issue)
      }
      create(:issue_continuation_request, issue:, project:, requested_by: project.effective_owner, evidence: {
        "continuation_mode" => "implementation",
        "partial_closeout_gap_identity" => authority.fetch("gap_identity"),
        "partial_closeout_continuation_admission" => { "authority" => authority,
          "action_plan_evidence" => {
            "alternatives" => [ "ask for a new product decision", "implement the focused source-retained gap" ],
            "selected_option" => "implement the focused source-retained gap",
            "rationale" => "The current assessment confines the remaining work to dispatch.",
            "tests" => [ "fresh acceptance audit" ],
            "review_evidence" => [ source_revision, intent_revision ]
          } }
      })
    end

    it "keeps a validly authorized continuation run queued" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 61)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    it "refuses a continuation whose requester lacks current execution permission" do # @spec PARTIAL-CLOSEOUT-064 TENANT-ACCESS-003
      issue = create(:issue, project:, github_state: "open")
      merged_partial_pr(issue:, number: 72)
      viewer = create(:user, :viewer, account: project.account)
      request = create(:issue_continuation_request, issue:, project:, requested_by: viewer)
      run = continuation_run(issue:, request:)

      expect(ProjectPolicy.new(viewer, project).run_agent?).to be(false)
      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("no longer has execution authority")
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "rechecks delegated implementation authority with the automatic requester's normal permission" do
      issue = create(:issue, project:, github_state: "open")
      merged_partial_pr(issue:, number: 74)
      enable_bounded_implementation_choice
      gap = { "criterion" => "dispatch", "kind" => "agent", "retain_on_source" => true, "body" => "Wire dispatch." }
      request = delegated_implementation_request(issue:, gap:)
      run = automatic_continuation_run(issue:, request:)

      expect { expect(described_class.call(run)).to be(false) }.not_to change(AccountActivityEvent, :count)
      expect(run.reload.status).to eq("queued")
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "supersedes a delegated continuation when its current assessed gap changes" do
      issue = create(:issue, project:, github_state: "open")
      merged_partial_pr(issue:, number: 75)
      enable_bounded_implementation_choice
      gap = { "criterion" => "dispatch", "kind" => "agent", "retain_on_source" => true }
      request = delegated_implementation_request(issue:, gap:)
      issue.agent_runs.where("reconciliation ? 'assessment'").first.update!(reconciliation: { "assessment" => {
        "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "gaps" => [ gap.merge("criterion" => "delivery") ]
      } })
      run = automatic_continuation_run(issue:, request:)

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("Delegated implementation authority is no longer current")
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "supersedes a delegated continuation when its intent revision changes" do
      issue = create(:issue, project:, github_state: "open")
      merged_partial_pr(issue:, number: 78)
      enable_bounded_implementation_choice
      gap = { "criterion" => "dispatch", "kind" => "agent", "retain_on_source" => true }
      request = delegated_implementation_request(issue:, gap:)
      run = automatic_continuation_run(issue:, request:)
      issue.update!(title: "Updated acceptance intent")

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("Delegated implementation authority is no longer current")
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "supersedes a delegated continuation after the project opts out" do
      issue = create(:issue, project:, github_state: "open")
      merged_partial_pr(issue:, number: 76)
      enable_bounded_implementation_choice
      gap = { "criterion" => "dispatch", "kind" => "agent", "retain_on_source" => true }
      request = delegated_implementation_request(issue:, gap:)
      run = automatic_continuation_run(issue:, request:)
      FeatureFlags.disable!(:project_delegation, project: project)

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("Delegated implementation authority is no longer current")
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "supersedes a delegated continuation when an explicit hold appears" do
      issue = create(:issue, project:, github_state: "open")
      merged_partial_pr(issue:, number: 77)
      enable_bounded_implementation_choice
      gap = { "criterion" => "dispatch", "kind" => "agent", "retain_on_source" => true }
      request = delegated_implementation_request(issue:, gap:)
      run = automatic_continuation_run(issue:, request:)
      issue.update_columns(paused: true)

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("explicit operator pause")
    end

    it "keeps a legacy acceptance audit queued without a technical evidence freshness snapshot" do # @spec PARTIAL-CLOSEOUT-041 PARTIAL-CLOSEOUT-047
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 70)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      request.update!(evidence: request.evidence.merge("continuation_mode" => "acceptance_audit"))
      run = continuation_run(issue: issue, request: request)

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
      expect(request.reload.status).to eq("queued")
    end

    # @spec PARTIAL-CLOSEOUT-051
    it "cancels an audit when an external prerequisite appears before dequeue" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 71)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      request.update!(evidence: request.evidence.merge("continuation_mode" => "acceptance_audit"))
      run = continuation_run(issue: issue, request: request)
      target_project = create(:project, account: project.account, owner: "viamin", repo: "agent-harness")
      create(:issue, project: target_project, github_number: 4604, github_state: "open")
      create(:notification, :error, account: project.account, subject: issue,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
        metadata: { "prerequisites" => [ {
          "identity" => "external-work", "kind" => "external",
          "external_dependency" => { "owner" => "viamin", "repo" => "agent-harness", "number" => 4604 }
        } ] })

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
    end

    it "cancels a continuation run while GitHub closure is in flight" do # @spec PARTIAL-CLOSEOUT-006
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 68)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)
      issue.update!(closeout_closing_at: Time.current)

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("closure is in progress")
    end

    it "keeps a continuation queued after an abandoned closing marker expires" do # @spec PARTIAL-CLOSEOUT-006
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 69)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)
      issue.update!(closeout_closing_at: Issue::CLOSEOUT_CLOSING_TTL.ago - 1.second)

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
      expect(request.reload.status).to eq("queued")
    end

    it "cancels the run and supersedes the request when the evidence generation changed" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 62)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)

      merged_partial_pr(issue: issue, number: 63)

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
      expect(request.closure_reason).to include("evidence")
    end

    # @spec TRUSTED-MEASUREMENTS-006
    it "cancels a queued acceptance audit when trusted measurement evidence changes" do
      issue = create(:issue, project: project, github_state: "open", paid_state: "completed")
      merged_partial_pr(issue: issue, number: 70)
      run = Issues::RequestAcceptanceAudit.call(issue:, actor: user).agent_run

      create(:trusted_measurement_attempt, :succeeded, project:, issue:)

      expect(described_class.call(run)).to be(true)
      expect(run.reload.status).to eq("cancelled")
      expect(run.continuation_request.reload.status).to eq("superseded")
    end

    it "cancels the run when its request already closed" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 64)
      request = create(:issue_continuation_request, :superseded, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
    end

    it "cancels the run when an explicit pause appeared after the request" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 65)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)

      issue.update_columns(paused: true)

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("superseded")
    end

    it "cancels the run when the project is explicitly paused" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 66)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)

      project.update!(paused: true)

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
    end

    it "cancels the run when an unmet prerequisite appeared after the request" do
      issue = create(:issue, project: project, github_state: "open")
      merged_partial_pr(issue: issue, number: 67)
      request = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      run = continuation_run(issue: issue, request: request)

      blocker = create(:issue, project: project, github_state: "open")
      create(:issue_dependency, issue: issue, depends_on_issue: blocker)

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
    end
  end

  # @spec AUTOMATION-PHASES-013
  describe "phase authorization recheck" do
    def configure_phases(phases)
      project.update!(
        Automation::PhaseSettings::SETTINGS_KEY => {
          Automation::PhaseSettings::PHASES_KEY => phases,
          Automation::PhaseSettings::RELEASE_KEY => false,
          Automation::PhaseSettings::DEPLOYMENT_KEY => false
        }
      )
    end

    before { FeatureFlags.enable!(:automation_phases, project:) }

    it "surfaces a withdrawn coding phase without granting new execution authority" do # @spec AGENT-RETRY-020
      configure_phases({ "coding" => false })
      run = queued_auto_pick_run(issue: create(:issue, project:))
      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(Notification.active.blocking.find_by!(subject: run).description).to include("manual retry")
    end

    # A project whose owner selected bounded delivery with delegated issue
    # closure: a report-only acceptance audit then carries the delegated
    # closeout authority its own closeout decision depends on.
    def delegate_issue_closure!
      FeatureFlags.enable!(:project_delegation, project:)
      create(:project_delegation_posture, project:, selected_by: project.created_by)
      configure_phases({ "issue_preparation" => false, "merge" => true })
    end

    def revoke_issue_closure!
      project.delegation_posture.update!(level: "conservative", revision: 2, enabled_action_classes: [])
    end

    # An automatic report-only acceptance audit for a stalled closeout.
    def automatic_acceptance_audit(issue)
      Issues::RequestAcceptanceAudit.call(
        issue:, actor: project.effective_owner, origin: :automatic
      ).agent_run
    end

    def stalled_closeout_issue
      issue = create(:issue, project:, github_state: "open", paid_state: "completed")
      create(:issue, :pull_request, project:, parent_issue: issue, github_number: 12,
        github_state: "closed", pr_review_phase: "merged")
      issue
    end

    # @spec QUEUE-TIER-007
    it "enforces automatic authorization for an operator-prioritized audit" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      request = create(:issue_continuation_request, project:, issue:, requested_by: project.effective_owner,
        evidence: { "continuation_mode" => "acceptance_audit",
                    "closeout_policy_signature" => Issues::AutoResolveCloseout.authority_signature(issue) })
      run = create(:agent_run, project:, issue:, continuation_request: request, goal: "analyze_issue",
        trigger_type: "automatic", operator_priority_requested_at: Time.current)
      revoke_issue_closure!

      expect(run.queue_priority_tier).to eq(:manual)
      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for analyze_issue was withdrawn")
    end

    # @spec AUTOMATION-PHASES-020 @spec PROJECT-DELEGATION-009
    it "keeps an authorized acceptance audit queued when issue preparation is disabled" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)

      expect(run.continuation_request.evidence["closeout_policy_signature"]).to be_present
      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    # @spec AUTOMATION-PHASES-020
    it "keeps a non-delegated acceptance audit under the issue preparation policy" do
      issue = stalled_closeout_issue
      configure_phases({ "issue_preparation" => false, "merge" => true })
      run = automatic_acceptance_audit(issue)

      expect(run.continuation_request.evidence["closeout_policy_signature"]).to be_nil
      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for analyze_issue was withdrawn")
    end

    # @spec AUTOMATION-PHASES-020
    it "keeps an issue-less acceptance audit under the issue preparation policy" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)
      run.update!(issue: nil, work_item: create(:work_item, account: project.account))

      expect(run.continuation_request.evidence["closeout_policy_signature"]).to be_present
      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for analyze_issue was withdrawn")
    end

    # @spec PROJECT-DELEGATION-009
    it "cancels an acceptance audit whose delegated closure authority was withdrawn" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)
      revoke_issue_closure!

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for analyze_issue was withdrawn")
    end

    # @spec PARTIAL-CLOSEOUT-070
    it "marks a withdrawn acceptance audit as a deferral rather than an operator cancellation" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)
      revoke_issue_closure!

      expect(described_class.call(run)).to be true
      expect(run.reload.external_metadata[AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY]).to be(true)
    end

    # @spec AUTOMATION-PHASES-020
    it "keeps ordinary issue analysis under the issue preparation policy" do
      issue = create(:issue, project:, github_state: "open")
      run = create(:agent_run, :queued, project:, issue:, goal: "analyze_issue",
        trigger_type: "automatic", auto_pick: true)
      configure_phases({ "issue_preparation" => false, "merge" => true })

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for analyze_issue was withdrawn")
    end

    # @spec AUTOMATION-PHASES-020 PARTIAL-CLOSEOUT-070
    it "does not attach closeout recovery metadata to an ordinary phase cancellation" do
      issue = create(:issue, project:, github_state: "open")
      run = queued_auto_pick_run(issue:)
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be(true)

      expect(run.reload.status).to eq("cancelled")
      expect(run.external_metadata).not_to have_key(AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY)
    end

    # @spec PARTIAL-CLOSEOUT-070
    it "records audit deferral metadata in the same run update as cancellation" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)
      revoke_issue_closure!
      updates = []
      subscriber = lambda do |*, payload|
        updates << payload[:sql] if payload[:sql].start_with?('UPDATE "agent_runs"')
      end

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        described_class.call(run)
      end

      expect(run.reload.status).to eq("cancelled")
      expect(run.external_metadata[AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY]).to be(true)
      expect(updates.size).to eq(1)
    end

    # @spec AUTOMATION-PHASES-020
    it "does not let an audit-mode request authorize a coding goal" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)
      run.update!(goal: "create_pr")
      configure_phases({ "coding" => false, "issue_preparation" => false, "merge" => true })

      policy = described_class.effective_policy_for(run)

      expect(policy.permitted?).to be(false)
      expect(policy.reason).to eq(:phase_disabled)
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "cancels an acceptance audit whose captured evidence generation is stale" do
      issue = stalled_closeout_issue
      delegate_issue_closure!
      run = automatic_acceptance_audit(issue)
      create(:issue, :pull_request, project:, parent_issue: issue, github_number: 13,
        github_state: "closed", pr_review_phase: "merged")

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
    end

    it "cancels queued automatic work whose phase is now disabled" do
      issue = create(:issue, project: project, github_state: "open")
      run = queued_auto_pick_run(issue: issue)
      configure_phases({ "coding" => false, "merge" => false })

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for create_pr was withdrawn")
    end

    it "cancels a queued PR review follow-up when coding is disabled before dequeue" do
      issue = create(:issue, project: project, github_state: "open")
      run = create(:agent_run, :queued, :automatic, :review_goal,
        project: project, issue: issue, source_pull_request_number: 42)
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for review was withdrawn")
    end

    # @spec AUTOMATION-PHASES-013
    it "keeps automatic work without a mapped phase capability queued" do
      run = create(:agent_run, :queued, :automatic, project:, goal: "maintenance",
        maintenance_guidance: "Refresh dependencies")
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    it "keeps queued work covered by an active continuation grant" do
      issue = create(:issue, project: project, github_state: "open")
      run = queued_auto_pick_run(issue: issue)
      configure_phases({ "coding" => false, "merge" => false })
      create(:work_item_continuation_grant, project: project, issue: issue, start_phase: "coding", endpoint: "merge")

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    it "keeps queued work once the grant is revoked" do
      issue = create(:issue, project: project, github_state: "open")
      run = queued_auto_pick_run(issue: issue)
      configure_phases({ "coding" => false, "merge" => false })
      grant = create(:work_item_continuation_grant, project: project, issue: issue, start_phase: "coding", endpoint: "merge")
      grant.revoke!

      expect(described_class.call(run)).to be true
    end

    it "does not cancel a manually started run" do
      issue = create(:issue, project: project, github_state: "open")
      run = create(:agent_run, :queued, project: project, issue: issue, goal: "create_pr",
        trigger_type: "manual", initiating_user: project.created_by)
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("queued")
    end

    it "cancels an automatic PR repair whose manual trigger only inherited queue priority" do
      issue = create(:issue, project: project, github_state: "open")
      run = create(:agent_run, :queued, project: project, issue: issue, goal: "create_pr",
        source_pull_request_number: 42, trigger_type: "manual", initiating_user: nil)
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
      expect(run.error_message).to include("Authorization for create_pr was withdrawn")
    end

    it "cancels an automatic refactor follow-up even when it carries the initiating user" do
      issue = create(:issue, project: project, github_state: "open")
      run = create(:agent_run, :queued, project: project, issue: issue, goal: "create_pr",
        source_pull_request_number: 42, trigger_type: "manual", initiating_user: project.created_by,
        external_metadata: { "automatic_authorization" => true })
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be true
      expect(run.reload.status).to eq("cancelled")
    end

    it "does not cancel an already-claimed run that started before the phase was disabled" do
      issue = create(:issue, project: project, github_state: "open")
      run = queued_auto_pick_run(issue: issue)
      run.update!(status: "running", temporal_workflow_id: "wf-1")
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be false
      expect(run.reload.status).to eq("running")
    end

    it "keeps the pre-existing behavior while the rollout flag is off" do
      FeatureFlags.disable!(:automation_phases, project:)
      issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
      run = queued_auto_pick_run(issue: issue)
      configure_phases({ "coding" => false })

      expect(described_class.call(run)).to be true
      expect(run.reload.error_message).to include("no longer eligible")
    end
  end
end
