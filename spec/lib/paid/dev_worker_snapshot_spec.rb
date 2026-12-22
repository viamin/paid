# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Local worker source snapshots" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-010
  it "preserves the primary source while committing a verified local snapshot" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_worker_snapshot_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
