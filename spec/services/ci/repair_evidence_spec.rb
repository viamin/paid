# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ci::RepairEvidence do
  # @spec FOCUSED-RUN-023
  it "retains a bounded provider verification command with check evidence" do
    checks = [ { id: 7, name: "RSpec", app_slug: "github-actions", conclusion: "failure",
                 output_text: "Temporal native bridge missing", verification_command: "bundle exec rspec spec/temporal" } ]

    expect(described_class.call(checks)).to include(
      hash_including("name" => "RSpec", "verification_command" => "bundle exec rspec spec/temporal")
    )
  end

  # @spec FOCUSED-RUN-023
  it "resolves the single verification command shared by the failed checks" do
    checks = [ { id: 7, name: "rspec", conclusion: "failure", verification_command: "bundle exec rspec" },
               { id: 8, name: "rubocop", conclusion: "failure", verification_command: "bundle exec rspec" } ]

    expect(described_class.verification_command(checks)).to eq("bundle exec rspec")
  end

  # @spec FOCUSED-RUN-023
  it "returns no command when the failed checks disagree or carry none" do
    expect(described_class.verification_command([ { id: 7, conclusion: "failure" } ])).to be_nil
    expect(described_class.verification_command([
      { id: 7, conclusion: "failure", verification_command: "bundle exec rspec" },
      { id: 8, conclusion: "failure", verification_command: "bundle exec rubocop" }
    ])).to be_nil
  end

  # @spec FOCUSED-RUN-023
  it "reads the command only from the provider's documented verification_command key" do
    checks = [ { id: 7, name: "rspec", conclusion: "failure", test_command: "bundle exec rspec" },
               { id: 8, name: "rubocop", conclusion: "failure", command: "bundle exec rubocop" } ]

    expect(described_class.verification_command(checks)).to be_nil
    expect(described_class.call(checks).map { |evidence| evidence["verification_command"] }).to all(be_nil)
  end

  # @spec FOCUSED-RUN-023
  it "rejects an unbounded command" do
    expect(described_class.bounded_command?("bundle exec rspec\nrm -rf /")).to be(false)
    expect(described_class.bounded_command?("bundle exec rspec")).to be(true)
  end

  # @spec FOCUSED-RUN-023
  # GithubClient#check_runs_for_ref does not expose a per-check command under
  # `:verification_command`; the production scanner path therefore records no
  # provider command and the prompt relies on the documented labeled fallback.
  it "records no verification command for the production GitHub checks mapping" do
    production_shape_checks = [
      { id: 7, head_sha: "abc", app_slug: "github-actions", name: "rspec", status: "completed",
        conclusion: "failure", html_url: "https://github.com/o/r/runs/7",
        details_url: "https://github.com/o/r/actions/runs/1/job/2",
        workflow_run_id: 1, job_id: 2, output_text: "boom",
        started_at: nil, completed_at: nil },
      { id: 8, head_sha: "abc", app_slug: "github-actions", name: "rubocop", status: "completed",
        conclusion: "failure", html_url: "https://github.com/o/r/runs/8",
        details_url: "https://github.com/o/r/actions/runs/1/job/3",
        workflow_run_id: 1, job_id: 3, output_text: "style error",
        started_at: nil, completed_at: nil }
    ]

    expect(described_class.verification_command(production_shape_checks)).to be_nil
    expect(described_class.call(production_shape_checks).map { |e| e["verification_command"] }).to all(be_nil)
  end
end
