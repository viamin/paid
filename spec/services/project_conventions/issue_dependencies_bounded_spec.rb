# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require "set"
require_relative "../../../app/services/issues/dependency_block"
require_relative "../../../app/services/issues/parse_dependencies"
require_relative "../../../app/services/project_conventions/issue_dependencies"

RSpec.describe ProjectConventions::IssueDependencies, :no_db do
  let(:project) { Data.define(:issue_target_repository).new("viamin/paid") }
  let(:resolved) { { "heading" => "## Prerequisites", "depends_on_prefix" => "Depends on", "blocked_by_prefix" => "Blocked by" } }

  def bounded(*lines)
    ([ Issues::DependencyBlock::START_MARKER ] + lines + [ Issues::DependencyBlock::END_MARKER ]).join("\n")
  end

  # @spec DEPENDENCY-DECLARATIONS-015, DEPENDENCY-DECLARATIONS-016
  it "writes explicit default acceptance and selected implementation milestones" do
    expect(described_class.depends_on_line(project:, github_number: 41, resolved:)).to eq("Acceptance of #41")
    expect(described_class.depends_on_line(project:, github_number: 41, milestone: "implementation", resolved:)).to eq("Implementation of #41")
    expect(described_class.deployment_line(project:, github_number: 42, repo: "other/repo", resolved:)).to eq("Deployment of other/repo#42")
  end

  # @spec DEPENDENCY-DECLARATIONS-016
  it "does not let a reference outside the block suppress an intended declaration" do
    body = "Historical context: Depends on #41."
    result = described_class.append_dependency_lines(project:, github_numbers: [ 41 ], body:, resolved:)

    expect(result).to start_with(body)
    expect(result).to include(bounded("- Acceptance of #41"))
    expect(Issues::ParseDependencies.extract(body: result)).to eq([ { 41 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-016
  it "changes only the validated bounds and retains milestone and scope" do
    original = bounded("- Implementation of #41 — feedback APIs")
    body = "Before α\n#{original}\n## Acceptance\nKeep #99 visible.\n"
    result = described_class.append_dependency_lines(project:, github_numbers: [ 42 ], body:, resolved:)

    expect(result).to eq(body.sub(original, bounded("- Implementation of #41 — feedback APIs", "- Acceptance of #42")))
    expect(described_class.append_dependency_lines(project:, github_numbers: [ 42 ], body: result, resolved:)).to eq(result)
  end

  # @spec DEPENDENCY-DECLARATIONS-007, DEPENDENCY-DECLARATIONS-016
  it "does not edit a fenced example that precedes the actual block" do
    example = "```markdown\n#{bounded('- Acceptance of #10')}\n```\n"
    body = example + bounded("- Acceptance of #41")
    result = described_class.append_dependency_lines(project:, github_numbers: [ 42 ], body:, resolved:)

    expect(result).to start_with(example)
    expect(Issues::ParseDependencies.extract(body: result)).to eq([ { 41 => false, 42 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-013, DEPENDENCY-DECLARATIONS-016
  it "keeps an existing qualified same-repository binding instead of adding a local duplicate" do
    body = bounded("- Implementation of viamin/paid#41")

    expect(described_class.append_dependency_lines(project:, github_numbers: [ 41 ], body:, resolved:)).to eq(body)
  end

  # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-016
  it "upgrades an explicit deployment requirement without weakening an existing deployment" do
    body = bounded("- Implementation of owner/repo#41 — required service")
    result = described_class.append_dependency_lines(project:, dependency_references: [ [ 41, "owner/repo", true ] ], body:, resolved:)

    expect(result).to eq(bounded("- Deployment of owner/repo#41 — required service"))
    expect(described_class.append_dependency_lines(project:, dependency_references: [ [ 41, "owner/repo", false ] ], body: result, resolved:)).to eq(result)
  end

  # @spec DEPENDENCY-DECLARATIONS-014, DEPENDENCY-DECLARATIONS-016
  it "refuses to append to malformed bounds" do
    expect { described_class.append_dependency_lines(project:, github_numbers: [ 42 ], body: Issues::DependencyBlock::START_MARKER, resolved:) }
      .to raise_error(Issues::DependencyBlock::Invalid)
  end

  # @spec DEPENDENCY-DECLARATIONS-016
  it "removes the selected declaration without touching the same reference in context" do
    body = "History #41\n#{bounded('- Acceptance of #41', '- Implementation of #42')}\nNotes #41"
    result, diagnostic = described_class.remove_dependency(body:, references: [ "#41" ])

    expect(diagnostic).to be_nil
    expect(result).to start_with("History #41\n").and end_with("\nNotes #41")
    expect(Issues::ParseDependencies.extract(body: result)).to eq([ { 42 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-016
  it "refuses an ambiguous duplicate declaration" do
    body = bounded("- Acceptance of #41", "- Acceptance of #41")

    expect(described_class.remove_dependency(body:, references: [ "#41" ])).to eq([ nil, "ambiguous" ])
  end

  # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-016
  it "removes the last comment addition without clearing unrelated body dependencies" do
    comment, diagnostic = described_class.remove_dependency(body: bounded("- Acceptance of #42"), references: [ "#42" ], comment: true)

    expect(diagnostic).to be_nil
    expect(Issues::ParseDependencies.extract(body: bounded("- Acceptance of #41"), comments: [ comment ])).to eq([ { 41 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-015, DEPENDENCY-DECLARATIONS-016
  it "keeps old task indices conservative while rendering an explicit task milestone" do
    expect(described_class.task_dependency_line(project:, task: { dependencies: [ 0 ] }, index: 0, github_number: 41, resolved:)).to eq("Acceptance of #41")
    expect(described_class.task_dependency_line(project:, task: { dependencies: [ 0 ], dependency_milestones: { "0" => "implementation" } }, index: 0, github_number: 41, resolved:)).to eq("Implementation of #41")
    expect(described_class.task_dependency_line(project:, task: { dependencies: [ 0 ], dependency_milestones: { 0 => "acceptance" } }, index: 0, github_number: 41, resolved:)).to eq("Acceptance of #41")
  end

  # @spec DEPENDENCY-DECLARATIONS-015, DEPENDENCY-DECLARATIONS-016
  it "rejects unknown task milestones rather than silently weakening them" do
    expect { described_class.task_dependency_line(project:, task: { dependencies: [ 0 ], dependency_milestones: { "0" => "done" } }, index: 0, github_number: 41, resolved:) }
      .to raise_error(ArgumentError, /Unsupported dependency milestone/)
  end

  # @spec DEPENDENCY-DECLARATIONS-014, DEPENDENCY-DECLARATIONS-016
  it "refuses to hide generated prerequisites inside an unclosed code fence" do
    expect do
      described_class.append_dependency_lines(project:, github_numbers: [ 41 ], body: "```ruby\nexample", resolved:)
    end.to raise_error(Issues::DependencyBlock::Invalid, /code fence/)
  end

  # @spec DEPENDENCY-DECLARATIONS-016
  it "can update an existing authoritative block before an unfinished fenced note" do
    body = bounded("- Implementation of #41") + "\n```ruby\nunfinished"
    result = described_class.append_dependency_lines(project:, github_numbers: [ 42 ], body:, resolved:)

    expect(result).to end_with("\n```ruby\nunfinished")
    expect(Issues::ParseDependencies.extract(body: result)).to eq([ { 41 => false, 42 => false }, {} ])
  end
end
