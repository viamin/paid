# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe Open3 do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 TEMPORAL-ORCHESTRATION-021
  it "keeps recoverable receipts outside the control-plane database, Temporal and workers" do
    root = File.expand_path("../../..", __dir__)
    output, status = described_class.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/self_adoption_journal_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
