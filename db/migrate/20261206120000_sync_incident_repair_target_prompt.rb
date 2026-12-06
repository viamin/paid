# frozen_string_literal: true

class SyncIncidentRepairTargetPrompt < ActiveRecord::Migration[8.1]
  CHANGE_NOTES = "Require an assessable repair target for exception-generated issues"
  PROMPT_SLUG = "goal.enhance_issue"
  VARIABLES = [
    { "name" => "base_prompt", "required" => true, "description" => "The base prompt this augmentation extends" },
    { "name" => "repo", "required" => true, "description" => "Repository full_name (owner/repo)" },
    { "name" => "issue_number", "required" => true, "description" => "GitHub issue number" }
  ].freeze

  def up
    TenantContext.with_system_access do
      prompt = Prompt.global.find_by(slug: PROMPT_SLUG)
      next unless prompt

      template = Activities::RunAgentActivity::FALLBACK_ENHANCE_ISSUE_GOAL_PROMPT
      next if prompt.current_version&.template.to_s&.strip == template.strip && prompt.current_version.variables == VARIABLES

      prompt.create_version!(template:, variables: VARIABLES, created_by: "migration", change_notes: CHANGE_NOTES)
    end
  end

  def down; end
end
