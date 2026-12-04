# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe Process do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "keeps executor evidence private under umask 0000" do
    root = File.expand_path("..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_executor_handoff_cases.py"), umask: 0
    )
    expect(status.success?).to be(true), output
    expect(output).to include("Ran 38 tests", "OK")
  end
end
