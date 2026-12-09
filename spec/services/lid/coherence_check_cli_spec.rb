# frozen_string_literal: true

require "rspec"
require "open3"
require_relative "../../../app/services/lid/coherence_check"

RSpec.describe Lid::CoherenceCheck do
  # @spec LID-RUNS-014
  it "keeps coherence discovery inside the current checkout" do
    root = File.expand_path("../../..", __dir__)
    output, status = Open3.capture2e(
      "node", "--test", "--test-reporter=tap", File.join(root, "spec/support/coherence_check_cases.mjs")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("# tests 4")
  end
end
