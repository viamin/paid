# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require_relative "../../../app/services/project_conventions/inject_into_prompt"

RSpec.describe ProjectConventions::InjectIntoPrompt, :no_db do
  # @spec DEPENDENCY-DECLARATIONS-016
  it "supplies the bounded contract even when a stored prompt already has old conventions" do
    old = "Task text\n\n## Repository Automation Conventions\nUse Depends on #41 inline."
    result = described_class.call(prompt: old, project: nil)

    expect(result).to start_with(old)
    expect(result).to include("<!-- paid:dependencies:start -->", "<!-- paid:dependencies:end -->", "Implementation of", "Acceptance of")
    expect(described_class.call(prompt: result, project: nil)).to eq(result)
  end
end
