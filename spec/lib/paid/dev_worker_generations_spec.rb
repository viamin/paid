# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Development worker generations" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "preserves generation ownership through updates, pending drains and recovery" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_worker_generations_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
