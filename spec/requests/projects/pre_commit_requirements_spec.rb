# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Projects::PreCommitRequirements" do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:github_token) { create(:github_token, account: account) }
  let(:project) { create(:project, account: account, github_token: github_token) }

  describe "acceptance-only recipes" do
    before do
      user.add_role(:admin, account)
      sign_in user
    end

    # @spec QUALITY-LOOPS-010
    it "persists the authorized execution choice and exposes it to the same caller" do
      post project_pre_commit_requirements_path(project), params: { pre_commit_requirement: {
        name: "focused acceptance", command: "bin/acceptance", check_type: "test_suite", run_before_commit: false
      } }
      requirement = project.pre_commit_requirements.find_by!(name: "focused acceptance")

      get project_pre_commit_requirement_path(project, requirement, format: :json)

      expect(response.parsed_body.fetch("run_before_commit")).to be(false)
      get project_pre_commit_requirements_path(project)
      expect(response.body).to include("Run before commits")
    end
  end

  describe "reviewed native execution limits" do
    before do
      user.add_role(:admin, account)
      sign_in user
    end

    # @spec QUALITY-LOOPS-010
    it "shows the execution choice and status on the dedicated mutation and Warden forms" do
      create(:pre_commit_requirement, :mutation_test, project:, account:, run_before_commit: false)
      create(:pre_commit_requirement, project:, account:, name: "warden_scan", check_type: "security_scan", run_before_commit: false)

      get project_pre_commit_requirements_path(project)
      document = Nokogiri::HTML(response.body)
      toggles = [ document.at_css("#mutation_test_run_before_commit"), document.at_css("#warden_scan_run_before_commit") ]

      expect(toggles).to all(be_present)
      expect(toggles.map { |toggle| toggle["checked"] }).to eq([ nil, nil ])
      expect(document.text.scan("Acceptance and requested checks only").size).to eq(2)
    end

    # @spec PARTIAL-CLOSEOUT-059
    it "persists and returns an authorized finite limit" do
      post project_pre_commit_requirements_path(project), params: { pre_commit_requirement: {
        name: "cold Rails check", command: "bundle exec rspec", check_type: "test_suite", native_timeout_seconds: 600
      } }

      requirement = project.pre_commit_requirements.find_by!(name: "cold Rails check")
      get project_pre_commit_requirement_path(project, requirement, format: :json)

      expect(response.parsed_body.fetch("native_timeout_seconds")).to eq(600)
    end

    # @spec PARTIAL-CLOSEOUT-059
    it "refuses an execution limit beyond the cleanup headroom" do
      post project_pre_commit_requirements_path(project), params: { pre_commit_requirement: {
        name: "unbounded check", command: "true", check_type: "test_suite", native_timeout_seconds: 901
      } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(project.pre_commit_requirements.find_by(name: "unbounded check")).to be_nil
    end
  end

  describe "GET /projects/:project_id/pre_commit_requirements" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get project_pre_commit_requirements_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as admin" do
      before do
        user.add_role(:admin, account)
        sign_in user
      end

      it "renders the index page" do
        get project_pre_commit_requirements_path(project)
        expect(response).to have_http_status(:ok)
      end

      it "renders the default mutation test command hint" do
        get project_pre_commit_requirements_path(project)
        expect(response.body).to include("bundle exec mutant run --results-dir .mutant/results --since HEAD~1")
      end

      it "does not offer performance measurements without a structured recipe editor" do # @spec PARTIAL-CLOSEOUT-042
        get project_pre_commit_requirements_path(project)

        expect(response.body).not_to include(%(value="performance_measurement"))
      end

      it "renders the warden security scan fieldset with its default command" do # @spec QUALITY-LOOPS-007
        get project_pre_commit_requirements_path(project)

        expect(response.body).to include("Security Scan (Warden)")
        expect(response.body).to include("Save Security Scan")
        expect(response.body).to include("warden-scan")
      end

      it "lists unrelated security_scan requirements while hiding the managed warden one" do # @spec QUALITY-LOOPS-007
        create(:pre_commit_requirement, :project_level, project: project,
          name: "brakeman", check_type: "security_scan", command: "bin/brakeman")
        create(:pre_commit_requirement, :warden_scan, :project_level, project: project)

        get project_pre_commit_requirements_path(project)

        expect(response.body).to include("brakeman")
        expect(response.body).to include("bin/brakeman")
        expect(response.body).not_to include(">warden_scan</h3>")
        expect(response.body.scan(/value="Save Security Scan"/).length).to eq(1)
      end

      it "still lists a warden_scan requirement whose check_type is not security_scan" do # @spec QUALITY-LOOPS-007
        other_warden = create(:pre_commit_requirement, :project_level, project: project,
          name: "warden_scan", check_type: "shell_command", command: "bin/warden-cli")

        get project_pre_commit_requirements_path(project)

        expect(response.body).to include(other_warden.command)
        expect(response.body).to include(">warden_scan</h3>")
        expect(response.body.scan(/value="Save Security Scan"/).length).to eq(1)
      end
    end

    context "when authenticated as member" do
      let(:member) { create(:user, :member, account: account) }

      before do
        create(:user, account: account) # absorb owner role
        sign_in member
      end

      it "renders the index page" do
        get project_pre_commit_requirements_path(project)
        expect(response).to have_http_status(:ok)
      end

      # @spec QUALITY-LOOPS-010
      it "shows acceptance-only status for specialized recipes without offering edits" do
        create(:pre_commit_requirement, :mutation_test, project:, account:, run_before_commit: false)
        create(:pre_commit_requirement, project:, account:, name: "warden_scan", check_type: "security_scan", run_before_commit: false)

        get project_pre_commit_requirements_path(project)

        expect(Nokogiri::HTML(response.body).text.scan("Acceptance and requested checks only").size).to eq(2)
        expect(response.body).not_to include("Save Mutation Testing", "Save Security Scan")
      end

      it "does not render management controls" do
        create(:pre_commit_requirement, account: account, project: project, name: "lint")

        get project_pre_commit_requirements_path(project)

        expect(response.body).not_to include("Save Mutation Testing")
        expect(response.body).not_to include("Save Security Scan")
        expect(response.body).not_to include("Add Requirement")
        expect(response.body).not_to include("Delete")
      end
    end
  end

  describe "POST /projects/:project_id/pre_commit_requirements" do
    let(:valid_params) do
      {
        pre_commit_requirement: {
          name: "lint", command: "bin/lint", check_type: "shell_command",
          failure_behavior: "block", position: 0
        }
      }
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        post project_pre_commit_requirements_path(project), params: valid_params
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as admin" do
      before do
        user.add_role(:admin, account)
        sign_in user
      end

      it "creates a pre-commit requirement" do
        expect {
          post project_pre_commit_requirements_path(project), params: valid_params
        }.to change(PreCommitRequirement, :count).by(1)

        expect(response).to redirect_to(project_pre_commit_requirements_path(project))
        req = project.pre_commit_requirements.last
        expect(req.name).to eq("lint")
        expect(req.account).to eq(account)
      end

      it "re-renders the form with errors on invalid params" do
        post project_pre_commit_requirements_path(project),
          params: { pre_commit_requirement: { name: "", command: "", check_type: "shell_command" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("error")
      end

      it "creates a mutation_test requirement with warn default" do
        params = {
          pre_commit_requirement: {
            name: "mutant", command: "bundle exec mutant run", check_type: "mutation_test",
            failure_behavior: "warn", position: 1
          }
        }

        expect {
          post project_pre_commit_requirements_path(project), params: params
        }.to change(PreCommitRequirement, :count).by(1)

        req = project.pre_commit_requirements.last
        expect(req.check_type).to eq("mutation_test")
        expect(response).to redirect_to(project_pre_commit_requirements_path(project))
      end

      it "creates a warden_scan security requirement via the dedicated fieldset" do # @spec QUALITY-LOOPS-007
        params = {
          pre_commit_requirement: {
            name: "warden_scan", command: "warden-scan", check_type: "security_scan",
            failure_behavior: "warn", position: 1, enabled: true
          }
        }

        expect {
          post project_pre_commit_requirements_path(project), params: params
        }.to change(PreCommitRequirement, :count).by(1)

        req = project.pre_commit_requirements.find_by(name: "warden_scan")
        expect(req.check_type).to eq("security_scan")
        expect(req).to be_enabled
        expect(req.failure_behavior).to eq("warn")
        expect(response).to redirect_to(project_pre_commit_requirements_path(project))
      end
    end

    context "when authenticated as member" do
      let(:member) { create(:user, :member, account: account) }

      before do
        create(:user, account: account) # absorb owner role
        sign_in member
      end

      it "redirects with authorization error" do
        post project_pre_commit_requirements_path(project), params: valid_params
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end

    context "when authenticated as viewer" do
      let(:viewer) { create(:user, :viewer, account: account) }

      before do
        create(:user, account: account) # absorb owner role
        sign_in viewer
      end

      it "redirects with authorization error" do
        post project_pre_commit_requirements_path(project), params: valid_params
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "PATCH /projects/:project_id/pre_commit_requirements/:id" do
    let!(:requirement) do
      create(:pre_commit_requirement, account: account, project: project, name: "lint")
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        patch project_pre_commit_requirement_path(project, requirement),
          params: { pre_commit_requirement: { name: "updated-lint" } }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as admin" do
      before do
        user.add_role(:admin, account)
        sign_in user
      end

      it "updates the requirement" do
        patch project_pre_commit_requirement_path(project, requirement),
          params: { pre_commit_requirement: { name: "updated-lint" } }

        expect(response).to redirect_to(project_pre_commit_requirements_path(project))
        expect(requirement.reload.name).to eq("updated-lint")
      end

      it "re-renders the persisted requirement form with the update route on invalid params" do
        patch project_pre_commit_requirement_path(project, requirement),
          params: { pre_commit_requirement: { name: "", command: "" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include(%(action="#{project_pre_commit_requirement_path(project, requirement)}"))
      end

      it "keeps mutation test errors out of the generic requirement form" do
        mutation_requirement = create(:pre_commit_requirement,
          account: account,
          project: project,
          name: "mutation_test",
          check_type: "mutation_test",
          command: PreCommitRequirement::MUTATION_TEST_DEFAULT_COMMAND)

        patch project_pre_commit_requirement_path(project, mutation_requirement),
          params: { pre_commit_requirement: { command: "" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("prevented mutation testing from being saved")
        expect(response.body).to include("Save Mutation Testing")
        expect(response.body).to include("Add Requirement")
        expect(response.body).not_to include("Update Requirement")
      end

      it "keeps warden security scan errors inside the warden fieldset" do # @spec QUALITY-LOOPS-007
        warden_requirement = create(:pre_commit_requirement, :warden_scan, :project_level, project: project)

        patch project_pre_commit_requirement_path(project, warden_requirement),
          params: { pre_commit_requirement: { command: "" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("prevented the security scan from being saved")
        expect(response.body).to include("Save Security Scan")
        expect(response.body).to include("Add Requirement")
        expect(response.body).not_to include("Update Requirement")
      end
    end

    context "when authenticated as member" do
      let(:member) { create(:user, :member, account: account) }

      before do
        create(:user, account: account) # absorb owner role
        sign_in member
      end

      it "redirects with authorization error" do
        patch project_pre_commit_requirement_path(project, requirement),
          params: { pre_commit_requirement: { name: "hacked" } }
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "DELETE /projects/:project_id/pre_commit_requirements/:id" do
    let!(:requirement) do
      create(:pre_commit_requirement, account: account, project: project, name: "lint")
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        delete project_pre_commit_requirement_path(project, requirement)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as admin" do
      before do
        user.add_role(:admin, account)
        sign_in user
      end

      it "destroys the requirement" do
        expect {
          delete project_pre_commit_requirement_path(project, requirement)
        }.to change(PreCommitRequirement, :count).by(-1)

        expect(response).to redirect_to(project_pre_commit_requirements_path(project))
      end
    end

    context "when authenticated as member" do
      let(:member) { create(:user, :member, account: account) }

      before do
        create(:user, account: account) # absorb owner role
        sign_in member
      end

      it "redirects with authorization error" do
        delete project_pre_commit_requirement_path(project, requirement)
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end
end
