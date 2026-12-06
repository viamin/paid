# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::StalledCloseouts do # @spec PARTIAL-CLOSEOUT-002
  let(:account) { create(:account) }
  let(:project) do
    create(
      :project,
      account: account,
      auto_pick_enabled: true,
      active: true,
      auto_merge_mode: "all",
      owner_reviewer_login: "viamin",
      owner: "acme",
      repo: "alpha"
    )
  end
  let(:issue) do
    create(:issue, project: project, github_state: "open", paid_state: "in_progress")
  end

  def merged_pr_row(number:, html_url: nil, **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: number,
      github_state: "closed",
      pr_review_phase: "merged",
      github_html_url: html_url,
      **attrs
    )
  end

  def completed_create_pr_run(number:, url:)
    create(
      :agent_run,
      :completed,
      project: project,
      issue: issue,
      goal: "create_pr",
      pull_request_number: number,
      pull_request_url: url
    )
  end

  describe ".pairs_for" do
    # @spec OPERATOR-INBOX-016
    it "scans projects without closeout evidence in one query" do
      projects = [ project, create(:project, account: account), create(:project, account: account) ]
      queries = []
      subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        expect(described_class.call(projects)).to be_empty
      end

      expect(queries.grep(/SELECT .*FROM "issues"/)).to have_attributes(size: 1)
    end

    it "keeps a stall held by an open native child in the lane with its exact reason" do # @spec PARTIAL-CLOSEOUT-030
      merged_pr_row(number: 12, parent_issue_id: issue.id)
      create(
        :issue,
        project: project,
        github_state: "open",
        paid_state: "in_progress",
        parent_issue_id: issue.id,
        github_number: 55
      )

      pairs = described_class.pairs_for(project)

      expect(pairs.map { |pair| pair.issue.id }).to contain_exactly(issue.id)
      expect(pairs.first.status.reason).to include("#55")
      expect(pairs.first.status.blockers.first.recovery).to include("Do not close")
    end

    it "builds partial-closeout eligibility inputs once per project" do # @spec PARTIAL-CLOSEOUT-002 PARTIAL-CLOSEOUT-004
      merged_pr_row(number: 13, parent_issue_id: issue.id)
      other_issue = create(:issue, project: project, github_state: "open", paid_state: "in_progress")
      merged_pr_row(number: 14, parent_issue_id: other_issue.id)
      queries = []
      subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        expect(described_class.pairs_for(project).map { |pair| pair.issue.id }).to contain_exactly(issue.id, other_issue.id)
      end

      expect(queries.grep(/FROM "notifications"/)).to have_attributes(size: 2)
    end
  end

  describe ".candidate?" do
    # @spec TEST-SUITE-027, PARTIAL-CLOSEOUT-037
    it "excludes an open continuation until it is consumed" do
      issue.update!(no_code_required_at: Time.current)
      continuation = create(:issue_continuation_request, issue: issue)

      expect(described_class.candidate?(issue)).to be(false)

      continuation.consume!(run_status: "completed")

      expect(described_class.candidate?(issue)).to be(true)
    end

    # @spec TEST-SUITE-027, PARTIAL-CLOSEOUT-037
    it "excludes an issue with a queued run until the run finishes" do
      issue.update!(no_code_required_at: Time.current)
      run = create(:agent_run, project: project, issue: issue, goal: "analyze_issue")

      expect(described_class.candidate?(issue)).to be(false)

      run.update!(status: "completed", completed_at: Time.current)

      expect(described_class.candidate?(issue)).to be(true)
    end

    # @spec TEST-SUITE-027, PARTIAL-CLOSEOUT-037
    it "keeps closed issues out even when they have no-code evidence" do
      issue.update!(no_code_required_at: Time.current, github_state: "closed")

      expect(described_class.candidate?(issue)).to be(false)
    end

    it "checks only the named issue against the cheap candidate prefilter" do # @spec PARTIAL-CLOSEOUT-037
      merged_pr_row(number: 13, parent_issue_id: issue.id)
      other_issue = create(:issue, project: project, github_state: "open", paid_state: "in_progress")
      merged_pr_row(number: 14, parent_issue_id: other_issue.id)
      queries = capture_query_payloads { expect(described_class.candidate?(issue)).to be(true) }

      candidate_query = queries.find { |query| query[:sql].include?("merged_prs") }
      expect(candidate_query.fetch(:sql)).to match(/"issues"\."id" = \$\d+/)
      issue_ids = candidate_query.fetch(:binds).select { |bind| bind.respond_to?(:name) && bind.name == "id" }.map(&:value_for_database)
      expect(issue_ids).to eq([ issue.id ])
    end
  end

  describe ".candidates_for" do
    # @spec PARTIAL-CLOSEOUT-068
    it "includes run evidence across requested projects without admitting another project" do
      merged_pr_row(number: 91, html_url: "https://github.com/acme/alpha/pull/91")
      completed_create_pr_run(number: 91, url: "https://github.com/acme/alpha/pull/91")
      other_project = create(:project, account: account)
      other_issue = create(:issue, project: other_project, no_code_required_at: Time.current)
      excluded_issue = create(:issue, no_code_required_at: Time.current)

      expect(described_class.candidates_for([ project, other_project ]).pluck(:id))
        .to contain_exactly(issue.id, other_issue.id)
      expect(described_class.candidates_for(project).pluck(:id)).not_to include(excluded_issue.id, other_issue.id)
    end

    it "matches a parent-linked merged PR via the parent_issue_id prefilter" do
      create(
        :issue,
        :pull_request,
        project: project,
        github_number: 12,
        github_state: "closed",
        pr_review_phase: "merged",
        parent_issue_id: issue.id
      )

      candidate_ids = described_class.candidates_for(project).pluck(:id)

      expect(candidate_ids).to include(issue.id)
    end

    it "matches an agent_run to its own merged PR via URL correlation (not the colliding upstream PR)" do
      # Two PR rows share number 33 in the same project: the local fork PR
      # that the run produced (now merged) and an upstream-synced PR (also
      # merged). The run's URL must pick the fork PR — without the URL
      # correlation the join would surface the upstream PR instead.
      merged_pr_row(number: 33, html_url: "https://github.com/acme/alpha/pull/33")
      completed_create_pr_run(number: 33, url: "https://github.com/acme/alpha/pull/33")
      merged_pr_row(number: 33,
        source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
        html_url: "https://github.com/upstream/repo/pull/33")

      candidate_ids = described_class.candidates_for(project).pluck(:id)

      expect(candidate_ids).to include(issue.id)
    end

    it "matches an agent_run via the null-URL fallback when the PR row has no github_html_url yet" do
      merged_pr_row(number: 44)
      completed_create_pr_run(number: 44, url: "https://github.com/acme/alpha/pull/44")

      candidate_ids = described_class.candidates_for(project).pluck(:id)

      expect(candidate_ids).to include(issue.id)
    end

    it "does not match an agent_run against an upstream-synced PR whose URL is different (#4130 review)" do
      # The exact hazard called out in #4130's review: an agent_run on the
      # project's own fork matches only that fork's PR (via the URL fallback);
      # a number-colliding merged upstream PR must not be treated as terminal
      # evidence for the source issue.
      merged_pr_row(number: 42,
        source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
        html_url: "https://github.com/upstream/repo/pull/42")
      completed_create_pr_run(number: 42, url: "https://github.com/acme/alpha/pull/42")

      candidate_ids = described_class.candidates_for(project).pluck(:id)

      expect(candidate_ids).not_to include(issue.id)
    end

    it "matches an agent_run against a merged upstream PR when the run produced that upstream URL" do
      # Symmetric to the previous test: a run whose pull_request_url targets
      # the upstream repo matches the upstream-synced PR row, so legitimate
      # upstream PRs are not under-counted.
      merged_pr_row(number: 45,
        source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
        html_url: "https://github.com/upstream/repo/pull/45")
      completed_create_pr_run(number: 45, url: "https://github.com/upstream/repo/pull/45")

      candidate_ids = described_class.candidates_for(project).pluck(:id)

      expect(candidate_ids).to include(issue.id)
    end
  end
end
