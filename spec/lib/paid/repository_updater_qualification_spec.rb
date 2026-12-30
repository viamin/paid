# frozen_string_literal: true

require "digest"
require "json"

module RepositoryUpdaterQualification
end

RSpec.describe RepositoryUpdaterQualification do
  let(:evidence) { File.expand_path("../../../docs/experiments/repository-updater-qualification", __dir__) }
  let(:receipt) { JSON.parse(File.read(File.join(evidence, "receipt-2026-12-25.json"))) }

  # @spec UPGRADE-010 UPGRADE-011 UPGRADE-012 UPGRADE-013 UPGRADE-014 UPGRADE-015 UPGRADE-034 UPGRADE-035
  it "keeps the disposable cross-ecosystem fixture and structured receipt internally consistent" do
    files = receipt.fetch("fixture_files")
    paths = files.map { |file| file.fetch("path") }
    expect(paths.uniq).to match_array(%w[Gemfile package.json .tool-versions compose.yaml .github/workflows/ci.yml
                                        renovate.json updatecli.yaml])
    files.each do |file|
      path = file.fetch("path")
      actual = Digest::SHA256.file(File.join(evidence, "fixtures", path)).hexdigest
      expect(actual).to eq(file.fetch("sha256")), "Fixture digest mismatch for #{path}"
    end

    outcomes = receipt.fetch("candidates").to_h { |candidate| [ candidate.fetch("candidate"), candidate ] }
    expect(outcomes.keys).to match_array(%w[paid_agents dependabot_core renovate updatecli])
    expect(outcomes.dig("renovate", "interface")).to eq("public CLI local dry-run")
    expect(outcomes.dig("updatecli", "interface")).to eq("public CLI pipeline diff")
    expect(outcomes.dig("dependabot_core", "status")).to eq("interface_unavailable")
    expect(receipt.dig("selection", "selected")).to eq([])
    expect(receipt.dig("selection", "recommendation")).to be_a(String).and include("one producer")
  end

  # @spec UPGRADE-015
  it "ties each post-execution change to a fixture with a different current digest" do
    current_digests = receipt.fetch("fixture_files").to_h { |file| [ file.fetch("path"), file.fetch("sha256") ] }

    receipt.fetch("fixture_changes_after_execution").each do |change|
      current_digest = current_digests.fetch(change.fetch("path"))
      expect(change.fetch("executed_sha256")).not_to eq(current_digest)
    end
  end
end
