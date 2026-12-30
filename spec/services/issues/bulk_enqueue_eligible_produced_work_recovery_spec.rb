# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::BulkEnqueueEligible do # @spec EAGER-QUEUE-020
  let(:project) { create(:project, auto_pick_enabled: true) }
  let(:issue) { create(:issue, project:, paid_state: "failed", github_state: "open") }
  let(:github) { instance_double(GithubClient) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let!(:source) do
    create(:agent_run, :failed, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
      status: "timeout", started_at: 2.hours.ago, completed_at: 1.hour.ago, branch_name: "paid/timeout-123",
      container_host: "local", container_id: nil, error_message: "idle_timeout: No output received",
      runners_attempted: [ { "error_type" => "timeout", "output_chars" => 250 } ])
  end

  def sweep
    described_class.call(project:, page_size: 100, through_issue_id: issue.id, reconcile_produced_work: true).runs
  end

  before do
    allow(project).to receive(:client).and_return(github)
    allow(github).to receive_messages(repository: double(id: project.github_id, full_name: project.full_name),
      matching_refs: [], pull_requests: [])
    allow(Containers).to receive(:backend_for).and_call_original
    allow(Containers).to receive(:backend_for).with("local").and_return(backend)
    allow(backend).to receive(:get_volume).and_raise(Docker::Error::NotFoundError)
  end

  it "admits one linked recovery and preserves the failure history" do
    expect(Issues::EnqueueEligible.call(issue, project:)).to be_nil
    run = sweep.fetch(0)
    expect(run).to have_attributes(status: "queued", goal: "create_pr", auto_pick: true)
    expect(run.external_metadata).to include("idle_timeout_recovery_source_id" => source.id)
    expect(source.reload.status).to eq("timeout")
    expect(AgentRuns::RecheckIssueEligibility.call(run, after_claim: true)).to be(false)
    run.cancel!
    expect(sweep).to be_empty
    expect(issue.agent_runs.count).to eq(2)
  end

  it "recovers successful execution-only failures after authoritative artifact absence" do
    source.update!(status: "failed", error_message: "Post-execution failure",
      runners_attempted: [ { "success" => true, "output_chars" => 250 } ],
      container_retained_until: 1.day.ago,
      external_metadata: { "failed_workspace_retention" => {
        "host" => "local", "workspace_volume" => "paid-workspace-#{source.id}",
        "inspection_status" => "pending", "execution_started_at" => source.started_at.utc.iso8601(6)
      } })

    run = sweep.fetch(0)

    expect(run.external_metadata).to include("idle_timeout_recovery_source_id" => source.id)
    expect(source.reload).to have_attributes(status: "failed", iterations: 0)
    expect(source.observable_main_agent_work?).to be(true)
    decision = OrchestrationDecision.where(agent_run: source, actor: "produced_work_reconciliation").last
    expect(decision.outputs).to include("reason" => "artifacts_absent", "successor_id" => run.id)
  end

  it "exposes unavailable inventory in Inbox without changing historical execution" do
    allow(backend).to receive(:get_volume).and_raise(Docker::Error::DockerError)

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice).to have_attributes(blocking: true)
    expect(notice.metadata).to include("source_run_id" => source.id, "reason" => "inventory_unavailable")
    expect(notice.description).to include("owning", source.id.to_s)
    entries = Inbox::Queue.call(user: project.created_by, project:, kind: "action_required")
    expect(entries.map(&:id)).to include("action_required:#{notice.id}")
    expect(source.reload.observable_main_agent_work?).to be(true)
  end

  it "keeps retained uncommitted work with the producer and names the missing recovery capability" do
    allow(backend).to receive(:get_volume).and_return(double)

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("source_run_id" => source.id, "reason" => "workspace_present")
    expect(notice.description).to include("workspace continuation")
  end

  it "preserves a pushed branch without a PR and reports publication recovery" do
    allow(github).to receive(:matching_refs).and_return([ double(ref: "refs/heads/#{source.branch_name}") ])

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("reason" => "branch_present")
    expect(notice.description).to include("publication", source.branch_name)
    expect(source.reload.status).to eq("timeout")
  end

  it "does not let a stale failure with no execution or artifacts own recovery" do
    create(:agent_run, :failed, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
      iterations: 0, runners_attempted: [], created_at: source.created_at - 1.day)

    expect(sweep.size).to eq(1)
  end

  it "retains an older producer as a visible owner instead of silently retrying" do
    older = create(:agent_run, :failed, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
      created_at: source.created_at - 1.day, result_commit_sha: "a" * 40)

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("reason" => "prior_producer", "owner_run_id" => older.id)
    expect(older.reload.result_commit_sha).to eq("a" * 40)
  end

  it "does not retry an old failure after a newer successful implementation" do
    create(:agent_run, :completed, :automatic, project:, issue:, goal: "create_pr", auto_pick: true)

    expect(sweep).to be_empty
    expect(issue.agent_runs.count).to eq(2)
  end

  it "does not interpret an unresolvable owning backend as an absent workspace" do
    source.update!(container_host: "unavailable-daemon")

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("reason" => "inventory_unavailable")
  end


  it "keeps repeated hold observations idempotent" do
    allow(backend).to receive(:get_volume).and_return(double)

    2.times { expect(sweep).to be_empty }

    expect(Notification.where(subject: issue, source: "produced_work_reconciliation").count).to eq(1)
    expect(OrchestrationDecision.where(agent_run: source, actor: "produced_work_reconciliation").count).to eq(1)
  end

  it "retains the issue-owned backoff before admitting recovery" do
    source.update!(completed_at: Time.current)

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("reason" => "retry_backoff")
  end

  it "reports an exact branch PR as delivered work awaiting recovery, not accepted closure" do
    repository = double(id: project.github_id, full_name: project.full_name)
    pr = double(number: 634, html_url: "https://github.com/#{project.full_name}/pull/634",
      head: double(ref: source.branch_name, sha: "a" * 40, repo: repository),
      base: double(repo: repository), draft: true)
    allow(github).to receive(:pull_requests).and_return([ pr ])

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("reason" => "pull_request_present", "recovery_kind" => "pr_post_processing")
    expect(notice.metadata.fetch("artifacts").fetch("pull_requests")).to include(hash_including("number" => 634, "head_sha" => "a" * 40))
    expect(source.reload.status).to eq("timeout")
    expect(issue.reload.paid_state).to eq("failed")
  end

  it "preserves the exact recorded revision without probing for replacement work" do
    source.update!(result_commit_sha: "a" * 40)

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata.fetch("artifacts")).to include("result_commit_sha" => "a" * 40)
    expect(notice.metadata).to include("reason" => "recorded_work", "recovery_kind" => "publication")
    expect(backend).not_to have_received(:get_volume)
  end

  it "clears the old Inbox hold when a newer implementation owns the issue" do
    allow(backend).to receive(:get_volume).and_return(double)
    expect(sweep).to be_empty
    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    owner = create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: true)

    expect(sweep).to be_empty

    expect(notice.reload.resolved_at).to be_present
    expect(owner.reload.status).to eq("queued")
    expect(source.reload.status).to eq("timeout")
  end

  it "uses authoritative absence even when the retention reservation has not expired" do
    source.update!(container_retained_until: 1.hour.from_now)

    expect(sweep.size).to eq(1)
    expect(source.reload.container_retained_until).to be_future
  end

  it "checks a stale recorded container on the owning daemon before recovery" do
    source.update!(container_id: "removed-container")
    expect(backend).to receive(:get_container).with("removed-container").and_raise(Docker::Error::NotFoundError)

    expect(sweep.size).to eq(1)
    expect(source.reload.container_id).to eq("removed-container")
  end

  it "can verify a configured remote owning daemon without falling back to local inventory" do
    source.update!(container_host: "worker-1")
    remote = Containers::Backends::RemoteDocker.new(host: "worker-1", identifier: "worker-1",
      tls_config: { client_cert: "fixture-cert", client_key: "fixture-key", ssl_ca_file: "fixture-ca" })
    allow(Containers).to receive(:backend_for).with("worker-1").and_return(remote)
    expect(remote).to receive(:get_volume).with("paid-workspace-#{source.id}", host: "worker-1")
      .and_raise(Docker::Error::NotFoundError)

    expect(sweep.size).to eq(1)
    expect(backend).not_to have_received(:get_volume)
  end

  it "reports incomplete PR inventory as unavailable" do
    pr = double(head: double(ref: source.branch_name, repo: double(id: project.github_id)), base: nil)
    allow(github).to receive(:pull_requests).and_return([ pr ])

    expect(sweep).to be_empty

    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation")
    expect(notice.metadata).to include("reason" => "inventory_unavailable")
  end

  it "checks the recorded branch, PR history and canonical workspace" do
    expect(github).to receive(:matching_refs).with(project.full_name, "heads/#{source.branch_name}",
      headers: { "Cache-Control" => "no-cache" }).and_return([])
    expect(github).to receive(:pull_requests).with(project.full_name, state: "all",
      head: "#{project.full_name.split('/').first}:#{source.branch_name}",
      headers: { "Cache-Control" => "no-cache" }).and_return([])
    expect(backend).to receive(:get_volume).with("paid-workspace-#{source.id}", host: "local")
      .and_raise(Docker::Error::NotFoundError)
    expect(sweep.size).to eq(1)
  end

  it "keeps the hold when a branch, PR or workspace exists or inspection fails" do
    allow(github).to receive(:matching_refs).and_return([ double(ref: "refs/heads/#{source.branch_name}") ])
    expect(sweep).to be_empty
    allow(github).to receive(:matching_refs).and_return([])
    allow(github).to receive(:pull_requests).and_return([ double ])
    expect(sweep).to be_empty
    allow(github).to receive(:pull_requests).and_return([])
    allow(backend).to receive(:get_volume).and_return(double)
    expect(sweep).to be_empty
    allow(backend).to receive(:get_volume).and_raise(Docker::Error::DockerError)
    expect(sweep).to be_empty
  end

  it "refuses a changed source between inspection and the locked claim" do
    allow(github).to receive(:pull_requests) do
      source.update!(result_commit_sha: "a" * 40)
      []
    end
    expect(sweep).to be_empty
  end

  it "cancels a queued recovery if the branch appears" do
    run = sweep.fetch(0)
    allow(github).to receive(:matching_refs).and_return([ double(ref: "refs/heads/#{source.branch_name}") ])
    expect(AgentRuns::RecheckIssueEligibility.call(run, after_claim: true)).to be(true)
    expect(run.reload.status).to eq("cancelled")
    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation", resolved_at: nil)
    expect(notice.metadata).to include("reason" => "branch_present", "owner_run_id" => run.id)
  end

  it "checks remote evidence only once at dispatch and defers an unavailable inspection" do
    run = sweep.fetch(0)
    allow(github).to receive(:matching_refs).and_raise(GithubClient::Error)
    expect(AgentRuns::RecheckIssueEligibility.call(run)).to be(false)
    claimed = AgentRun.claim_next_queued_run(target_id: run.id)
    allow(claimed.project).to receive(:client).and_return(github)
    expect(AgentRuns::RecheckIssueEligibility.call(claimed, after_claim: true)).to be(true)
    expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
    notice = Notification.find_by!(subject: issue, source: "produced_work_reconciliation", resolved_at: nil)
    expect(notice.metadata).to include("reason" => "inventory_unavailable", "owner_run_id" => run.id)
    expect(github).to have_received(:matching_refs).twice
    allow(github).to receive(:matching_refs).and_return([])
    claimed = AgentRun.claim_next_queued_run(target_id: run.id)
    allow(claimed.project).to receive(:client).and_return(github)
    expect(AgentRuns::RecheckIssueEligibility.call(claimed, after_claim: true)).to be(false)
  end

  it "probes the retained pool volume even after its retention deadline" do
    source.update!(external_metadata: { "failed_workspace_retention" => {
      "host" => "local", "workspace_volume" => "paid-pool-123", "execution_started_at" => source.started_at.utc.iso8601(6)
    } })
    allow(backend).to receive(:get_volume).with("paid-pool-123", host: "local").and_return(double)
    expect(sweep).to be_empty
  end

  it "distinguishes a similarly named branch from the recorded branch" do
    allow(github).to receive(:matching_refs).and_return([ double(ref: "refs/heads/#{source.branch_name}-other") ])
    expect(sweep.size).to eq(1)
  end

  it "does not accept an incomplete branch response as proof of absence" do
    allow(github).to receive(:matching_refs).and_return(nil)
    expect(sweep).to be_empty
  end

  it "honors exhaustion of a manual retry allowance" do
    source.update!(trigger_type: "manual", auto_pick: false,
      external_metadata: { "manual_retry_attempt" => AgentRun::MAX_MANUAL_RETRY_ATTEMPTS })
    expect(sweep).to be_empty
  end

  it "refuses a source whose branch changes after admission" do
    run = sweep.fetch(0)
    source.update!(branch_name: "paid/different-branch")
    expect(AgentRuns::RecheckIssueEligibility.call(run, after_claim: true)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "does not bypass a newer hold or a late result at dispatch" do
    run = sweep.fetch(0)
    allow(github).to receive(:pull_requests) do
      source.update!(result_commit_sha: "a" * 40)
      []
    end
    expect(AgentRuns::RecheckIssueEligibility.call(run, after_claim: true)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "preserves guardrail, budget and recorded commit stops" do
    source.update!(guardrail_violation_type: "time_limit")
    expect(sweep).to be_empty
    source.update!(guardrail_violation_type: nil)
    allow(CostBudgets::Check).to receive(:call).and_return(allowed: false)
    expect(sweep).to be_empty
    allow(CostBudgets::Check).to receive(:call).and_return(allowed: true)
    source.update!(unpublished_result_commit_sha: "b" * 40)
    expect(sweep).to be_empty
  end

  it "honors an earlier guardrail stop even after the original run was retried" do
    create(:agent_run, :failed, project:, issue:, goal: "create_pr", status: "retried",
      guardrail_violation_type: "time_limit", created_at: source.created_at - 1.day)
    expect(sweep).to be_empty
  end

  it "respects a newly paused project and a competing owner" do
    allow(github).to receive(:pull_requests) do
      project.update!(paused: true)
      []
    end
    expect(sweep).to be_empty
    project.update!(paused: false)
    allow(github).to receive(:pull_requests) do
      create(:agent_run, :queued, project:, issue:, goal: "analyze_issue")
      []
    end
    expect(sweep).to be_empty
  end

  it "refuses incomplete evidence and a mismatched repository identity" do
    allow(github).to receive(:repository).and_return(double(id: project.github_id + 1, full_name: project.full_name))
    expect(sweep).to be_empty
    allow(github).to receive(:repository).and_return(double(id: project.github_id, full_name: project.full_name))
    allow(github).to receive(:matching_refs).and_raise(GithubClient::NotFoundError)
    expect(sweep).to be_empty
  end

  it "preserves a retained workspace even without a result commit" do
    source.update!(container_retained_until: 1.hour.from_now)
    allow(backend).to receive(:get_volume).and_return(double)
    expect(sweep).to be_empty
  end
end
