# frozen_string_literal: true

require "rails_helper"

# @spec STAGED-CLOSEOUT-ADOPTION-001 STAGED-CLOSEOUT-ADOPTION-002 STAGED-CLOSEOUT-ADOPTION-004
RSpec.describe "Staged closeout adoption API" do
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, created_by: owner) }
  let(:plaintext) { "paid_pat_#{SecureRandom.urlsafe_base64(32)}" }
  let(:headers) do
    PersonalAccessToken.create!(user: owner, account:, name: "API", scopes: %w[inbox],
      token_digest: PersonalAccessToken.digest(plaintext))
    { "Authorization" => "Bearer #{plaintext}" }
  end

  def mapping_dependencies
    issue = create(:issue, project:)
    create(:issue, :pull_request, project:, parent_issue: issue, github_state: "closed", pr_review_phase: "merged",
      merged_commit_sha: "a" * 40, last_scanned_head_sha: "b" * 40)
    recipe = create(:pre_commit_requirement, project:, account:)
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "API parity", "state" => "unmet" } ], "gaps" => []
    } })
    [ issue, recipe ]
  end

  it "lets an authorized API maintainer inspect and manage enrollment and mappings" do
    patch "/api/v1/projects/#{project.id}/staged_closeout_adoption",
      params: { enabled: true }, headers:, as: :json
    expect(response).to have_http_status(:ok)

    issue, recipe = mapping_dependencies
    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings", params: {
      issue_id: issue.id,
      mapping: { criterion_key: "API parity", stage: "pre_merge", phase: "coding",
                 target_shape: "source_pr_head", execution_path: "technical_prerequisite",
                 target_key: recipe.id, freshness_seconds: 60 }
    }, headers:, as: :json
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("mapping")).to include("reviewed_by_id" => owner.id)
    mapping_id = response.parsed_body.dig("mapping", "id")

    get "/api/v1/projects/#{project.id}/staged_closeout_adoption", headers: headers
    expect(response.parsed_body).to include("automatic_run_reason" => "waiting_for_source_pr_verification")
    expect(response.parsed_body.fetch("enrollment")).to include("reviewed_by_id" => owner.id)

    delete "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping_id}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("mapping", "status")).to eq("revoked")
  end

  it "enforces the same ProjectPolicy update authorization as the operator surface" do
    viewer = create(:user, :viewer, account:)
    viewer_plaintext = "paid_pat_#{SecureRandom.urlsafe_base64(32)}"
    PersonalAccessToken.create!(user: viewer, account:, name: "Viewer", scopes: %w[inbox],
      token_digest: PersonalAccessToken.digest(viewer_plaintext))

    patch "/api/v1/projects/#{project.id}/staged_closeout_adoption", params: { enabled: true },
      headers: { "Authorization" => "Bearer #{viewer_plaintext}" }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(project.staged_closeout_enrollment).to be_nil
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-010
  it "gives a scoped maintainer the same hosted mapping with server-derived provenance" do
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
    issue = mapping_dependencies.first
    target = { key: ".github/workflows/custom-ci.yml", version: "paid_rspec_full_v1:123:#{'c' * 40}", digest: "d" * 64 }
    allow(CloseoutVerifications::HostedCiContract).to receive(:resolve)
      .with(client: anything, repository: project.full_name, workflow_path: target.fetch(:key), source_sha: "b" * 40)
      .and_return(target)

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings", headers:, as: :json, params: {
      issue_id: issue.id, mapping: { criterion_key: "API parity", stage: "merged_revision", phase: "release_deployment",
        target_shape: "source_pr_merged_revision", execution_path: "hosted_ci", target_key: target.fetch(:key),
        freshness_seconds: 3600, environment_class: "production", target_digest: "forged", target_version: "forged" }
    }

    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("mapping")).to include("execution_path" => "hosted_ci",
      "environment_class" => "github_actions", "target_version" => target.fetch(:version),
      "target_digest" => target.fetch(:digest), "reviewed_by_id" => owner.id)
  end
end
