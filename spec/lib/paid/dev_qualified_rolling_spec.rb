# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Qualified forward rolling adoption" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
  it "preserves owners, target identity and forward recovery" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_qualified_rolling_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
