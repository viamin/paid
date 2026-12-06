# frozen_string_literal: true

require "rails_helper"
require "psych"

class SecurityWorkflowFile < Pathname
end

RSpec.describe SecurityWorkflowFile, :no_db do
  # @spec REPO-DEPENDENCY-AUDIT-009
  it "runs the audit command once and leaves the retry decision to the audit runner" do
    workflow = Psych.safe_load_file(
      Rails.root.join(".github/workflows/security.yml"),
      aliases: true
    )
    audit_step = workflow.fetch("jobs").fetch("audit").fetch("steps").find do |step|
      step["name"] == "Run security audit and secret scan"
    end
    command = audit_step.fetch("run")

    expect(command.lines.count { |line| line.strip.start_with?("bin/audit") }).to eq(1)
    expect(command).not_to include("for attempt in")
    expect(command).to include('exit "${status}"')
  end

  # @spec REPO-DEPENDENCY-AUDIT-006
  it "fails the job when the audit command exits non-zero" do
    workflow = Psych.safe_load_file(
      Rails.root.join(".github/workflows/security.yml"),
      aliases: true
    )
    audit_step = workflow.fetch("jobs").fetch("audit").fetch("steps").find do |step|
      step["name"] == "Run security audit and secret scan"
    end

    expect(audit_step.fetch("run")).to include("bin/audit || status=$?")
  end

  # @spec REPO-DEPENDENCY-AUDIT-009
  it "reports the audit exit status in the run summary" do
    workflow = Psych.safe_load_file(
      Rails.root.join(".github/workflows/security.yml"),
      aliases: true
    )
    summary_step = workflow.fetch("jobs").fetch("audit").fetch("steps").find do |step|
      step["name"] == "Surface accepted advisories in the run summary"
    end

    expect(summary_step.fetch("env")).to include("AUDIT_EXIT_STATUS")
    expect(summary_step.fetch("run")).to include("${AUDIT_EXIT_STATUS}")
  end
end
