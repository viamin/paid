# frozen_string_literal: true

require "rails_helper"

RSpec.describe MainCi::ExecutionScope, :no_db do
  let(:project) { instance_double(Project, full_name: "o/r") }
  let(:client) { instance_double(GithubClient) }
  let(:head) { "b" * 40 }
  let(:base) { "a" * 40 }
  let(:refs) { { head: head, base: base, base_ref: "main", default_branch: "main", default_sha: base } }
  let(:mode) { "selective" }
  let(:policy) { { mode: mode, required_workflows: {
    ".github/workflows/ci.yml" => [ "test" ], ".github/workflows/system_tests.yml" => [ "system" ]
  } } }
  let(:run) { { id: 5, run_attempt: 2, path: ".github/workflows/ci.yml", event: "pull_request", head_sha: head, status: "completed", conclusion: "success" } }
  let(:marker) { { name: "Verified test scope selected base #{base} integration #{'c' * 40}", status: "completed", conclusion: "success" } }
  let(:job) { { id: 8, run_id: 5, head_sha: head, name: "test", status: "completed", conclusion: "success", steps: [ marker ] } }

  before do
    allow(client).to receive(:pull_request_ci_context).with("o/r", 42).and_return(refs)
    allow(client).to receive(:file_content).with("o/r", path: ".github/test-impact-policy.json", ref: base).and_return(policy.to_json)
    allow(client).to receive(:full_verification_runs).with("o/r", sha: head, branch: "main", event: "pull_request").and_return([ run ])
    allow(client).to receive(:workflow_attempt_jobs).with("o/r", run_id: 5, attempt: 2).and_return([ job ])
  end

  def read_scope
    described_class.read(project: project, number: 42, head_sha: head, client: client)
  end

  # @spec MAIN-CI-009
  it "reads successful scope only from the exact current CI attempt" do
    expect(read_scope).to include(scope: "selected", base_sha: base, integration_sha: "c" * 40)
    expect(client).to have_received(:workflow_attempt_jobs).with("o/r", run_id: 5, attempt: 2)
  end

  # @spec MAIN-CI-009
  it "does not reuse proof after the PR head changes" do
    refs[:head] = "d" * 40
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-009
  it "rejects missing or conflicting scope records" do
    job[:steps] = []
    expect(read_scope).to be_nil
    job[:steps] = [ marker, marker.dup ]
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-012
  it "fails closed on missing PR evidence under manual auto-merge" do
    policy["source_inspection_audit_complete"] = true
    policy["selective_acceptance"] = { "decision" => "go", "recovery_mode" => "manual", "manual_auto_merge" => true }
    allow(client).to receive_messages(file_content: policy.to_json, full_verification_runs: [ run ])
    job[:steps] = []
    expect(read_scope).to be_nil
    allow(client).to receive(:full_verification_runs).and_return([])
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-009
  it "rejects an unsuccessful or malformed verification step" do
    marker[:conclusion] = "failure"
    expect(read_scope).to be_nil
    marker[:conclusion] = "success"
    marker[:name] = "Verified test scope selected"
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-009
  it "rejects jobs from another run or head" do
    job[:run_id] = 6
    expect(read_scope).to be_nil
    job[:run_id] = 5
    job[:head_sha] = "d" * 40
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-009
  it "cannot treat earlier selected proof as full after policy rollback" do
    allow(client).to receive(:file_content).and_return('{"mode":"shadow"}')
    expect(read_scope).to be_nil
    allow(client).to receive(:file_content).and_raise(GithubClient::NotFoundError, "missing")
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-009
  it "preserves legacy full checks when selective mode is disabled" do
    allow(client).to receive(:file_content).and_return('{"mode":"shadow"}')
    job[:steps] = []
    expect(read_scope).to eq(scope: "full")
  end

  # @spec MAIN-CI-009
  it "accepts an explicit full fallback while selective mode is enabled" do
    marker[:name] = "Verified test scope full base #{base} integration #{'c' * 40}"
    expect(read_scope).to include(scope: "full")
  end

  # @spec MAIN-CI-009
  it "rejects unavailable or malformed evidence" do
    allow(client).to receive(:file_content).and_return("not JSON")
    expect(read_scope).to be_nil
    allow(client).to receive(:file_content).and_return('{"mode":"selective"}')
    allow(client).to receive(:workflow_attempt_jobs).and_raise(GithubClient::Error, "truncated")
    expect(read_scope).to be_nil
  end

  # @spec MAIN-CI-009
  it "uses the newest CI run rather than an earlier successful run" do
    allow(client).to receive(:full_verification_runs).and_return([ run, run.merge(id: 6, status: "in_progress", conclusion: nil) ])
    expect(read_scope).to be_nil
  end
end
