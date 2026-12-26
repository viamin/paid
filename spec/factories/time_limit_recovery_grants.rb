# frozen_string_literal: true

FactoryBot.define do
  factory :time_limit_recovery_grant do
    account { project.account }
    project
    issue { association :issue, project: }
    agent_run { association :agent_run, :timeout, project:, issue:, goal: "create_pr", guardrail_violation_type: "time_limit" }
    granted_by { association :user, account: }
    status { "granted" }
    evidence { {} }
    successor_agent_run { association :agent_run, project:, issue: }

    trait :refused do
      status { "refused" }
      reason { "recoverable_work_present" }
      successor_agent_run { nil }
    end
  end
end
