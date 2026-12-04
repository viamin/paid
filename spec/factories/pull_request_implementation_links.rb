# frozen_string_literal: true

FactoryBot.define do
  factory :pull_request_implementation_link do
    pull_request { association :issue, :pull_request, project: issue.project }
    issue
    evidence { "closing_reference" }
  end
end
