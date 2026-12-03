# frozen_string_literal: true

require "spec_helper"
require "rails"
require "active_support/core_ext/numeric/bytes"
require_relative "../../../app/services/github_client"
require_relative "../../../app/services/reviews/checks_status"

# @spec AUTO-MERGE-016
RSpec.describe GithubClient, "#workflow_runs_for_sha" do
  subject(:wrapper) { described_class.allocate }

  let(:repo) { "owner/repo" }
  let(:sha) { "head" }
  let(:api) { instance_double(Octokit::Client) }
  let(:logger) { instance_double(Logger, info: nil, warn: nil) }
  let(:path) { ".github/workflows/pr-screenshots-publish.yml" }
  let(:run_type) { Struct.new(:id, :workflow_id, :name, :status, :conclusion, :head_sha, :path, :html_url, keyword_init: true) }
  let(:ci) { run_type.new(id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "success", head_sha: sha) }
  let(:screenshot) do
    run_type.new(id: 22, workflow_id: 2, name: "PR Screenshots Publish", status: "completed",
      conclusion: "startup_failure", head_sha: sha, path: path)
  end
  let(:metadata) { { id: 2, path: path, state: "disabled_manually" } }
  let(:response) { Struct.new(:total_count, :workflow_runs).new(2, [ ci, screenshot ]) }

  before do
    wrapper.instance_variable_set(:@client, api)
    stub_const("GithubHealthState", Class.new do
      def self.find_by(**) = nil
    end)
    allow(Rails).to receive(:logger).and_return(logger)
    allow(api).to receive(:repository_workflow_runs).with(repo, head_sha: sha, per_page: 100).and_return(response)
    allow(api).to receive(:get).with("repos/#{repo}/actions/workflows/2",
      headers: { "Cache-Control" => "no-cache" }).and_return(metadata)
  end

  def inventory
    wrapper.workflow_runs_for_sha(repo, sha)
  end

  [ "pr-screenshots-publish.yml", "pr-screenshots.yml" ].each do |filename|
    context "with explicitly disabled #{filename}" do
      let(:path) { ".github/workflows/#{filename}" }

      it "omits only the non-executed optional startup failure after a fresh admin-state read" do
        expect(inventory.map { |run| run.fetch(:id) }).to eq([ 11 ])
        expect(api).to have_received(:get).with("repos/#{repo}/actions/workflows/2",
          headers: { "Cache-Control" => "no-cache" })
        expect(screenshot.conclusion).to eq("startup_failure")
        expect(logger).to have_received(:info).with(hash_including(
          message: "github_client.optional_workflow_disabled", run_id: 22, path: path, conclusion: "startup_failure"))
      end
    end
  end

  [ "active", "disabled_inactivity", "disabled_fork", nil ].each do |state|
    context "when workflow state is #{state.inspect}" do
      let(:metadata) { { id: 2, path: path, state: state } }

      it "retains the blocking observation" do
        expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
      end
    end
  end

  [ nil, [], "invalid" ].each do |value|
    context "with malformed workflow metadata #{value.inspect}" do
      let(:metadata) { value }

      it "retains the failure" do
        expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
      end
    end
  end

  it "retains a workflow with a mismatched provider identity" do
    [ 999, "2", 2.0, nil ].each do |id|
      metadata[:id] = id
      expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
    end
  end

  it "retains a workflow whose provider path does not match" do
    metadata[:path] = ".github/workflows/security.yml"
    expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
  end

  it "fails closed when current workflow state cannot be read" do
    allow(api).to receive(:get).and_raise(GithubClient::Error, "state unavailable")
    expect { inventory }.to raise_error(GithubClient::Error, "state unavailable")
  end

  %w[failure cancelled action_required success].each do |conclusion|
    it "retains #{conclusion} without interpreting it as a disabled startup" do
      screenshot.conclusion = conclusion
      expect(inventory).to include(hash_including(id: 22, conclusion: conclusion))
      expect(api).not_to have_received(:get)
    end
  end

  %w[ci.yml system_tests.yml security.yml unknown.yml].each do |filename|
    it "retains #{filename} regardless of an administrator disabling it" do
      screenshot.path = ".github/workflows/#{filename}"
      expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
      expect(api).not_to have_received(:get)
    end
  end

  it "retains mismatched-head observations" do
    screenshot.head_sha = "other"
    expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
    expect(api).not_to have_received(:get)
  end

  it "requires integer positive run and workflow identities" do
    screenshot.workflow_id = "2"
    expect(inventory).to include(hash_including(id: 22, conclusion: "startup_failure"))
    expect(api).not_to have_received(:get)
  end

  it "retains all evidence and the blocking sentinel when the inventory is incomplete" do
    response.total_count = 3
    expect(inventory).to include(hash_including(id: 22), hash_including(name: "truncated_results_sentinel"))
    expect(api).not_to have_received(:get)
  end

  it "does not make a failed CI run green when an optional startup is omitted" do
    ci.conclusion = "failure"
    expect(Reviews::ChecksStatus.all_green?(inventory)).to be(false)
    expect(inventory).to include(hash_including(id: 11, conclusion: "failure"))
  end
end
