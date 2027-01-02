# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ci::FailureContext do
  let(:github_client) { instance_double(GithubClient) }
  let(:repo) { "owner/repo" }

  before do
    allow(github_client).to receive(:check_run_log).and_return("")
  end

  it "keeps failed checks and extracts their logs" do
    checks = [
      { id: 1, name: "rspec", conclusion: "failure", output_text: "role \"root\" does not exist" },
      { id: 2, name: "rubocop", conclusion: "success", output_text: "ok" }
    ]

    context = described_class.call(repo: repo, checks: checks, github_client: github_client)

    expect(context).to be_failing
    expect(context.checks.map { |check| check[:name] }).to eq([ "rspec" ])
    expect(context.output).to include("## rspec")
    expect(context.output).to include("role \"root\" does not exist")
  end

  it "uses GitHub job logs when check output is empty" do
    check = { id: 1, name: "rspec", conclusion: "failure", output_text: "" }
    allow(github_client).to receive(:check_run_log)
      .with(repo, check)
      .and_return("database \"app_test\" does not exist")

    context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

    expect(context.output).to include("database \"app_test\" does not exist")
  end

  # @spec GITHUB-SYNC-021
  it "records unavailable job-log retrieval without presenting it as empty coverage" do
    check = { id: 1, name: "rspec", conclusion: "failure", output_text: "" }
    allow(github_client).to receive(:check_run_log).with(repo, check)
      .and_raise(GithubClient::ApiError.new("Actions job log download failed (status 403)", status: 403))
    allow(Rails.logger).to receive(:warn)

    context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

    expect(context.output).to eq("")
    expect(Rails.logger).to have_received(:warn).with(hash_including(
      message: "ci.failure_context_log_fetch_failed",
      check_run_id: 1,
      error_class: "GithubClient::ApiError"
    ))
  end

  it "redacts secrets before extracting check output for prompts" do
    check = {
      id: 1,
      name: "rspec",
      conclusion: "failure",
      output_text: "api_key=#{'a' * 24}\nFailure: request failed"
    }
    token = "ghp_#{'b' * 36}"
    allow(github_client).to receive(:check_run_log)
      .with(repo, check)
      .and_return("GITHUB_TOKEN=#{token}")

    context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

    expect(context.output).to include("[REDACTED:api_key]")
    expect(context.output).to include("[REDACTED:github_token]")
    expect(context.output).not_to include("api_key=#{'a' * 24}")
    expect(context.output).not_to include(token)
  end

  it "does not treat pending checks as failing" do
    context = described_class.call(
      repo: repo,
      checks: [ { name: "rspec", conclusion: nil } ],
      github_client: github_client
    )

    expect(context).not_to be_failing
    expect(context.output).to eq("")
  end

  describe "failure type classification" do
    it "classifies database errors" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "ActiveRecord::NoDatabaseError: Database not found" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to include(:database)
    end

    it "classifies PG::ConnectionBad as database error" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "PG::ConnectionBad: FATAL: database does not exist" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to include(:database)
    end

    it "classifies dependency errors" do
      check = { id: 1, name: "build", conclusion: "failure", output_text: "Gem::LoadError: can't activate railties" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to include(:dependency)
    end

    it "classifies service errors" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "Connection refused - connect(2) for 127.0.0.1" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to include(:service)
    end

    it "classifies timeout errors" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "Net::ReadTimeout with API call" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to include(:timeout)
    end

    it "returns empty array when output has no matching patterns" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "Expected 2 to equal 3" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to eq([])
    end

    it "detects multiple failure types from the same output" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "ActiveRecord::NoDatabaseError and Connection refused" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.failure_types).to include(:database, :service)
    end
  end

  describe "setup failure detection" do
    # @spec AUTO-MERGE-026
    it "treats a check that could not start as a setup failure" do
      check = { id: 1, name: "rspec", conclusion: "startup_failure", output_text: "" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context).to be_setup_failure
    end

    # @spec AUTO-MERGE-026
    it "treats a missing dependency as a setup failure" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "LoadError: cannot load such file -- temporalio_bridge" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context).to be_setup_failure
    end

    # @spec AUTO-MERGE-026
    it "treats an empty check log as a setup failure because the evidence is missing" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context).to be_setup_failure
    end

    # @spec AUTO-MERGE-026
    it "does not treat an ordinary test failure as a setup failure" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "Expected 2 to equal 3" }

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context).not_to be_setup_failure
    end

    # @spec AUTO-MERGE-026
    it "preserves the diagnosis when one failed check has output and another has none" do
      with_output = { id: 1, name: "rspec", conclusion: "failure", output_text: "Expected 2 to equal 3" }
      without_output = { id: 2, name: "rubocop", conclusion: "failure", output_text: "" }
      allow(github_client).to receive(:check_run_log).with(repo, without_output).and_return("")

      context = described_class.call(repo: repo, checks: [ with_output, without_output ], github_client: github_client)

      expect(context.output).to include("Expected 2 to equal 3")
      expect(context).to be_setup_failure
    end

    # @spec AUTO-MERGE-026
    it "preserves the diagnosis when one failed check has output and another's log fetch fails" do
      with_output = { id: 1, name: "rspec", conclusion: "failure", output_text: "Expected 2 to equal 3" }
      without_output = { id: 2, name: "rubocop", conclusion: "failure", output_text: "" }
      allow(github_client).to receive(:check_run_log).with(repo, without_output)
        .and_raise(GithubClient::ApiError.new("Actions job log download failed (status 403)", status: 403))
      allow(Rails.logger).to receive(:warn)

      context = described_class.call(repo: repo, checks: [ with_output, without_output ], github_client: github_client)

      expect(context.output).to include("Expected 2 to equal 3")
      expect(context).to be_setup_failure
    end

    # @spec AUTO-MERGE-026
    it "preserves the diagnosis when one failed check has output and another's log yields no diagnostic" do
      with_output = { id: 1, name: "rspec", conclusion: "failure", output_text: "Expected 2 to equal 3" }
      # A long log with no error-pattern lines extracts to no prompt evidence.
      quiet_log = ".C\n" * 4_000
      quiet_check = { id: 2, name: "rubocop", conclusion: "failure", output_text: quiet_log }
      allow(github_client).to receive(:check_run_log).with(repo, quiet_check).and_return("")

      context = described_class.call(repo: repo, checks: [ with_output, quiet_check ], github_client: github_client)

      expect(context.output).to include("Expected 2 to equal 3")
      expect(context.output).not_to include("## rubocop")
      expect(context).to be_setup_failure
    end
  end

  describe "workflow file fetching" do
    it "fetches workflow files for failed checks" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/12345/job/67890" }
      allow(github_client).to receive(:check_run_log).with(repo, check).and_return("")

      run_response = double(path: ".github/workflows/test.yml@main")
      allow(github_client).to receive(:actions_run)
        .with(repo, "12345")
        .and_return(run_response)

      workflow_yaml = "name: Test\non: push\njobs:\n  rspec:\n    runs-on: ubuntu-latest"
      allow(github_client).to receive(:file_content)
        .with(repo, path: ".github/workflows/test.yml", ref: "abc123")
        .and_return(workflow_yaml)

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client, ref: "abc123")

      expect(context.workflow_content).to include(".github/workflows/test.yml")
      expect(context.workflow_content).to include("name: Test")
      expect(context.workflow_content).to include("```yaml")
    end

    # @spec FOCUSED-RUN-023
    it "exposes the fetched workflow file for verification command derivation" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/12345/job/67890" }
      allow(github_client).to receive(:check_run_log).with(repo, check).and_return("")

      run_response = double(path: ".github/workflows/test.yml@main")
      allow(github_client).to receive(:actions_run).with(repo, "12345").and_return(run_response)

      workflow_yaml = "name: Test\non: push\njobs:\n  rspec:\n    steps:\n      - run: bundle exec rspec"
      allow(github_client).to receive(:file_content)
        .with(repo, path: ".github/workflows/test.yml", ref: "abc123")
        .and_return(workflow_yaml)

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client, ref: "abc123")

      expect(context.workflow_files).to contain_exactly(
        hash_including(path: ".github/workflows/test.yml", content: workflow_yaml)
      )
    end

    # @spec FOCUSED-RUN-023
    it "records the attempt number the observed Actions run reports" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/12345/job/67890" }
      allow(github_client).to receive(:check_run_log).with(repo, check).and_return("")
      allow(github_client).to receive(:actions_run).with(repo, "12345")
        .and_return(double(path: ".github/workflows/test.yml@main", run_attempt: 2))
      allow(github_client).to receive(:file_content).and_return("name: Test\non: push")

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.run_attempt("12345")).to eq(2)
      expect(context.run_attempt("999")).to be_nil
    end

    it "deduplicates workflow files across multiple checks" do
      check1 = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/111/job/1" }
      check2 = { id: 2, name: "rubocop", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/111/job/2" }

      run_response = double(path: ".github/workflows/ci.yml@main")
      allow(github_client).to receive(:actions_run).with(repo, "111").and_return(run_response)
      allow(github_client).to receive_messages(check_run_log: "", file_content: "name: CI\non: push")

      _context = described_class.call(repo: repo, checks: [ check1, check2 ], github_client: github_client)

      expect(github_client).to have_received(:actions_run).once
      expect(github_client).to have_received(:file_content).once
    end

    it "strips the @ref suffix from the workflow path returned by the Actions API" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/999/job/1" }
      allow(github_client).to receive(:check_run_log).with(repo, check).and_return("")

      run_response = double(path: ".github/workflows/deploy.yml@refs/heads/feature")
      allow(github_client).to receive(:actions_run).with(repo, "999").and_return(run_response)
      allow(github_client).to receive(:file_content)
        .with(repo, path: ".github/workflows/deploy.yml", ref: nil)
        .and_return("name: Deploy")

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.workflow_content).to include(".github/workflows/deploy.yml")
      expect(context.workflow_content).to include("name: Deploy")
    end

    it "returns empty string when no details_url is available" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed" }
      allow(github_client).to receive(:check_run_log).with(repo, check).and_return("failed")

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.workflow_content).to eq("")
    end

    it "returns empty string when workflow fetch fails" do
      check = { id: 1, name: "rspec", conclusion: "failure", output_text: "failed", details_url: "https://github.com/owner/repo/actions/runs/12345/job/67890" }
      allow(github_client).to receive(:check_run_log).with(repo, check).and_return("")

      allow(github_client).to receive(:actions_run).and_raise(GithubClient::ApiError.new("not found"))

      context = described_class.call(repo: repo, checks: [ check ], github_client: github_client)

      expect(context.workflow_content).to eq("")
    end
  end
end
