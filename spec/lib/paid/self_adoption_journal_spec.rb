# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Independent Paid self-adoption executor and journal" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017 TEMPORAL-ORCHESTRATION-021
  it "keeps recoverable receipts outside the control-plane database, Temporal and workers" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/self_adoption_journal_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
