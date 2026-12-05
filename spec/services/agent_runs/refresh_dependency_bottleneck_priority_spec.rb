# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::RefreshDependencyBottleneckPriority do # @spec QUEUE-TIER-011
  it "promotes a fresh prerequisite ahead of recurring PR work without changing its identity" do
    project = create(:project)
    prerequisite = create(:issue, project:)
    dependent = create(:issue, project:)
    IssueDependency.create!(issue: dependent, depends_on_issue: prerequisite)
    create(:issue, project:, is_pull_request: true, github_state: "open", parent_issue: dependent)
    bottleneck = create(:agent_run, :queued, :automatic, project:, issue: prerequisite, goal: "create_pr", auto_pick: true)
    review = create(:agent_run, :queued, :automatic, :review_goal, project:, source_pull_request_number: 42)
    original = bottleneck.attributes.slice("trigger_type", "initiating_user_id", "queue_entered_at", "continuation_request_id")

    described_class.call

    expect(bottleneck.reload.dependency_bottleneck_priority_requested_at).to be_present
    expect(bottleneck.attributes.slice(*original.keys)).to eq(original)
    expect(AgentRun.next_queued_run).to eq(bottleneck)
    expect(review.reload.queue_priority_tier).to start_with("pr_")
  end

  it "clears the marker when the synchronized delivery evidence is stale" do
    project = create(:project)
    prerequisite = create(:issue, project:)
    dependent = create(:issue, project:)
    IssueDependency.create!(issue: dependent, depends_on_issue: prerequisite)
    pull_request = create(:issue, project:, is_pull_request: true, github_state: "open", parent_issue: dependent)
    bottleneck = create(:agent_run, :queued, :automatic, project:, issue: prerequisite, goal: "create_pr", auto_pick: true)

    described_class.call
    pull_request.update!(github_state: "closed")
    described_class.call

    expect(bottleneck.reload.dependency_bottleneck_priority_requested_at).to be_nil
  end

  it "does not promote unrelated work or cross-project dependency facts" do
    project = create(:project)
    other_project = create(:project)
    issue = create(:issue, project:)
    unrelated = create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: true)
    foreign_issue = create(:issue, project: other_project)
    create(:issue, project: other_project, is_pull_request: true, github_state: "open", parent_issue: foreign_issue)

    described_class.call

    expect(unrelated.reload.dependency_bottleneck_priority_requested_at).to be_nil
  end

  it "does not treat a child issue's parent reference as a delivery prerequisite" do
    project = create(:project)
    parent_issue = create(:issue, project:)
    child_issue = create(:issue, project:, parent_issue: parent_issue)
    IssueDependency.create!(issue: child_issue, depends_on_issue: parent_issue)
    create(:issue, project:, is_pull_request: true, github_state: "open", parent_issue: child_issue)
    parent_run = create(:agent_run, :queued, :automatic, project:, issue: parent_issue, goal: "create_pr", auto_pick: true)

    described_class.call

    expect(parent_run.reload.dependency_bottleneck_priority_requested_at).to be_nil
  end

  it "promotes every queued prerequisite in a shared delivery graph" do
    project = create(:project)
    first_prerequisite = create(:issue, project:)
    second_prerequisite = create(:issue, project:)
    shared_dependent = create(:issue, project:)
    delivery_issue = create(:issue, project:)
    IssueDependency.create!(issue: shared_dependent, depends_on_issue: first_prerequisite)
    IssueDependency.create!(issue: shared_dependent, depends_on_issue: second_prerequisite)
    IssueDependency.create!(issue: delivery_issue, depends_on_issue: shared_dependent)
    create(:issue, project:, is_pull_request: true, github_state: "open", parent_issue: delivery_issue)
    runs = [ first_prerequisite, second_prerequisite, shared_dependent ].map do |issue|
      create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: true)
    end

    described_class.call

    expect(runs.map { |run| run.reload.dependency_bottleneck_priority_requested_at }).to all(be_present)
  end

  it "uses a fixed query count as the number of candidate projects grows" do
    create_delivery_graph
    single_project_queries = count_queries { described_class.call }
    3.times { create_delivery_graph }

    expect(count_queries { described_class.call }).to eq(single_project_queries)
  end

  context "when deleting the source issue nullifies a marked run" do
    let(:project) { create(:project) }
    let(:source_issue) { create(:issue, project:) }
    let(:orphaned_run) do
      create(:agent_run, :queued, :automatic, project:, issue: source_issue, goal: "create_pr", auto_pick: true,
        dependency_bottleneck_priority_requested_at: 1.minute.ago)
    end

    before do
      orphaned_run
      source_issue.destroy!
      orphaned_run.reload
    end

    it "does not expose a bottleneck tier without a source issue" do
      expect(orphaned_run.issue_id).to be_nil
      expect(orphaned_run).not_to be_dependency_bottleneck_priority
      expect(orphaned_run.queue_priority_tier).to eq(:auto_pick)
    end

    it "does not dequeue the orphan ahead of ordinary PR work" do
      review = create(:agent_run, :queued, :automatic, :review_goal, project:, source_pull_request_number: 42)

      expect(AgentRun.next_queued_run).to eq(review)
    end

    it "clears the stale marker even when no candidates remain" do
      original = orphaned_run.attributes.slice("trigger_type", "initiating_user_id", "queue_entered_at",
        "continuation_request_id", "authority_grants")

      described_class.call

      expect(orphaned_run.reload.dependency_bottleneck_priority_requested_at).to be_nil
      expect(orphaned_run.attributes.slice(*original.keys)).to eq(original)
    end
  end

  def create_delivery_graph
    project = create(:project)
    prerequisite = create(:issue, project:)
    dependent = create(:issue, project:)
    IssueDependency.create!(issue: dependent, depends_on_issue: prerequisite)
    create(:issue, project:, is_pull_request: true, github_state: "open", parent_issue: dependent)
    create(:agent_run, :queued, :automatic, project:, issue: prerequisite, goal: "create_pr", auto_pick: true)
  end
end
