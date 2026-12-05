# frozen_string_literal: true

require "rails_helper"

RSpec.describe Inbox::ClarifyingQuestionPage do
  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: user) }
  let(:questions) { [ "What should happen?" ] }

  # @spec OPERATOR-INBOX-028
  it "keeps entry payloads to a fixed candidate batch while every item remains reachable" do
    issues = create_list(:issue, 76, :needs_input, project:, needs_input_questions: questions)
    pages, queries = pages_for(issues)

    expect(pages.first.entries.size).to eq(25)
    expect(pages.first.next_page).to eq(2)
    expect(pages[1].entries.size).to eq(25)
    expect(pages[2].entries.size).to eq(25)
    expect(pages.last.entries.map(&:id)).to eq([ "clarifying_questions:#{issues.last.id}" ])
    expect(page(100).last_page).to eq(4)
    expect(pages.flat_map { |page| page.entries.map(&:id) }).to match_array(issues.map { |issue| "clarifying_questions:#{issue.id}" })
    expect(queries.grep(/FROM "issues"/)).to include(a_string_matching(/LIMIT \$\d+/))
  end

  # @spec OPERATOR-INBOX-028
  it "does not expose a requested project outside the user's inbox visibility" do
    other_project = create(:project, :inactive, account:, created_by: create(:user, account:))
    other_project.update_column(:active, true)
    create(:issue, :needs_input, project: other_project, needs_input_questions: questions)

    result = described_class.call(user:, projects: [ other_project ], sort: "oldest",
      scope: Inbox::Queue::ACTIONABLE_SCOPE, query: {}, page: 1)

    expect(result.entries).to be_empty
  end

  def pages_for(_issues)
    queries = []
    subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }
    first = nil
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { first = page(1) }
    [ [ first, page(2), page(3), page(4) ], queries ]
  end

  def page(number)
    described_class.call(user:, projects: [ project ], sort: "oldest",
      scope: Inbox::Queue::ACTIONABLE_SCOPE, query: {}, page: number)
  end
end
