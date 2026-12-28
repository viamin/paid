# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-013 AUTO-MERGE-015
RSpec.describe ConflictRepairs::ScopeEvidence do
  it "uses tree differences as the base-import range and exposes repair-side evidence only" do
    evidence = described_class.new(
      pre_run_tree: { "app/shared.rb" => "pre", "app/old.rb" => "old" },
      integration_base_tree: { "app/shared.rb" => "base", "app/new.rb" => "new" },
      result_tree: { "app/shared.rb" => "repair", "app/new.rb" => "new" },
      repair_comparison: { files: [ { filename: "app/shared.rb", patch: "@@ repair", status: "modified" } ] }
    )

    expect(evidence.base_import_paths).to contain_exactly("app/shared.rb", "app/old.rb", "app/new.rb")
    expect(evidence.verified_base_import_paths).to contain_exactly("app/new.rb")
    expect(evidence.prompt_variables[:result_inventory]).to eq(<<~INVENTORY.chomp)
      - app/old.rb [base-import-modified]
      - app/shared.rb [base-import-modified]
    INVENTORY
    expect(evidence.prompt_variables[:candidate_evidence]).to include("repair-side patch:\n@@ repair")
  end

  it "fails closed when an unverified inventory cannot fit the bound" do
    paths = Array.new(400) { |index| "app/#{'x' * 75}-#{index}.rb" }
    evidence = described_class.new(pre_run_tree: {}, integration_base_tree: {},
      result_tree: paths.to_h { |path| [ path, "blob" ] }, repair_comparison: { files: [] })

    expect(evidence.coverage_failure).to include("complete classification inventory")
  end

  it "does not fail an inventory composed only of verified base imports" do
    paths = Array.new(500) { |index| "docs/#{'x' * 75}-#{index}.md" }
    tree = paths.to_h { |path| [ path, "blob" ] }
    evidence = described_class.new(pre_run_tree: {}, integration_base_tree: tree, result_tree: tree,
      repair_comparison: { files: [] })

    expect(evidence.coverage_failure).to be_nil
    expect(evidence.prompt_variables[:result_inventory]).to include("no paths require classification")
  end

  it "accounts for a repair that changes only a file mode" do
    regular_file = { sha: "deploy-blob", mode: "100644" }
    executable_file = { sha: "deploy-blob", mode: "100755" }
    evidence = described_class.new(
      pre_run_tree: { "bin/deploy" => regular_file },
      integration_base_tree: { "bin/deploy" => regular_file },
      result_tree: { "bin/deploy" => executable_file },
      repair_comparison: { files: [ { filename: "bin/deploy", status: "modified" } ] }
    )

    expect(evidence.result_paths).to eq([ "bin/deploy" ])
    expect(evidence.verified_base_import_paths).to be_empty
    expect(evidence.prompt_variables[:result_inventory]).to eq("- bin/deploy [authored-candidate]")
  end
end
