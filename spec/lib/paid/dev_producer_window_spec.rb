# frozen_string_literal: true

require "rspec"
require "open3"

module DevProducerWindow
end

RSpec.describe DevProducerWindow do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  it "pauses and restores exactly the owned producer baseline" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/dev_producer_window_cases.py")
    )

    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end
end
