# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::ScanPaidPrsActivity do
  self.use_transactional_tests = false

  # @spec PR-ESCALATION-033
  it "consumes one escalated draft transition when scans race" do
    project = create(:project, allowed_github_usernames: [ "owner" ])
    head_sha = "a" * 40
    issue = create(:issue, :pull_request,
      project:,
      github_number: 42,
      pr_review_phase: "escalated",
      pr_escalation_started_at: 1.minute.ago,
      pr_escalation_head_sha: head_sha,
      last_pr_scan_at: 2.minutes.ago,
      last_scanned_head_sha: head_sha,
      labels: [])
    results = concurrently_restart(project:, issue:, head_sha:)

    expect(results).to contain_exactly(true, false)
    expect(issue.reload.pr_review_phase).to eq("restarted")
  ensure
    project&.account&.destroy!
  end

  private

  def concurrently_restart(project:, issue:, head_sha:)
    ready = Queue.new
    start = Queue.new
    provider = timeline_provider(ready, start)
    allow(Automation::Signals::ProviderContext).to receive(:for)
      .and_return(provider_context(project, provider))
    threads = 2.times.map { restart_thread(project, issue, head_sha) }
    2.times { raise "Concurrent PR scans did not become ready" unless ready.pop(timeout: 10) }
    2.times { start << true }
    threads.map do |thread|
      raise "Concurrent PR scan timed out" unless thread.join(10)

      thread.value
    end
  ensure
    threads&.each { |thread| thread.kill.join if thread.alive? }
  end

  def timeline_provider(ready, start)
    calls = 0
    mutex = Mutex.new
    instance_double(Automation::Providers::WorkItemProvider).tap do |provider|
      allow(provider).to receive(:fetch_issue_timeline) do
        initial_call = mutex.synchronize { calls += 1 } <= 2
        ready << true if initial_call
        start.pop if initial_call
        [ draft_transition ]
      end
    end
  end

  def provider_context(project, timeline_provider)
    instance_double(Automation::Signals::ProviderContext,
      project:,
      repo: project.full_name,
      work_item_provider: timeline_provider)
  end

  def restart_thread(project, issue, head_sha)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantContext.with(Account.find(project.account_id)) do
          activity = described_class.new
          activity.send(:maybe_restart_draft,
            Project.find(project.id), Issue.find(issue.id),
            OpenStruct.new(draft: true, head: OpenStruct.new(sha: head_sha)))
        end
      end
    end
  end

  def draft_transition
    Automation::Providers::Data::TimelineEvent.new(
      event: :converted_to_draft,
      actor_login: "owner",
      label_name: nil,
      created_at: Time.current,
      raw: {}
    )
  end
end
