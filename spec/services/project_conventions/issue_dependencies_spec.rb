# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProjectConventions::IssueDependencies do
  def bounded_body(text)
    heading, declarations = text.split("\n\n", 2)
    "#{heading}\n\n#{described_class.block(lines: declarations.to_s.lines.map(&:strip))}"
  end

  let(:first_project) { create(:project) }
  let(:second_project) { create(:project) }
  let(:resolved) do
    {
      "depends_on_prefix" => "Requires",
      "blocked_by_prefix" => "Awaits",
      "heading" => "## Blockers"
    }
  end

  it "keeps project-specific headings with the required dependency vocabulary" do
    create(:project_convention_override,
      project: first_project,
      key: "issue_dependency_format",
      value: {
        "depends_on_prefix" => "Requires",
        "blocked_by_prefix" => "Awaits",
        "heading" => "## Blockers"
      })
    create(:project_convention_override,
      project: second_project,
      key: "issue_dependency_format",
      value: {
        "depends_on_prefix" => "Depends on",
        "blocked_by_prefix" => "Blocked by",
        "heading" => "## Dependencies"
      })

    expect(described_class.depends_on_line(project: first_project, github_number: 12)).to eq("Acceptance of #12")
    expect(described_class.depends_on_line(project: second_project, github_number: 34)).to eq("Acceptance of #34")
    expect(described_class.heading(project: first_project)).to eq("## Blockers")
    expect(described_class.heading(project: second_project)).to eq("## Dependencies")
  end

  it "uses a pre-resolved convention without querying again" do
    expect(ProjectConventions::Resolve).not_to receive(:call)

    expect(
      described_class.depends_on_line(project: first_project, github_number: 12, resolved:)
    ).to eq("Acceptance of #12")
    expect(
      described_class.blocked_by_line(project: first_project, repo: "acme/repo", github_number: 34, resolved:)
    ).to eq("Acceptance of acme/repo#34")
    expect(
      described_class.deployment_line(project: first_project, github_number: 12, resolved:)
    ).to eq("Deployment of #12")
    expect(
      described_class.deployment_line(project: first_project, repo: "acme/repo", github_number: 34, resolved:)
    ).to eq("Deployment of acme/repo#34")
    expect(described_class.heading(project: first_project, resolved:)).to eq("## Blockers")
  end

  # @spec DEPENDENCY-DECLARATIONS-013
  it "does not append a qualified declaration with equivalent repository casing" do
    body = bounded_body("## Blockers\n\n- Acceptance of viamin/crystalball#34")

    result = described_class.append_dependency_lines(
      project: first_project,
      dependency_references: [ [ 34, "ViAmin/CrystalBall" ] ],
      body:,
      resolved:
    )

    expect(result).to eq(body)
  end

  # @spec DEPENDENCY-DECLARATIONS-013
  it "normalizes qualified repository casing when appending a declaration" do
    result = described_class.append_dependency_lines(
      project: first_project,
      dependency_references: [ [ 34, "ViAmin/CrystalBall" ] ],
      body: "",
      resolved:
    )

    expect(result).to eq(bounded_body("## Blockers\n\n- Acceptance of viamin/crystalball#34"))
  end

  # @spec DEPENDENCY-DECLARATIONS-013
  it "retains a local declaration when there is no provenance that it was superseded" do
    result = described_class.append_dependency_lines(
      project: first_project,
      dependency_references: [ [ 34, "viamin/crystalball" ] ],
      body: bounded_body("## Blockers\n\n- Acceptance of #34"),
      resolved:
    )

    expect(result).to eq(bounded_body("## Blockers\n\n- Acceptance of #34\n- Acceptance of viamin/crystalball#34"))
  end

  # @spec DEPENDENCY-DECLARATIONS-013
  it "keeps a generated local declaration when the persisted targets include it" do
    result = described_class.append_dependency_lines(
      project: first_project,
      github_numbers: [ 34 ],
      dependency_references: [ [ 34, "viamin/crystalball" ] ],
      body: bounded_body("## Blockers\n\n- Acceptance of #34"),
      resolved:
    )

    expect(result).to include("- Acceptance of #34", "- Acceptance of viamin/crystalball#34")
  end

  # @spec DEPENDENCY-DECLARATIONS-013
  [ false, true ].each do |requires_deployment|
    it "preserves an unproven local declaration with deployment=#{requires_deployment}" do
      local_line = requires_deployment ? "- Deployment of #34" : "- Acceptance of #34"
      body = bounded_body("## Blockers\n\n#{local_line}")

      result = described_class.append_dependency_lines(project: first_project,
        dependency_references: [ [ 34, "other/repo" ] ], body:, resolved:)

      expect(result).to include(local_line, "- Acceptance of other/repo#34")
      expect(described_class.append_dependency_lines(project: first_project,
        dependency_references: [ [ 34, "other/repo" ] ], body: result, resolved:)).to eq(result)
    end
  end

  # @spec DEPENDENCY-DECLARATIONS-013
  it "inserts missing declarations without rewriting surrounding live bytes" do
    body = "Préface\n\n#{bounded_body("## Blockers\n\n- Acceptance of #34")}\n\n## Notes\n\n  Human indentation"

    result = described_class.append_dependency_lines(project: first_project,
      dependency_references: [ [ 35, "other/repo" ] ], body:, resolved:)

    expect(result.sub("\n- Acceptance of other/repo#35", "")).to eq(body)
  end

  it "falls back to defaults when convention lookup hits an Active Record error" do
    error = ActiveRecord::StatementInvalid.new("db unavailable")

    allow(ProjectConventions::Resolve).to receive(:profile).and_raise(error)
    allow(Rails.logger).to receive(:warn)

    expect(described_class.depends_on_line(project: first_project, github_number: 12)).to eq("Acceptance of #12")
    expect(described_class.blocked_by_line(project: first_project, repo: "acme/repo", github_number: 34))
      .to eq("Acceptance of acme/repo#34")
    expect(described_class.heading(project: first_project)).to eq("## Dependencies")
    expect(Rails.logger).to have_received(:warn).with(
      message: "project_conventions.automation_profile_lookup_failed",
      project_id: first_project.id,
      error: "db unavailable"
    ).at_least(:once)
  end
end
