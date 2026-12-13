# frozen_string_literal: true

require "spec_helper"
require_relative "../../../../app/services/prompt_assembly/sections/base"
require_relative "../../../../app/services/prompt_assembly/sections/safety_rules"

RSpec.describe PromptAssembly::Sections::SafetyRules do # @spec QUALITY-LOOPS-013
  [ :SAFETY_RULES, :NO_DATABASE_SAFETY_RULES, :TEST_WRITING_SAFETY_RULES ].each do |variant|
    it "requires focused verification in #{variant}" do
      rules = described_class.const_get(variant)

      expect(rules).to include("Never run the full test suite inside an agent run",
        "Never fall back to the full suite", "local test impact analysis",
        "Record the exact validation commands", "do not automatically run the test suite")
    end
  end

  it "corrects known stale instructions in existing stored prompt versions" do
    legacy = <<~TEXT
      Run the test suite and fix any failures: `bundle exec rspec`
      Git pre-commit hooks will automatically run lint and tests when you commit.
    TEXT

    result = described_class.normalize_task_template(legacy)

    expect(result).to include("Run only affected tests using a scoped form", "do not assume they run tests")
    expect(result).not_to include("Run the test suite", "automatically run lint and tests")
  end
end
