# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Accepted executor handoff" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "preserves source and admission ownership through executor transitions" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1",
        "OVERMIND_SOCKET" => nil, "PAID_DEV_UPDATE_OVERMIND_SOCKET" => nil },
      "python3", File.join(root, "spec/support/dev_executor_handoff_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
