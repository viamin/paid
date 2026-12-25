# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-013 AUTO-MERGE-015
RSpec.describe ConflictRepairs::TreeComparison do
  it "keeps only paths changed by the repair while preserving repair-side patches" do
    result = described_class.call(
      pre_run_tree: { "app/existing.rb" => "pre", "docs/removed.md" => "removed" },
      result_tree: { "app/existing.rb" => "repair", "app/added.rb" => "added" },
      repair_comparison: { files: [
        { filename: "app/existing.rb", patch: "@@ repair" },
        { filename: "app/added.rb", patch: "@@ added" }
      ] }
    )

    expect(result).to eq(files: [
      { filename: "app/added.rb", sha: "added", status: "added", patch: "@@ added" },
      { filename: "app/existing.rb", sha: "repair", status: "modified", patch: "@@ repair" },
      { filename: "docs/removed.md", sha: nil, status: "removed" }
    ])
  end
end
