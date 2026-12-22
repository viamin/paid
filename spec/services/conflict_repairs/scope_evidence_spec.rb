# frozen_string_literal: true

require "spec_helper"
require "active_support/core_ext/object/blank"
require "active_support/inflector"
require_relative "../../../app/services/conflict_repairs/scope_evidence"

RSpec.describe ConflictRepairs::ScopeEvidence do
  def comparison(path:, patch:, sha:)
    { files: [ { filename: path, patch: patch, sha: sha, status: "modified" } ] }
  end

  # @spec AUTO-MERGE-013
  it "retains both comparison sides when result patches exhaust the entry budget" do
    evidence = described_class.new(
      base_comparison: comparison(path: "app/auth.rb", patch: "+imported-Codex\n" * 600, sha: "main"),
      result_comparison: comparison(path: "app/auth.rb", patch: "+result-with-imports\n" * 600, sha: "repair")
    )

    expect(evidence.coverage_failure).to be_nil
    text = evidence.prompt_variables.fetch(:candidate_evidence)
    expect(text).to include("+imported-Codex", "+result-with-imports")
    expect(text).not_to include("entry budget exhausted")
    expect(text.length).to be <= described_class::MAX_EVIDENCE_CHARS
  end

  # @spec AUTO-MERGE-013
  it "keeps both sides for every overlapping path in a large merge" do
    paths = Array.new(11) { |index| "app/component_#{index}.rb" }
    files = lambda do |side|
      paths.map { |path| { filename: path, patch: "+#{side}:#{path}\n" * 600, sha: "#{side}:#{path}" } }
    end
    evidence = described_class.new(base_comparison: { files: files.call("import") },
      result_comparison: { files: files.call("result") })

    expect(evidence.coverage_failure).to be_nil
    text = evidence.prompt_variables.fetch(:candidate_evidence)
    paths.each do |path|
      expect(text).to include("+import:#{path}", "+result:#{path}")
    end
    expect(text.length).to be <= described_class::MAX_EVIDENCE_CHARS
  end

  # @spec AUTO-MERGE-013
  it "fails unavailable when useful evidence for both sides cannot fit" do
    stub_const("ConflictRepairs::ScopeEvidence::MAX_EVIDENCE_CHARS", 600)
    evidence = described_class.new(
      base_comparison: comparison(path: "app/auth.rb", patch: "+base\n" * 600, sha: "main"),
      result_comparison: comparison(path: "app/auth.rb", patch: "+repair\n" * 600, sha: "repair")
    )

    expect(evidence.coverage_failure).to include("input evidence was incomplete", "bounded")
  end

  # @spec AUTO-MERGE-013
  it "uses spare budget from a short patch for the longer comparison side" do
    evidence = described_class.new(
      base_comparison: comparison(path: "app/auth.rb", patch: "+base", sha: "main"),
      result_comparison: comparison(path: "app/auth.rb", patch: "+repair\n" * 1000, sha: "repair")
    )

    text = evidence.prompt_variables.fetch(:candidate_evidence)
    expect(text).to include("base-import patch:\n+base", "first 3995 of 8000")
  end

  # @spec AUTO-MERGE-013
  it "labels unavailable binary base evidence without reserving textual budget for it" do
    evidence = described_class.new(
      base_comparison: comparison(path: "assets/image.bin", patch: nil, sha: "main"),
      result_comparison: comparison(path: "assets/image.bin", patch: "x" * 5000, sha: "repair")
    )

    expect(evidence.coverage_failure).to be_nil
    expect(evidence.prompt_variables.fetch(:candidate_evidence))
      .to include("first 4000 of 5000", "base-import patch: #{described_class::NO_PATCH_NOTE}")
  end

  # @spec AUTO-MERGE-013
  it "retains deletion evidence alongside its base-import change" do
    base = comparison(path: "app/retired.rb", patch: "+base behavior", sha: "main")
    result = { files: [ { filename: "app/retired.rb", patch: "@@ deletion\n-base behavior", status: "removed" } ] }
    evidence = described_class.new(base_comparison: base, result_comparison: result)

    expect(evidence.verified_base_import_paths).to be_empty
    expect(evidence.prompt_variables.fetch(:result_inventory)).to include("[base-import-modified]")
    expect(evidence.prompt_variables.fetch(:candidate_evidence)).to include("-base behavior", "+base behavior", "status: removed")
  end
end
