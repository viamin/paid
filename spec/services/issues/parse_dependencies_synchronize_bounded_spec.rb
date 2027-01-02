# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::ParseDependencies do
  include_context "with stable project"
  let(:target) { create(:issue, project:) }
  let(:issue) { create(:issue, project:, body: bounded("Acceptance of ##{target.github_number}")) }

  def bounded(*lines)
    ([ "<!-- paid:dependencies:start -->" ] + lines.map { |line| "- #{line}" } + [ "<!-- paid:dependencies:end -->" ]).join("\n")
  end

  # @spec DEPENDENCY-DECLARATIONS-005, DEPENDENCY-DECLARATIONS-014
  it "persists only the authoritative block and retains declaration provenance" do
    issue.update!(body: "Depends on #999999\n#{issue.body}\nFound during #999998")

    described_class.call(issue:)

    edge = issue.issue_dependencies.sole
    expect(edge.depends_on_issue).to eq(target)
    expect(edge.declaration_source).to eq("issue_body")
    expect(issue.ready_to_work?).to be(false)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "keeps persisted blockers when an existing item has no migrated block" do
    described_class.call(issue:)
    before = issue.issue_dependencies.pluck(:id, :depends_on_issue_id)
    issue.update!(body: "Ordinary context without an authoritative declaration")

    expect { described_class.call(issue:) }.to raise_error(Issues::DependencyBlock::Invalid, /Backfill/)
    expect(issue.issue_dependencies.pluck(:id, :depends_on_issue_id)).to eq(before)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "synchronizes a bounded trusted comment declaration repeatedly without a body block" do
    issue.update!(body: "Ordinary context without an authoritative declaration")
    comment = bounded("Acceptance of ##{target.github_number}")

    described_class.call(issue:, comments: [ comment ])

    expect { described_class.call(issue:, comments: [ comment ]) }.not_to raise_error
    expect(issue.reload.issue_dependencies.sole.depends_on_issue).to eq(target)
    expect(issue.dependency_declaration_error).to be_nil
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "still requires a body backfill for prerequisites no bounded declaration names" do
    described_class.call(issue:)
    undeclared = create(:issue, project:)
    issue.issue_dependencies.create!(depends_on_issue: undeclared)
    issue.update!(body: "Ordinary context without an authoritative declaration")

    expect {
      described_class.call(issue:, comments: [ bounded("Acceptance of ##{target.github_number}") ])
    }.to raise_error(Issues::DependencyBlock::Invalid, /Backfill/)
    expect(issue.reload.issue_dependencies.pluck(:depends_on_issue_id)).to contain_exactly(target.id, undeclared.id)
  end

  # @spec DEPENDENCY-DECLARATIONS-014 OPERATOR-INBOX-010
  it "applies a bounded trusted comment removal without a body backfill" do
    described_class.call(issue:)
    issue.update!(body: "Ordinary context without an authoritative declaration")

    allow(Dashboard::CacheVersion).to receive(:bump).and_call_original
    described_class.call(issue:, comments: [ bounded("Remove dependency ##{target.github_number}") ])
    expect(Dashboard::CacheVersion).to have_received(:bump)
      .with(project.account, scope: Dashboard::CacheVersion::INBOX_SCOPE)

    expect(issue.reload.issue_dependencies).to be_empty
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "does not apply a valid prefix from a malformed block" do
    described_class.call(issue:)
    before = issue.issue_dependencies.pluck(:id, :depends_on_issue_id)
    issue.update!(body: "<!-- paid:dependencies:start -->\n- Acceptance of #999999")

    expect { described_class.call(issue:) }.to raise_error(Issues::DependencyBlock::Invalid)
    expect(issue.issue_dependencies.pluck(:id, :depends_on_issue_id)).to eq(before)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "removes previous declarations only with an explicit valid empty block" do
    described_class.call(issue:)
    issue.update!(body: bounded)

    described_class.call(issue:)

    expect(issue.issue_dependencies).to be_empty
    expect(issue.ready_to_work?).to be(true)
  end

  # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-014
  it "ignores historical comment directives but applies bounded removals" do
    described_class.call(issue:, comments: [ "Remove dependency ##{target.github_number}" ])
    expect(issue.issue_dependencies.pluck(:depends_on_issue_id)).to eq([ target.id ])

    described_class.call(issue:, comments: [ bounded("Remove dependency ##{target.github_number}") ])
    expect(issue.issue_dependencies).to be_empty
  end

  # @spec DEPENDENCY-DECLARATIONS-011, DEPENDENCY-DECLARATIONS-015
  it "does not mistake implementation wording for proof that a prerequisite is fulfilled" do
    issue.update!(body: bounded("Implementation of ##{target.github_number} — consumed API"))

    described_class.call(issue:)

    expect(issue.issue_dependencies.sole.depends_on_issue).to eq(target)
    expect(issue.ready_to_work?).to be(false)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "keeps a newly synchronized malformed issue out of readiness and automatic selection" do
    issue.update!(body: "<!-- paid:dependencies:start -->\n- Acceptance of #999999")

    expect { described_class.call(issue:) }.to raise_error(Issues::DependencyBlock::Invalid)

    expect(issue.reload.ready_to_work?).to be(false)
    expect(Issue.ready_for_work(project)).not_to include(issue)
    expect(issue.dependency_declaration_error).to include("end marker")
    expect(Issue.lifecycle_statuses([ issue ])).to include(issue.id => :blocked)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "retains a technical error for malformed trusted comments even when the body is valid" do
    issue.update!(body: bounded)
    comment = "<!-- paid:dependencies:start -->\n- Acceptance of #999999"

    expect { described_class.call(issue:, comments: [ comment ]) }.to raise_error(Issues::DependencyBlock::Invalid)

    expect(issue.reload.ready_to_work?).to be(false)
    expect(Issue.ready_for_work(project)).not_to include(issue)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "clears only its parse error after a complete corrected declaration is synchronized" do
    issue.update!(body: "<!-- paid:dependencies:start -->")
    expect { described_class.call(issue:) }.to raise_error(Issues::DependencyBlock::Invalid)
    issue.update!(body: bounded)

    described_class.call(issue:)

    expect(issue.reload.dependency_declaration_error).to be_nil
    expect(issue.ready_to_work?).to be(true)
    expect(Issue.ready_for_work(project)).to include(issue)
  end

  # @spec DEPENDENCY-DECLARATIONS-017
  it "preserves resolved edges and the wait when an older parse finishes late" do
    issue.update!(body: bounded)
    stale = described_class.new(issue:)
    issue.update!(body: bounded("Acceptance of ##{target.github_number}", "Implementation of #999999"))
    allow(DependencyBackfillJob).to receive(:perform_later)
    described_class.call(issue:)

    stale.call

    expect(issue.reload.dependencies).to contain_exactly(target)
    expect(issue.dependency_declaration_error).to include("#999999")
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "does not let a stale successful parser clear a newer source's technical error" do
    issue.update!(body: "<!-- paid:dependencies:start -->")
    expect { described_class.call(issue:) }.to raise_error(Issues::DependencyBlock::Invalid)
    issue.update!(body: bounded)
    stale = described_class.new(issue:)
    issue.update!(body: "<!-- paid:dependencies:start -->\n- Acceptance of #999999")

    stale.call

    expect(issue.reload.dependency_declaration_error).to be_present
    expect(issue.ready_to_work?).to be(false)
  end
end
