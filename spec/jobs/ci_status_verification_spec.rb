# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe CiStatusVerification do
  let(:verifier) do
    Class.new do
      include CiStatusVerification
      def ci_log_component = "ci_test"
      public :all_checks_green?
    end.new
  end
  let(:project) { instance_double(Project, id: 7, full_name: "acme/widgets", review_settings: {}) }
  let(:client) { instance_double(GithubClient) }
  let(:pr) { OpenStruct.new(head: OpenStruct.new(sha: "abc123"), draft: false) }
  let(:old) { { name: 'test-shard (${{ matrix.shard }})', conclusion: "cancelled", app_slug: "github-actions", head_sha: "abc123", workflow_run_id: 11 } }
  let(:current) { { name: "test", conclusion: "success", app_slug: "github-actions", head_sha: "abc123", workflow_run_id: 22 } }
  let(:run) { { id: 22, workflow_id: 1, status: "completed", conclusion: "success", head_sha: "abc123", superseded_run_ids: [ 11 ] } }

  before do
    allow(client).to receive_messages(check_runs_for_ref: [ old, current ], workflow_runs_for_sha: [ run ])
  end

  # @spec STAGED-CI-010
  it "does not let a superseded cancelled matrix placeholder block a newer green run" do
    expect(verifier.all_checks_green?(client, project, pr)).to be(true)
  end

  %w[failure cancelled action_required].each do |conclusion|
    # @spec STAGED-CI-010
    it "retains a #{conclusion} result for the current workflow" do
      allow(client).to receive(:workflow_runs_for_sha).and_return([ run.merge(conclusion: conclusion) ])
      expect(verifier.all_checks_green?(client, project, pr)).to be(false)
    end
  end

  # @spec STAGED-CI-010
  it "retains current pending workflow evidence" do
    allow(client).to receive(:workflow_runs_for_sha).and_return([ run.merge(status: "in_progress", conclusion: nil) ])
    expect(verifier.all_checks_green?(client, project, pr)).to be(false)
  end

  # @spec STAGED-CI-010
  it "retains current check failures and third-party failures" do
    [ current.merge(conclusion: "failure"), old.merge(app_slug: "third-party") ].each do |failure|
      allow(client).to receive(:check_runs_for_ref).and_return([ failure ])
      expect(verifier.all_checks_green?(client, project, pr)).to be(false)
    end
  end

  # @spec STAGED-CI-010
  it "retains failures with incomplete or unavailable Actions evidence" do
    allow(client).to receive(:workflow_runs_for_sha).and_return([ run, { name: "truncated_results_sentinel", conclusion: "failure" } ])
    expect(verifier.all_checks_green?(client, project, pr)).to be(false)
    allow(client).to receive(:workflow_runs_for_sha).and_raise(GithubClient::ApiError.new("forbidden", status: 403))
    expect(verifier.all_checks_green?(client, project, pr)).to be(false)
  end

  # @spec STAGED-CI-010
  it "does not reuse a required gate from the superseded run" do
    allow(project).to receive(:review_settings).and_return("ci_stages" => { "ready_checks" => [ "test" ] })
    allow(client).to receive(:check_runs_for_ref).and_return([ old.merge(name: "test", conclusion: "success") ])
    expect(verifier.all_checks_green?(client, project, pr)).to be(false)
  end

  # @spec STAGED-CI-010
  it "does not use the forbidden-Checks fallback to bypass required ready gates" do
    allow(project).to receive(:review_settings).and_return("ci_stages" => { "ready_checks" => [ "test" ] })
    allow(client).to receive(:check_runs_for_ref).and_raise(GithubClient::ApiError.new("forbidden", status: 403))
    expect(client).not_to receive(:workflow_runs_for_sha)
    expect(verifier.all_checks_green?(client, project, pr)).to be(false)
  end
end
