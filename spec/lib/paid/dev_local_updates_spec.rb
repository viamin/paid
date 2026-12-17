# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Automatic local development updates" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024 DEVELOPMENT-ENVIRONMENT-UPDATE-025
  it "coalesces source changes and preserves snapshot adoption safeguards" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_local_updates_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
