# frozen_string_literal: true

require "rails_helper"

RSpec.describe Project do
  let(:owner) { create(:user) }
  let(:account) { owner.account }
  let(:project) { create(:project, account:, created_by: owner) }
  let(:session) { create(:chat_session, account:, created_by: owner, project:) }
  let(:settings) { { "source_closure_automatic_max_attempts" => 7, "source_closure_operator_max_attempts" => 2 } }

  def update_settings(user: owner, project_id: project.id, values: settings)
    Tools::UpdateProjectSettings.new(user:, session:).call(project_id:, settings: values, confirmed: true)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "persists separate limits and returns effective defaults when overrides are cleared" do
    result = update_settings
    expect(result).to include(source_closure_automatic_max_attempts: 7, source_closure_operator_max_attempts: 2)
    expect(project.reload).to have_attributes(source_closure_automatic_max_attempts: 7, source_closure_operator_max_attempts: 2)
    result = update_settings(values: settings.transform_values { nil })
    expect(result).to include(effective_source_closure_automatic_max_attempts: 5, effective_source_closure_operator_max_attempts: 5)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "preserves tenant and authorization boundaries" do
    other = create(:project)
    expect { update_settings(project_id: other.id) }.to raise_error(ActiveRecord::RecordNotFound)
    viewer = create(:user, :viewer, account:)
    expect { update_settings(user: viewer) }.to raise_error(Pundit::NotAuthorizedError)
    expect { update_settings(values: settings.merge("source_closure_operator_max_attempts" => 0)) }
      .to raise_error(ActiveRecord::RecordInvalid)
  end

  describe "settings form", type: :request do
    before do
      sign_in owner
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}")
        .to_return(status: 200, body: { full_name: project.full_name, fork: false }.to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}/contents/.paid/screenshots.yml")
        .to_return(status: 404, body: "{}", headers: { "Content-Type" => "application/json" })
    end

    # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
    it "updates both limits through the authorized form and renders validation failures" do
      patch project_path(project), params: { project: settings }
      expect(response).to have_http_status(:redirect)
      expect(project.reload).to have_attributes(source_closure_automatic_max_attempts: 7, source_closure_operator_max_attempts: 2)
      patch project_path(project), params: { project: { source_closure_operator_max_attempts: 0 } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include('name="project[source_closure_automatic_max_attempts]"', 'name="project[source_closure_operator_max_attempts]"')
      expect(project.reload.source_closure_operator_max_attempts).to eq(2)
    end
  end
end
