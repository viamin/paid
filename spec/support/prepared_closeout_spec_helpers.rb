# frozen_string_literal: true

# Builds the actual reviewed mapping behind image-verifier component fixtures.
module PreparedCloseoutSpecHelpers
  def pin_prepared_closeout_fixture!(run:, image:, retry_policy: { "max_attempts" => 1 }, environment_class: nil)
    project = run.project
    FeatureFlags.enable!(:automation_phases, project:)
    FeatureFlags.enable!(:prepared_closeout_dependencies, project:)
    project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
    maintainer = create(:user, :owner, account: project.account)
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
    target = run.base_commit_sha.presence || "c" * 40
    source = create(:issue, :pull_request, project:, parent_issue: run.issue,
      github_state: "closed", pr_review_phase: "merged", merged_commit_sha: target)
    criterion = "Prepared native evidence"
    inventory = [ { "id" => PartialCloseouts::Assessment.inventory_id(issue: run.issue,
      intent_revision: PartialCloseouts::Assessment.intent_revision_for(run.issue), criterion:), "criterion" => criterion } ]
    assessment_run = create(:agent_run, :completed, project:, issue: run.issue, goal: "analyze_issue")
    assessment_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(assessment_run, {
      "criterion_inventory" => inventory, "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(run.issue),
      "criteria" => [ { "criterion" => criterion, "state" => "unmet" } ], "gaps" => []
    }) })
    recipe = create(:pre_commit_requirement, project:, account: project.account, enabled: true, command: "bin/check")
    mapping = StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: run.issue, attributes: {
      criterion_key: criterion, stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60, retry_policy:, environment_class:
    })
    run.update!(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true, status: "running",
      source_pull_request_number: source.github_number, base_commit_sha: target,
      closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest)
    snapshot = ReviewDependencyImages::Selection.for_closeout(project:, image_id: image.id)
    identity = ReviewDependencyImages::CloseoutSelection.identity_for!(run)
    run.update!(external_metadata: run.external_metadata.merge(
      ReviewDependencyImages::Selection::KEY => snapshot,
      ReviewDependencyImages::CloseoutSelection::KEY => identity.merge("status" => "selected", "container_host" => snapshot["host"],
        "agent_image_id" => image.id, "dependency_key" => ReviewDependencyImages::Manifest.new(snapshot["manifest"]).key)
    ))
    mapping
  end
end
