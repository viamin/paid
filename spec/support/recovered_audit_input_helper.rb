# frozen_string_literal: true

# Fixtures for a bounded audit input that was incomplete when it was
# assessed and complete now.
module RecoveredAuditInputHelper
  # Records the assessment an incomplete bounded input produced. The report
  # keeps its own revisions, criteria, and failure history.
  def record_incomplete_input_assessment!(project:, issue:, reasons: [ "merged_pr_body_truncated" ],
    components: nil, criteria: [ { "criterion" => "the bounded acceptance check", "state" => "unknown" } ])
    run = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue",
      pull_request_url: nil, pull_request_number: nil, result_commit_sha: nil)
    coverage = { "complete" => false, "reasons" => reasons, "warnings" => [] }
    coverage["components"] = components if components
    assessment = PartialCloseouts::Assessment.snapshot(run, {
      "criteria" => criteria, "gaps" => [], "input_coverage" => coverage
    })
    run.update!(reconciliation: { "assessment" => assessment })
    run
  end

  # Records the assessment a complete bounded input produced, with criteria
  # that are not satisfied.
  def record_complete_input_assessment!(project:, issue:, criteria: [ { "criterion" => "the bounded acceptance check", "state" => "unknown" } ])
    run = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue",
      pull_request_url: nil, pull_request_number: nil, result_commit_sha: nil)
    intent_revision = PartialCloseouts::Assessment.intent_revision_for(issue)
    inventory = criteria.map do |criterion|
      text = criterion.fetch("criterion")
      { "id" => PartialCloseouts::Assessment.inventory_id(issue:, intent_revision:, criterion: text), "criterion" => text }
    end
    assessment = PartialCloseouts::Assessment.snapshot(run, {
      "criterion_inventory" => inventory, "criterion_inventory_source_revision" => intent_revision,
      "criteria" => criteria, "gaps" => [],
      "input_coverage" => { "complete" => true, "reasons" => [], "warnings" => [] }
    })
    run.update!(reconciliation: { "assessment" => assessment })
    run
  end
end

RSpec.configure do |config|
  config.include RecoveredAuditInputHelper
end
