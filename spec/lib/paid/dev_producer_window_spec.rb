# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Accepted executor producer window" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  it "pauses and restores exactly the owned cron producers through a bounded window" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_producer_window_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
