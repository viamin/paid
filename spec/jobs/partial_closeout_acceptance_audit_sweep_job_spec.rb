# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseoutAcceptanceAuditSweepJob do
  let(:account) { create(:account) }
  let(:owner) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: owner, auto_pick_enabled: true) }

  # @spec PARTIAL-CLOSEOUT-037
  it "finds merged closeouts missed before PR merge and queues report-only audits" do
    issue = create(:issue, project:, github_state: "open", paid_state: "recommend_close")
    create(:issue, :pull_request, project:, parent_issue: issue, github_number: 12,
      github_state: "closed", pr_review_phase: "merged")

    described_class.perform_now

    expect(issue.agent_runs.pluck(:goal)).to eq([ "analyze_issue" ])
  end

  # @spec PARTIAL-CLOSEOUT-041
  it "resumes after a bounded candidate page in the same project" do
    stub_const("PartialCloseoutAcceptanceAuditSweepJob::ISSUE_BATCH_SIZE", 1)
    issues = 2.times.map do |index|
      issue = create(:issue, project:, github_state: "open", paid_state: "recommend_close")
      create(:issue, :pull_request, project:, parent_issue: issue, github_number: 20 + index,
        github_state: "closed", pr_review_phase: "merged")
      issue
    end
    continuations = []
    allow(described_class).to receive(:perform_later) { |**args| continuations << args }

    described_class.perform_now

    expect(issues.first.agent_runs.pluck(:goal)).to eq([ "analyze_issue" ])
    expect(issues.last.agent_runs).to be_empty
    expect(continuations).not_to be_empty

    described_class.perform_now(**continuations.shift)

    expect(issues.last.agent_runs.pluck(:goal)).to eq([ "analyze_issue" ])
  end

  context "when a delivery has several audit candidates" do
    let!(:issues) { create_closeouts(4) }
    let(:attempts) { [] }
    let(:continuations) { [] }
    let(:refused) { PartialCloseouts::AutoAudit::Result.new(agent_run: nil, code: :assessment_current) }

    before do
      allow(described_class).to receive(:perform_later) { |**arguments| continuations << arguments }
      allow(PartialCloseouts::AutoAudit).to receive(:call) do |issue:|
        attempts << issue.id
        refused
      end
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "yields before preparing another candidate's eligibility and diagnosis" do
      prepared = []
      diagnosed = []
      source = Automation::Strategies::AutoPick::DefaultCandidateSource
      allow(source).to receive(:partial_closeout_eligibility).and_wrap_original do |method, candidate_project, **arguments|
        prepared << arguments.fetch(:issue_ids)
        method.call(candidate_project, **arguments)
      end
      allow(Issues::CloseoutStatus).to receive(:call).and_wrap_original do |method, issue, **arguments|
        diagnosed << issue.id
        method.call(issue, **arguments)
      end

      described_class.perform_now

      expect(prepared).to eq([ [ issues.first.id ] ])
      expect(diagnosed).to eq([ issues.first.id ])
      expect(attempts).to eq([ issues.first.id ])
      expect(continuations.first).to include(after_issue_id: issues.first.id,
        through_issue_id: issues.last.id, enqueued_for_project: 0)
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "yields between slow refusals so unrelated due work precedes the next candidate" do
      travel_to Time.current do
        started = Time.current
        allow(PartialCloseouts::AutoAudit).to receive(:call) do |issue:|
          attempts << issue.id
          travel 1.minute
          refused
        end

        described_class.perform_now

        expect(attempts).to eq([ issues.first.id ])
        expect(Time.current - started).to eq(1.minute)
        expect(continuations.first).to include(project_id: project.id, after_issue_id: issues.first.id,
          through_project_id: project.id, through_issue_id: issues.last.id, enqueued_for_project: 0)
        attempts << :unrelated_due_work
        described_class.perform_now(**continuations.shift)

        expect(attempts).to eq([ issues.first.id, :unrelated_due_work, issues.second.id ])
      end
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "yields after an evaluation error and resumes beyond that candidate" do
      allow(PartialCloseouts::AutoAudit).to receive(:call) do |issue:|
        attempts << issue.id
        raise "candidate unavailable" if issue.id == issues.first.id

        refused
      end

      described_class.perform_now

      expect(attempts).to eq([ issues.first.id ])
      expect(continuations.first).to include(after_issue_id: issues.first.id, enqueued_for_project: 0)
      described_class.perform_now(**continuations.shift)
      expect(attempts).to eq(issues.first(2).map(&:id))
    end

    # @spec PARTIAL-CLOSEOUT-037 PARTIAL-CLOSEOUT-041
    it "carries the three-admission cap across separate deliveries" do
      admitted = PartialCloseouts::AutoAudit::Result.new(agent_run: instance_double(AgentRun), code: nil)
      allow(PartialCloseouts::AutoAudit).to receive(:call) do |issue:|
        attempts << issue.id
        admitted
      end
      deliveries = []
      arguments = {}
      5.times do
        before = attempts.size
        described_class.perform_now(**arguments)
        deliveries << attempts.size - before
        break if continuations.empty?

        arguments = continuations.shift
      end

      expect(deliveries).to eq([ 1, 1, 1 ])
      expect(attempts).to eq(issues.first(3).map(&:id))
      expect(continuations).to be_empty
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "does not evaluate another audit when the carried cap is already spent" do
      described_class.perform_now(project_id: project.id, after_issue_id: issues.first.id,
        through_project_id: project.id, through_issue_id: issues.last.id, enqueued_for_project: 3)

      expect(attempts).to be_empty
      expect(continuations).to be_empty
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "keeps the captured cycle end while yielding within full and partial pages" do
      stub_const("PartialCloseoutAcceptanceAuditSweepJob::ISSUE_BATCH_SIZE", 2)
      late_issue = nil
      allow(PartialCloseouts::AutoAudit).to receive(:call) do |issue:|
        attempts << issue.id
        late_issue ||= create_closeouts(1).first
        refused
      end
      arguments = {}
      6.times do
        described_class.perform_now(**arguments)
        break if continuations.empty?

        arguments = continuations.shift
        expect(arguments).to include(through_project_id: project.id, through_issue_id: issues.last.id)
      end

      expect(attempts).to eq(issues.map(&:id))
      expect(attempts).not_to include(late_issue.id)
      expect(continuations).to be_empty
    end

    # @spec PARTIAL-CLOSEOUT-041
    it "yields after non-stalled candidates and finishes at the captured end" do
      scanned = []
      allow(Issues::StalledCloseouts).to receive(:pairs_for) do |_candidate_project, candidates:|
        scanned.concat(candidates.map(&:id))
        []
      end
      arguments = {}
      (issues.size + 1).times do
        before = scanned.size
        described_class.perform_now(**arguments)
        expect(scanned.size - before).to be <= 1
        break if continuations.empty?

        arguments = continuations.shift
      end

      expect(scanned).to eq(issues.map(&:id))
      expect(attempts).to be_empty
      expect(continuations).to be_empty
    end

    # @spec PARTIAL-CLOSEOUT-037
    it "retains the project automation gate before evaluating candidates" do
      project.update!(auto_pick_enabled: false)

      described_class.perform_now

      expect(attempts).to be_empty
      expect(continuations).to be_empty
    end
  end

  def create_closeouts(count)
    Array.new(count) do
      issue = create(:issue, project:, github_state: "open", paid_state: "recommend_close")
      create(:issue, :pull_request, project:, parent_issue: issue,
        github_state: "closed", pr_review_phase: "merged")
      issue
    end
  end
end
