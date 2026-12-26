# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Paid self-adoption journal" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 TEMPORAL-ORCHESTRATION-021
  it "keeps recoverable receipts outside the control-plane database, Temporal and workers" do
    root = File.expand_path("../../..", __dir__)
    environment = {
      "DEPENDENCY_SETUP_MAX_ATTEMPTS" => "1",
      "DEPENDENCY_SETUP_TERMINATION_GRACE" => "5s",
      # The suite starts a separate worker pair for each scenario. Allow for
      # slow process startup in the devcontainer without changing drain budgets.
      "DEPENDENCY_SETUP_TIMEOUT" => "90s",
      "PYTHONDONTWRITEBYTECODE" => "1",
      "PYTHONPATH" => File.join(root, "bin/lib")
    }
    output, status = Open3.capture2e(environment, File.join(root, "bin/retry-with-process-group"),
      "python3", File.join(root, "spec/support/self_adoption_journal_cases.py"))
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
