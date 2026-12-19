# frozen_string_literal: true

require "spec_helper"
require "psych"
require "pathname"

class RequiredWorkflowCheckoutRecovery < Pathname; end

RSpec.describe RequiredWorkflowCheckoutRecovery, :no_db do # @spec TEST-SUITE-063
  let(:pinned_checkout) { "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1" }
  let(:required_jobs) do
    {
      "ci.yml" => %w[lint test-shards],
      "mutation.yml" => %w[scope],
      "pr-artifact-check.yml" => %w[check-artifacts],
      "security.yml" => %w[audit]
    }
  end

  it "retries checkout with the same contract before required validation" do
    required_jobs.each do |workflow_path, job_names|
      path = File.expand_path("../../.github/workflows/#{workflow_path}", __dir__)
      workflow = Psych.safe_load_file(path, aliases: true)

      job_names.each { |job_name| expect_checkout_recovery(workflow.fetch("jobs").fetch(job_name)) }
    end
  end

  def expect_checkout_recovery(job)
    checkout, recovery = job.fetch("steps").select { |step| step["uses"] == pinned_checkout }.first(2)

    expect(checkout).to include("id" => "checkout", "continue-on-error" => true)
    expect(recovery).to include("if" => "steps.checkout.outcome == 'failure'")
    expect(recovery.fetch("with")).to eq(checkout.fetch("with"))
  end
end
