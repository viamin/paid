# frozen_string_literal: true

require "rails_helper"
require "open3"
require "fileutils"
require Rails.root.join("db/migrate/20261127192601_validate_dispatch_circuit_breakers_last_probe_run_foreign_key")
require Rails.root.join("db/migrate/20261127193120_validate_projects_github_installation_foreign_key")
require Rails.root.join("db/migrate/20261127193520_validate_projects_git_push_fallback_token_foreign_key")
require Rails.root.join("db/migrate/20261127193736_validate_chat_sessions_clarifying_question_issue_foreign_key")
require Rails.root.join("db/migrate/20261127193848_validate_feature_intent_decisions_source_agent_run_foreign_key")
require Rails.root.join("db/migrate/20261127193957_validate_chat_sessions_feature_intent_foreign_key")
require Rails.root.join("db/migrate/20261127194149_validate_project_delegation_postures_level_constraint")

RSpec.describe "Retained constraint schema export" do
  self.use_transactional_tests = false

  it "validates all seven retained constraints and exports the Rails-generated schema" do
    expect(Rails.env).to be_test
    expect(ENV.fetch("GITHUB_ACTIONS")).to eq("true")
    expect(ActiveRecord::Base.connection.current_database).to eq("paid_test")

    migrations = [
      ValidateDispatchCircuitBreakersLastProbeRunForeignKey,
      ValidateProjectsGithubInstallationForeignKey,
      ValidateProjectsGitPushFallbackTokenForeignKey,
      ValidateChatSessionsClarifyingQuestionIssueForeignKey,
      ValidateFeatureIntentDecisionsSourceAgentRunForeignKey,
      ValidateChatSessionsFeatureIntentForeignKey,
      ValidateProjectDelegationPosturesLevelConstraint
    ]
    ActiveRecord::Migration.suppress_messages do
      migrations.each { |migration| migration.new.migrate(:up) }
    end

    names = [
      [ :dispatch_circuit_breakers, "last_probe_run_id", "agent_runs", :nullify ],
      [ :projects, "github_installation_id", "github_installations", nil ],
      [ :projects, "git_push_fallback_token_id", "github_tokens", nil ],
      [ :chat_sessions, "clarifying_question_issue_id", "issues", nil ],
      [ :feature_intent_decisions, "source_agent_run_id", "agent_runs", nil ],
      [ :chat_sessions, "feature_intent_id", "feature_intents", nil ]
    ].map do |table, column, target, delete_action|
      reference = ActiveRecord::Base.connection.foreign_keys(table).find { |key| key.column == column }
      expect(reference).not_to be_nil
      expect(reference.to_table).to eq(target)
      expect(reference.on_delete).to eq(delete_action)
      reference.name
    end
    names << "chk_project_delegation_postures_level"
    constraints = ActiveRecord::Base.connection.select_all(<<~SQL).to_a
      SELECT conname, convalidated, pg_get_constraintdef(oid) AS definition
      FROM pg_constraint WHERE connamespace = 'public'::regnamespace
        AND conname IN (#{names.map { |name| ActiveRecord::Base.connection.quote(name) }.join(", ")})
      ORDER BY conname
    SQL
    expect(constraints.map { |row| row.fetch("conname") }).to match_array(names)
    expect(constraints).to all(include("convalidated" => true))

    output, error, status = Open3.capture3("bundle", "exec", "rails", "db:schema:dump")
    expect(status.success?).to be(true), "#{output}#{error}"
    destination = Rails.root.join("tmp/test_prof")
    FileUtils.mkdir_p(destination)
    FileUtils.cp(Rails.root.join("db/schema.rb"), destination.join("generated-primary-schema.rb"))
    File.write(destination.join("validated-constraints.json"), JSON.pretty_generate(constraints))
  end
end
