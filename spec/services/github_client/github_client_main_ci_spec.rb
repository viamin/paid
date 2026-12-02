# frozen_string_literal: true

require "rails_helper"

RSpec.describe GithubClient do
  let(:client) { described_class.new(token: "main-ci-test-token") }
  let(:sha) { "a" * 40 }

  # @spec MAIN-CI-003 MAIN-CI-006
  it "requests a complete workflow rerun" do
    request = stub_request(:post, "https://api.github.com/repos/o/r/actions/runs/5/rerun")
      .to_return(status: 201, body: "{}", headers: { "Content-Type" => "application/json" })
    expect(client.rerun_workflow_run("o/r", 5)).to be(true)
    expect(request).to have_been_requested.once
  end

  # @spec MAIN-CI-003
  it "preserves provider failures when requesting a complete rerun" do
    stub_request(:post, "https://api.github.com/repos/o/r/actions/runs/5/rerun")
      .to_return(status: 403, body: { message: "Forbidden" }.to_json)
    expect { client.rerun_workflow_run("o/r", 5) }.to raise_error(GithubClient::Error)
  end

  # @spec MAIN-CI-001 MAIN-CI-006
  it "reads the default branch from the repository and binds workflow proof to event and SHA" do
    stub_request(:get, "https://api.github.com/repos/o/r").to_return(body: { default_branch: "trunk" }.to_json,
      headers: { "Content-Type" => "application/json" })
    stub_request(:get, "https://api.github.com/repos/o/r/git/refs/heads/trunk").to_return(body: { object: { sha: sha } }.to_json,
      headers: { "Content-Type" => "application/json" })
    request = stub_request(:get, "https://api.github.com/repos/o/r/actions/runs")
      .with(query: { head_sha: sha, branch: "trunk", event: "push", per_page: 100 })
      .to_return(body: { total_count: 1, workflow_runs: [ { id: 1, run_attempt: 2, path: ".github/workflows/ci.yml",
        event: "push", head_branch: "trunk", head_sha: sha, status: "completed", conclusion: "success" } ] }.to_json,
        headers: { "Content-Type" => "application/json" })
    expect(client.default_branch_head("o/r")).to eq(branch: "trunk", sha: sha)
    expect(client.full_verification_runs("o/r", sha: sha, branch: "trunk").first).to include(run_attempt: 2, head_sha: sha)
    expect(request).to have_been_requested
  end

  # @spec MAIN-CI-002
  it "rejects truncated workflow coverage" do
    stub_request(:get, "https://api.github.com/repos/o/r/actions/runs")
      .with(query: { head_sha: sha, branch: "main", event: "push", per_page: 100 })
      .to_return(body: { total_count: 101, workflow_runs: [] }.to_json, headers: { "Content-Type" => "application/json" })
    expect { client.full_verification_runs("o/r", sha: sha, branch: "main") }.to raise_error(GithubClient::Error, /truncated/)
  end

  # @spec MAIN-CI-001
  it "uses bounded branch history only for failure discovery" do
    request = stub_request(:get, "https://api.github.com/repos/o/r/actions/runs")
      .with(query: { branch: "main", event: "push", per_page: 100 })
      .to_return(body: { total_count: 101, workflow_runs: [] }.to_json, headers: { "Content-Type" => "application/json" })
    expect(client.full_verification_runs("o/r", branch: "main")).to eq([])
    expect(request).to have_been_requested
  end

  # @spec MAIN-CI-009
  it "reads default-branch and PR identity together without the shared GET cache" do
    request = stub_request(:post, "https://api.github.com/graphql").to_return(
      body: { data: { repository: { defaultBranchRef: { name: "main", target: { oid: sha } },
        pullRequest: { baseRefOid: sha, headRefOid: "b" * 40, baseRefName: "main", merged: true, mergeCommit: { oid: "c" * 40 } } } } }.to_json,
      headers: { "Content-Type" => "application/json" })
    expect(client.pull_request_ci_context("o/r", 42)).to eq(base: sha, head: "b" * 40, base_ref: "main", default_branch: "main", default_sha: sha, merged: true, merge_sha: "c" * 40)
    expect(request).to have_been_requested.once
  end

  # @spec MAIN-CI-009
  it "reads job steps only from the specified workflow attempt" do
    request = stub_request(:get, "https://api.github.com/repos/o/r/actions/runs/5/attempts/2/jobs")
      .with(query: { per_page: 100 }).to_return(body: { total_count: 1, jobs: [ {
        id: 8, run_id: 5, head_sha: sha, name: "test", status: "completed", conclusion: "success",
        steps: [ { name: "scope", status: "completed", conclusion: "success" } ]
      } ] }.to_json, headers: { "Content-Type" => "application/json" })
    jobs = client.workflow_attempt_jobs("o/r", run_id: 5, attempt: 2)
    expect(jobs.first).to include(id: 8, run_id: 5, head_sha: sha, steps: [ { name: "scope", status: "completed", conclusion: "success" } ])
    expect(request).to have_been_requested.once
  end

  # @spec MAIN-CI-009
  it "rejects incomplete job evidence" do
    stub_request(:get, "https://api.github.com/repos/o/r/actions/runs/5/attempts/2/jobs")
      .with(query: { per_page: 100 }).to_return(body: { total_count: 1, jobs: [] }.to_json,
        headers: { "Content-Type" => "application/json" })
    expect { client.workflow_attempt_jobs("o/r", run_id: 5, attempt: 2) }.to raise_error(GithubClient::Error, /truncated/)
  end

  # @spec MAIN-CI-002 MAIN-CI-009
  it "rejects incomplete exact-SHA workflow evidence below the page limit" do
    stub_request(:get, "https://api.github.com/repos/o/r/actions/runs")
      .with(query: { head_sha: sha, branch: "main", event: "push", per_page: 100 })
      .to_return(body: { total_count: 1, workflow_runs: [] }.to_json, headers: { "Content-Type" => "application/json" })
    expect { client.full_verification_runs("o/r", sha: sha, branch: "main") }.to raise_error(GithubClient::Error, /truncated/)
  end

  # @spec MAIN-CI-009
  it "revalidates workflow attempts instead of reusing a fresh HTTP cache entry" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    response = { total_count: 1, workflow_runs: [ { id: 5, run_attempt: 1,
      path: ".github/workflows/ci.yml", head_sha: sha, event: "pull_request", status: "completed", conclusion: "success" } ] }
    headers = { "Content-Type" => "application/json", "Cache-Control" => "private, max-age=600" }
    request = stub_request(:get, "https://api.github.com/repos/o/r/actions/runs")
      .with(query: { head_sha: sha, event: "pull_request", per_page: 100 })
      .to_return(body: response.to_json, headers: headers).then
      .to_return(body: response.deep_merge(workflow_runs: [ response.fetch(:workflow_runs).first.merge(run_attempt: 2) ]).to_json, headers: headers)
    first = client.full_verification_runs("o/r", sha: sha, branch: "main", event: "pull_request")
    second = client.full_verification_runs("o/r", sha: sha, branch: "main", event: "pull_request")
    expect(first.first.fetch(:run_attempt)).to eq(1)
    expect(second.first.fetch(:run_attempt)).to eq(2)
    expect(request).to have_been_requested.twice
  end
end
