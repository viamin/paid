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

  def expect_default_retry_policy
    expect(response.parsed_body.dig("mapping", "retry_policy"))
      .to eq(CloseoutVerifications::RetryPolicy.default_policy)
  end

  def one_shot_mapping_with_failed_run(stage: "pre_merge", outcome: "setup_failed")
    issue, recipe = mapping_dependencies
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
    merged = stage == "merged_revision"
    mapping = StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: "API parity", stage:, phase: merged ? "release_deployment" : "coding",
      target_shape: merged ? "source_pr_merged_revision" : "source_pr_head",
      execution_path: "technical_prerequisite", target_key: recipe.id, freshness_seconds: 60, retry_policy: {}
    })
    run = create(:agent_run, :completed, project:, issue:, synthetic: true, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
      closeout_mapping_id: mapping.id, closeout_verification_generation: 0,
      verification_result: { "closeout_verification" => { "outcome" => outcome,
        "technical_evidence" => { "cleanup" => { "completed" => true } } } })
    run.update_columns(completed_at: 61.seconds.ago)
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "API parity", "state" => "unmet" } ], "gaps" => []
    } })
    [ mapping, run ]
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
    expect_default_retry_policy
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

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "retains an owner's explicitly reviewed failure categories without starting a check" do
    issue, recipe = mapping_dependencies
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
    policy = { max_attempts: 2, max_renewals: 1, renewal_backoff_seconds: 60,
               retryable_outcomes: [ "setup_failed" ] }

    expect {
      post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings", params: {
        issue_id: issue.id,
        mapping: { criterion_key: "API parity", stage: "pre_merge", phase: "coding",
                   target_shape: "source_pr_head", execution_path: "technical_prerequisite",
                   target_key: recipe.id, freshness_seconds: 60, retry_policy: policy }
      }, headers:, as: :json
    }.not_to change(AgentRun, :count)

    expect(response).to have_http_status(:created), response.body
    mapping = project.staged_closeout_mappings.find(response.parsed_body.dig("mapping", "id"))
    expect(mapping.retry_policy).to eq(policy.stringify_keys)
    expect(mapping.reviewed_by_id).to eq(owner.id)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "rejects blanket retries of failed native commands through the API" do
    issue, recipe = mapping_dependencies
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)

    expect {
      post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings", params: {
        issue_id: issue.id,
        mapping: { criterion_key: "API parity", stage: "pre_merge", phase: "coding",
                   target_shape: "source_pr_head", execution_path: "technical_prerequisite",
                   target_key: recipe.id, freshness_seconds: 60,
                   retry_policy: { max_attempts: 2, retryable_outcomes: [ "failed" ] } }
      }, headers:, as: :json
    }.not_to change(StagedCloseoutMapping, :count)

    expect(response).to have_http_status(:bad_request)
    expect(response.body).to include("retry policy must use bounded reviewed allowances")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "previews a one-shot allowance amendment without recording it" do
    mapping, = one_shot_mapping_with_failed_run

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment/preview",
      params: { retry_policy: CloseoutVerifications::RetryPolicy.default_policy }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("preview")).to include("eligible" => true, "retry_reason" => nil,
      "remaining_attempts" => 1, "remaining_renewals" => 1)
    expect(mapping.policy_amendments).to be_empty
    expect(mapping.reload.effective_retry_policy).to eq({})
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "amends a one-shot allowance without replacing its mapping or retry history" do
    mapping, run = one_shot_mapping_with_failed_run

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment", params: {
      retry_policy: CloseoutVerifications::RetryPolicy.default_policy
    }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(mapping.reload.retry_policy).to eq({})
    expect(mapping.policy_amendments.sole.retry_policy).to eq(
      CloseoutVerifications::RetryPolicy.default_policy.slice("max_attempts", "max_renewals", "retryable_outcomes")
    )
    expect(response.parsed_body.fetch("preview"))
      .to include("eligible" => true, "remaining_attempts" => 1, "remaining_renewals" => 1)
    run.reload
    state = CloseoutVerifications::RetryPolicy.for(mapping:, run:, history: [ run ], current_result: false)
    expect(state).to have_attributes(generation: 1, failure_attempts: 1)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "previews and amends only the failed-check allowance for legacy history" do
    mapping, = one_shot_mapping_with_failed_run
    path = "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment"

    post "#{path}/preview", params: { retry_policy: { max_attempts: 2 } }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("preview"))
      .to include("eligible" => true, "remaining_attempts" => 1, "remaining_renewals" => 0)

    post path, params: { retry_policy: { max_attempts: 2 } }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("preview"))
      .to include("eligible" => true, "remaining_attempts" => 1, "remaining_renewals" => 0)
    expect(mapping.policy_amendments.sole.retry_policy).to eq(
      "max_attempts" => 2, "retryable_outcomes" => CloseoutVerifications::RetryPolicy::RETRYABLE_OUTCOMES
    )
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "keeps a substantive failed command blocked after a legacy allowance amendment" do
    mapping, run = one_shot_mapping_with_failed_run(outcome: "failed")

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment", params: {
      retry_policy: { max_attempts: 2 }
    }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    state = CloseoutVerifications::RetryPolicy.for(mapping: mapping.reload, run:, history: [ run ], current_result: false)
    expect(state).to have_attributes(generation: nil, reason: "failure_diagnosis_required")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "previews the allowance for only the latest merged admission identity" do
    mapping, old_run = one_shot_mapping_with_failed_run(stage: "merged_revision")
    old_run.update!(source_pull_request_number: 41, base_commit_sha: "a" * 40)
    create(:agent_run, :completed, project:, issue: mapping.issue, synthetic: true,
      goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, closeout_mapping_id: mapping.id,
      closeout_verification_generation: 0, source_pull_request_number: 42, base_commit_sha: "b" * 40,
      verification_result: old_run.verification_result, completed_at: 61.seconds.ago)
    create(:agent_run, :completed, project:, issue: mapping.issue, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(mapping.issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(mapping.issue),
      "criteria" => [ { "criterion" => "API parity", "state" => "unmet" } ], "gaps" => []
    } })

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment/preview",
      params: { retry_policy: { max_attempts: 2 } }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("preview"))
      .to include("eligible" => true, "remaining_attempts" => 1,
        "admission_identity" => { "source_pull_request_number" => 42, "base_commit_sha" => "b" * 40 })
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "accepts only reviewed amendment policy fields" do
    mapping, = one_shot_mapping_with_failed_run
    path = "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment"
    policy = { max_attempts: 2, evidence_validity: "version_bound" }

    post "#{path}/preview", params: { retry_policy: policy }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body

    post path, params: { retry_policy: policy }, headers:, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(mapping.policy_amendments.sole.retry_policy).not_to have_key("evidence_validity")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "rejects an invalid amendment allowance without an internal error" do
    mapping, = one_shot_mapping_with_failed_run

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment/preview",
      params: { retry_policy: { max_attempts: 9 } }, headers:, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("preview")).to include("eligible" => false, "reason" => "retry_policy_invalid")

    post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings/#{mapping.id}/policy_amendment",
      params: { retry_policy: { max_attempts: 9 } }, headers:, as: :json

    expect(response).to have_http_status(:bad_request)
    expect(response.body).to include("retry policy must use bounded reviewed allowances")
    expect(mapping.policy_amendments).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  context "with an explicitly reviewed multi-criterion replacement" do
    let(:batch_issue) { create(:issue, project:) }
    let(:batch_recipe) { create(:pre_commit_requirement, project:, account:) }
    let(:batch_entries) do
      batch_criteria.map do |criterion_key|
        { criterion_key:, stage: "merged_revision", phase: "release_deployment",
          target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
          target_key: batch_recipe.id, freshness_seconds: 60,
          retry_policy: { max_attempts: 1, max_renewals: 1 } }
      end
    end

    let(:old_mappings) do
      batch_entries.map do |entry|
        StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue: batch_issue,
          attributes: entry.merge(retry_policy: {}))
      end
    end
    let(:old_runs) do
      mappings = old_mappings
      source_pr = create(:issue, :pull_request, project:, parent_issue: batch_issue,
        github_state: "closed", pr_review_phase: "merged", merged_commit_sha: "a" * 40)
      mappings.map do |mapping|
        create(:agent_run, :completed, project:, issue: batch_issue, synthetic: true,
          goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, source_pull_request_number: source_pr.github_number,
          base_commit_sha: source_pr.merged_commit_sha, closeout_mapping_id: mapping.id,
          closeout_criterion_key: mapping.criterion_key, closeout_recipe_version: mapping.target_version,
          closeout_recipe_digest: mapping.target_digest,
          verification_result: { "closeout_verification" => {
            "mapping_id" => mapping.id, "criterion" => mapping.criterion_key,
            "source_issue_id" => batch_issue.id, "source_pr_number" => source_pr.github_number,
            "merged_commit_sha" => source_pr.merged_commit_sha, "recipe_version" => mapping.target_version,
            "recipe_digest" => mapping.target_digest, "outcome" => "passed", "recorded_at" => Time.current.iso8601
          } })
      end
    end

    def batch_criteria = [ "The report renders", "The export completes" ]

    def batch_assessment!
      create(:agent_run, :completed, project:, issue: batch_issue, goal: "analyze_issue",
        reconciliation: { "assessment" => {
          "source_revision" => PartialCloseouts::Assessment.source_revision_for(batch_issue),
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(batch_issue),
          "criteria" => batch_criteria.map { |criterion| { "criterion" => criterion, "state" => "unmet" } }, "gaps" => []
        } })
    end

    before do
      StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
      batch_assessment!
      old_runs
      batch_assessment!
    end

    it "replaces both reviewed mappings atomically while preserving receipts and real report staleness" do
      histories = old_runs.map(&:attributes)
      expect(PartialCloseouts::Assessment.call(batch_issue)).not_to be_stale

      expect {
        post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings",
          params: { issue_id: batch_issue.id, mappings: batch_entries }, headers:, as: :json
      }.not_to change(AgentRun, :count)

      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("mappings").map { |mapping| mapping.fetch("criterion_key") })
        .to match_array(batch_criteria)
      expect(old_mappings.map { |mapping| mapping.reload.status }).to eq(%w[superseded superseded])
      expect(project.staged_closeout_mappings.where(issue: batch_issue).approved.pluck(:revision, :reviewed_by_id))
        .to contain_exactly([ 2, owner.id ], [ 2, owner.id ])
      expect(old_runs.map { |run| run.reload.attributes }).to eq(histories)
      expect(PartialCloseouts::Assessment.call(batch_issue)).to be_stale
    end

    it "rejects an unavailable second target without retiring the first reviewed mapping" do
      entries = [ batch_entries.first, batch_entries.last.merge(target_key: -1) ]

      expect {
        post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings",
          params: { issue_id: batch_issue.id, mappings: entries }, headers:, as: :json
      }.not_to change(StagedCloseoutMapping, :count)

      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include("recipe is unavailable or unauthorized")
      expect(old_mappings.map { |mapping| mapping.reload.status }).to eq(%w[approved approved])
    end

    it "rejects changed intent rather than reusing a cached current assessment" do
      batch_issue.update!(body: "A changed acceptance requirement")

      expect {
        post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings",
          params: { issue_id: batch_issue.id, mappings: batch_entries }, headers:, as: :json
      }.not_to change(StagedCloseoutMapping, :count)

      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include("closeout assessment is stale")
      expect(old_mappings.map { |mapping| mapping.reload.status }).to eq(%w[approved approved])
    end

    it "rejects duplicate criteria without silently superseding an entry in the same review" do
      expect {
        post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings",
          params: { issue_id: batch_issue.id, mappings: [ batch_entries.first, batch_entries.first ] }, headers:, as: :json
      }.not_to change(StagedCloseoutMapping, :count)

      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include("duplicate mapping criteria")
      expect(old_mappings.map { |mapping| mapping.reload.status }).to eq(%w[approved approved])
    end

    it "does not allow a viewer to review a batch" do
      viewer = create(:user, :viewer, account:)
      token = "paid_pat_#{SecureRandom.urlsafe_base64(32)}"
      PersonalAccessToken.create!(user: viewer, account:, name: "Viewer batch", scopes: %w[inbox],
        token_digest: PersonalAccessToken.digest(token))

      expect {
        post "/api/v1/projects/#{project.id}/staged_closeout_adoption/mappings",
          params: { issue_id: batch_issue.id, mappings: batch_entries },
          headers: { "Authorization" => "Bearer #{token}" }, as: :json
      }.not_to change(StagedCloseoutMapping, :count)

      expect(response).to have_http_status(:forbidden)
      expect(old_mappings.map { |mapping| mapping.reload.status }).to eq(%w[approved approved])
    end

    it "supports the same atomic review through the signed-in operator endpoint" do
      sign_in owner

      expect {
        post "/projects/#{project.id}/staged_closeout_adoption/mappings",
          params: { issue_id: batch_issue.id, mappings: batch_entries }, as: :json
      }.not_to change(AgentRun, :count)

      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("mappings").map { |mapping| mapping.fetch("criterion_key") })
        .to match_array(batch_criteria)
      expect(old_mappings.map { |mapping| mapping.reload.status }).to eq(%w[superseded superseded])
    end
  end
end
