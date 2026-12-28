# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Issue cohort experiments" do
  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }
  let(:project) { create(:project, account:) }
  let(:prompt) { create(:prompt, :with_version, project:, slug: "coding.issue_implementation") }
  let(:repair) { create(:prompt, :with_version, project:, slug: "coding.pr_review_rebase") }
  let(:version) { create(:prompt_version, prompt:, version: 2) }

  before { sign_in user }

  # @spec PROMPT-EVOLUTION-008
  it "creates paired arms as a draft without enrolling work or changing defaults" do
    post prompt_ab_tests_path(prompt), params: { ab_test: {
      name: "Pre-publication review", assignment_unit: "issue", observation_window_days: 7,
      variant_version_ids: [ version.id ], repair_prompt_version_ids: {
        prompt.current_version_id.to_s => repair.current_version_id,
        version.id.to_s => repair.current_version_id
      }
    } }
    experiment = prompt.ab_tests.sole
    expect(response).to redirect_to(prompt_ab_test_path(prompt, experiment))
    expect(experiment).to be_draft
    expect(experiment.ab_test_variants.map(&:repair_prompt_version_id)).to eq([ repair.current_version_id ] * 2)
    expect(prompt.reload.current_version_id).not_to eq(version.id)
    expect(experiment.ab_test_cohorts).to be_empty
    get prompt_ab_test_path(prompt, experiment)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Issue delivery outcomes")
    expect(response.body).not_to include("Compare quality scores")
    get prompt_ab_test_path(prompt, experiment, format: :json)
    expect(response.parsed_body).to include("assignment_unit" => "issue", "observation_window_days" => 7)
  end

  # @spec PROMPT-EVOLUTION-007
  it "rejects repair versions from another project" do
    foreign = create(:prompt, :with_version, project: create(:project), slug: "coding.pr_review_rebase")
    expect do
      AbTests::Create.call(prompt:, name: "Bad scope", assignment_unit: "issue", variant_version_ids: [ version.id ],
        repair_prompt_version_ids: { prompt.current_version_id.to_s => foreign.current_version_id, version.id.to_s => foreign.current_version_id })
    end.to raise_error(ActiveRecord::RecordInvalid, /repair/i)
    expect(prompt.ab_tests).to be_empty
  end

  # @spec PROMPT-EVOLUTION-008
  it "does not expose another account’s experiment report" do
    foreign_prompt = create(:prompt, :with_version, project: create(:project), slug: "coding.issue_implementation")
    foreign = create(:ab_test, prompt: foreign_prompt, assignment_unit: "issue")
    get prompt_ab_test_path(foreign_prompt, foreign, format: :json)
    expect(response).to have_http_status(:not_found)
  end

  # @spec PROMPT-EVOLUTION-008
  it "renders validation errors for malformed repair selections" do
    post prompt_ab_tests_path(prompt), params: { ab_test: {
      name: "Invalid input", assignment_unit: "issue", variant_version_ids: [ version.id ],
      repair_prompt_version_ids: { prompt.current_version_id.to_s => { nested: "invalid" } }
    } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("Choose a valid repair version")
    expect(prompt.ab_tests).to be_empty
  end
end
