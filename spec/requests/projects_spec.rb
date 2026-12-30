# frozen_string_literal: true

require "rails_helper"
require "temporalio/client"
require "ostruct"

RSpec.describe "Projects" do
  # @spec TEST-SUITE-017
  let_it_be(:account, refind: true) do
    TenantContext.with_system_access { create(:account) }
  end
  let_it_be(:baseline_user, refind: true) do
    TenantContext.with_system_access { create(:user, account: account) }
  end
  let(:user) { baseline_user.tap { |record| record.account = account } }
  let(:github_token) { create(:github_token, account: account) }

  let(:empty_screenshot_repo_config_result) do
    Projects::Screenshots::RepoConfig::Result.new(config: {}, content: nil, error: nil)
  end

  def empty_upstream_prefill
    Projects::ForkParentPrefill::Prefill.unavailable("not_stubbed")
  end

  def screenshot_repo_config_result(config: {}, content: nil, error: nil)
    Projects::Screenshots::RepoConfig::Result.new(config: config, content: content, error: error)
  end

  def publish_dependabot_ingestion_notification(project, reason:)
    Notifications::Publish.call(
      account: project.account, source: "dependabot_alert_coverage_ingestion", subject: project,
      severity: :error, blocking: true, nav_section: "projects",
      title: "Dependabot alerts are disabled for this repository", description: "Disabled",
      metadata: { project_id: project.id, reason: reason }
    )
  end

  # Asserts every pr_target-gated wrapper carries opacity-50 when upstream is
  # selected. The matchers tolerate either order for class= and data-attribute=.
  def assert_gated_sections_greyed_out(body)
    pr_target_gated_attributes.each do |attr|
      expect(body).to include(%(data-attribute="#{attr}"))
      matcher = /<[^>]+data-attribute="#{attr}"[^>]*opacity-50|<[^>]+class="[^"]*opacity-50[^"]*"[^>]*data-attribute="#{attr}"/m
      expect(body).to match(matcher),
        "expected attribute=#{attr} wrapper to apply opacity-50 when pr_target=upstream"
    end
  end

  def pr_target_gated_attributes
    %w[
      owner_reviewer_login
      auto_merge_mode
      max_draft_review_rounds
      max_pr_auto_continue_tokens
      pr_approval_escalation_hours
      review_settings
      auto_add_labels_enabled
      sync_labels_to_github
      automation_on_label_enabled
      screenshot_settings
    ]
  end

  # Stubs the Docker backend (an external dependency) so preview teardown in the
  # request flow can be observed without a live Docker daemon, and records the
  # container id it reports as running so the removal can be asserted.
  def stub_preview_container_removal(container_id)
    container = instance_double(Docker::Container, info: { "State" => { "Running" => true } })
    backend = instance_double(Containers::Backends::Base)
    allow(backend).to receive(:get_container).with(container_id).and_return(container)
    allow(backend).to receive(:stop_container)
    allow(backend).to receive(:delete_container)
    allow(Containers).to receive(:backend).and_return(backend)
    @stubbed_preview_backend = backend
  end

  attr_reader :stubbed_preview_backend

  # Like +stub_preview_container_removal+ but accepts removal of any container
  # id, for flows that tear down more than one in-flight preview session.
  def stub_preview_container_removal_for_any
    container = instance_double(Docker::Container, info: { "State" => { "Running" => true } })
    backend = instance_double(Containers::Backends::Base)
    allow(backend).to receive(:get_container).and_return(container)
    allow(backend).to receive(:stop_container)
    allow(backend).to receive(:delete_container)
    allow(Containers).to receive(:backend).and_return(backend)
    @stubbed_preview_backend = backend
  end

  # Asserts the preview's live infrastructure was actually torn down: the tunnel
  # port reservation is released back to the pool and the container removed, not
  # just the session row updated.
  def expect_preview_infrastructure_torn_down(reservation:)
    expect(PreviewTunnelPortReservation.exists?(reservation.id)).to be(false)
    expect(stubbed_preview_backend).to have_received(:delete_container)
      .with(anything, force: true, v: true)
  end

  def enqueued_preview_job_arg
    job = ActiveJob::Base.queue_adapter.enqueued_jobs.find { |j| j[:job] == PreviewSessions::ProvisionJob }
    job[:args]
  end

  describe "GET /projects" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get projects_path
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "renders the index page" do
        get projects_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Projects")
      end

      it "shows the user's projects" do
        create(:project, account: account, github_token: github_token, name: "My Project")
        get projects_path
        expect(response.body).to include("My Project")
      end

      it "does not show projects from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, account: other_account)
        create(:project, account: other_account, github_token: other_token, name: "Other Project")
        get projects_path
        expect(response.body).not_to include("Other Project")
      end

      it "shows status indicators for active projects" do
        create(:project, account: account, github_token: github_token)
        get projects_path
        expect(response.body).to include("Active")
      end

      it "shows status indicators for inactive projects" do
        create(:project, :inactive, account: account, github_token: github_token)
        get projects_path
        expect(response.body).to include("Inactive")
      end

      it "displays project metrics" do
        project = create(:project, :with_metrics, account: account, github_token: github_token)
        create_list(:agent_run, 3, project: project)
        get projects_path
        expect(response.body).to include(">3</span> runs")
        expect(response.body).to include("$15.00")
      end

      it "shows sort controls" do
        create(:project, account: account, github_token: github_token)
        get projects_path
        expect(response.body).to include("Sort by:")
        expect(response.body).to include("Paid Activity")
        expect(response.body).to include("GitHub Activity")
        expect(response.body).to include("Name")
      end

      it "shows the detected project type as a badge" do
        create(:project, account: account, github_token: github_token, primary_language: "Ruby")
        get projects_path
        expect(response.body).to include("Ruby on Rails")
      end

      it "maps other languages to their project-type label" do
        create(:project, account: account, github_token: github_token, primary_language: "Elixir")
        get projects_path
        expect(response.body).to include("Phoenix / Elixir")
      end

      it "does not show a project type badge when no language is detected" do
        create(:project, account: account, github_token: github_token, primary_language: nil)
        get projects_path
        expect(response.body).not_to include("Ruby on Rails")
      end

      it "shows auto-pick toggle on project cards" do
        create(:project, account: account, github_token: github_token, auto_pick_enabled: false)
        get projects_path
        expect(response.body).to include("Auto-Pick")
        expect(response.body).to include("bg-gray-100 text-gray-600")
      end

      it "shows auto-pick enabled state on project cards" do
        create(:project, account: account, github_token: github_token, auto_pick_enabled: true)
        get projects_path
        expect(response.body).to include("Auto-Pick")
        expect(response.body).to include("bg-green-100 text-green-700")
      end

      it "shows auto-pick status but no toggle controls for viewers" do
        viewer_user = create(:user, :viewer, account: account)
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: true)

        sign_out user
        sign_in viewer_user

        get projects_path

        expect(response.body).to include("Auto-Pick")
        expect(response.body).to include("bg-green-100 text-green-700")
        expect(response.body).not_to include(toggle_auto_pick_project_path(project))
      end

      it "shows auto-merge toggle on project cards" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "off")
        get projects_path
        expect(response.body).to match(/Auto-Merge[\s\S]*?bg-gray-100 text-gray-600/)
        expect(response.body).to include(toggle_auto_merge_project_path(project))
      end

      it "shows auto-merge enabled state on project cards" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "all")
        get projects_path
        expect(response.body).to match(/Auto-Merge[\s\S]*?bg-green-100 text-green-700/)
        expect(response.body).to include(toggle_auto_merge_project_path(project))
      end

      it "shows auto-merge status but no toggle controls for viewers" do
        viewer_user = create(:user, :viewer, account: account)
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "all")

        sign_out user
        sign_in viewer_user

        get projects_path

        expect(response.body).to match(/Auto-Merge[\s\S]*?bg-green-100 text-green-700/)
        expect(response.body).not_to include(toggle_auto_merge_project_path(project))
      end

      it "sorts projects by name ascending via Ransack sort params" do
        create(:project, account: account, github_token: github_token, name: "Zebra")
        create(:project, account: account, github_token: github_token, name: "Alpha")

        get projects_path, params: { q: { s: "name asc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index("Alpha")).to be < response.body.index("Zebra")
      end

      it "sorts projects by name descending via Ransack sort params" do
        create(:project, account: account, github_token: github_token, name: "Alpha")
        create(:project, account: account, github_token: github_token, name: "Zebra")

        get projects_path, params: { q: { s: "name desc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index("Zebra")).to be < response.body.index("Alpha")
      end

      it "sorts projects by last_agent_run_at via Ransack sort params" do
        old_project = create(:project, account: account, github_token: github_token, name: "Old Project", last_agent_run_at: 2.days.ago)
        new_project = create(:project, account: account, github_token: github_token, name: "New Project", last_agent_run_at: 1.hour.ago)

        get projects_path, params: { q: { s: "last_agent_run_at desc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(new_project.name)).to be < response.body.index(old_project.name)
      end

      it "sorts projects by last_github_activity_at via Ransack sort params" do
        old_project = create(:project, account: account, github_token: github_token, name: "Old GH Project", last_github_activity_at: 3.days.ago)
        new_project = create(:project, account: account, github_token: github_token, name: "New GH Project", last_github_activity_at: 1.hour.ago)

        get projects_path, params: { q: { s: "last_github_activity_at desc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(new_project.name)).to be < response.body.index(old_project.name)
      end

      it "sorts projects with NULL last_agent_run_at to the end in descending order" do
        null_project = create(:project, account: account, github_token: github_token, name: "No Activity", last_agent_run_at: nil)
        active_project = create(:project, account: account, github_token: github_token, name: "Has Activity", last_agent_run_at: 1.hour.ago)

        get projects_path, params: { q: { s: "last_agent_run_at desc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(active_project.name)).to be < response.body.index(null_project.name)
      end

      it "sorts projects with NULL last_github_activity_at to the end in ascending order" do
        null_project = create(:project, account: account, github_token: github_token, name: "No GH Activity", last_github_activity_at: nil)
        active_project = create(:project, account: account, github_token: github_token, name: "Has GH Activity", last_github_activity_at: 1.hour.ago)

        get projects_path, params: { q: { s: "last_github_activity_at asc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(active_project.name)).to be < response.body.index(null_project.name)
      end

      it "defaults to last_agent_run_at desc when no sort is specified" do
        old_project = create(:project, account: account, github_token: github_token, name: "Older Project", last_agent_run_at: 2.days.ago)
        new_project = create(:project, account: account, github_token: github_token, name: "Newer Project", last_agent_run_at: 1.hour.ago)

        get projects_path

        expect(response).to have_http_status(:ok)
        expect(response.body.index(new_project.name)).to be < response.body.index(old_project.name)
      end
    end
  end

  describe "project dashboard metrics" do
    before { sign_in user }

    # @spec PROJECT-DASHBOARD-METRICS-001
    it "shows cached metrics to a project viewer" do
      project = create(:project, account: account, github_token: github_token)
      allow(ProjectDashboardMetrics::Snapshot).to receive(:fetch).with(project: project).and_return(
        average_merge_seconds: 7200, average_ci_seconds: 600, average_tokens_per_pr: 12_345
      )

      get project_path(project)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Average merge time", "2h 0m")
      expect(response.body).to include("Average CI time", "10m 0s")
      expect(response.body).to include("Average tokens per PR", "12,345")
    end
  end

  describe "merge notification subscriptions" do
    let(:project) { create(:project, account: account, github_token: github_token) }
    let(:issue) { create(:issue, project: project, github_number: 14, title: "Fix flaky spec") }
    let(:pull_request) { create(:issue, :pull_request, project: project, github_number: 28, title: "Improve CI") }

    before { sign_in user }

    it "shows subscribe controls for issues and pull requests" do
      issue
      pull_request

      get project_path(project)

      expect(response.body).to include("Notify on completion")
      expect(response.body).to include("Notify on merge")
    end

    it "creates a subscription and redirects back to the project anchor" do
      post project_issue_merge_subscription_path(project, issue)

      expect(response).to redirect_to(project_path(project, anchor: ActionView::RecordIdentifier.dom_id(issue)))
      expect(user.issue_merge_subscriptions.on_merge.find_by(issue: issue)).to be_present
    end

    it "shows the unsubscribe control for subscribed issues" do
      create(:issue_merge_subscription, issue: issue, user: user)

      get project_path(project)

      expect(response.body).to include("Stop completion alerts")
    end

    it "renders the current subscription state for turbo-frame refreshes" do
      create(:issue_merge_subscription, issue: issue, user: user)

      get project_issue_merge_subscription_path(project, issue)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Stop completion alerts")
    end

    it "removes a subscription" do
      create(:issue_merge_subscription, issue: issue, user: user)

      delete project_issue_merge_subscription_path(project, issue)

      expect(response).to redirect_to(project_path(project, anchor: ActionView::RecordIdentifier.dom_id(issue)))
      expect(user.issue_merge_subscriptions.on_merge.find_by(issue: issue)).to be_nil
    end

    it "does not allow users from another account to subscribe" do
      other_user = create(:user)
      sign_out user
      sign_in other_user

      expect {
        post project_issue_merge_subscription_path(project, issue)
      }.not_to change(IssueMergeSubscription, :count)

      expect(response).to have_http_status(:not_found)
    end

    it "does not allow subscriptions for synthetic non-GitHub issues" do
      synthetic_issue = create(
        :issue,
        project: project,
        source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
        github_number: 99,
        title: "Code scanning alert",
        github_state: "open"
      )

      expect {
        post project_issue_merge_subscription_path(project, synthetic_issue)
      }.not_to change(IssueMergeSubscription, :count)

      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq("You are not authorized to perform this action.")
    end
  end

  describe "ignored-mode pull request controls" do
    let(:account) { create(:account) }
    let(:user) { create(:user, :owner, account:) }
    let(:project) do
      create(:project, account: account, github_token: github_token, label_integration_mode: "ignored")
    end
    let!(:pull_request) { create(:issue, :pull_request, project:) }

    before { sign_in user }

    it "renders actions to set and clear merge controls" do # @spec LABEL-CONTROL-002
      get project_path(project)

      expect(response.body).to include("Skip merge", "Hold review")

      pull_request.update!(skip_auto_merge: true, hold_for_review: true)
      get project_path(project)

      expect(response.body).to include("Allow merge", "Release review hold")
    end

    it "applies the submitted control action" do # @spec LABEL-CONTROL-002
      post update_issue_control_state_project_path(project),
        params: { issue_id: pull_request.id, control_action: "skip_auto_merge" }

      expect(response).to redirect_to(project_path(project))
      expect(pull_request.reload.skip_auto_merge).to be(true)
    end

    it "records when an operator approves tests" do # @spec LABEL-CONTROL-005
      pull_request.update!(last_scanned_head_sha: "draft-sha")

      post update_issue_control_state_project_path(project),
        params: { issue_id: pull_request.id, control_action: "approve_tests" }

      expect(pull_request.reload).to have_attributes(
        tdd_review_state: "approved",
        tdd_review_approved_at: be_present,
        tdd_review_head_sha: "draft-sha"
      )
    end

    it "binds requested test changes to the scanned revision" do # @spec LABEL-CONTROL-005
      pull_request.update!(last_scanned_head_sha: "draft-sha")

      post update_issue_control_state_project_path(project),
        params: { issue_id: pull_request.id, control_action: "request_test_changes" }

      expect(pull_request.reload).to have_attributes(
        tdd_review_state: "changes_requested",
        tdd_review_head_sha: "draft-sha"
      )
    end

    it "clears a submitted local priority when the select is blank" do # @spec LABEL-CONTROL-002
      pull_request.update!(control_priority: "P1")

      post update_issue_control_state_project_path(project),
        params: { issue_id: pull_request.id, control_action: "set_priority", priority: "" }

      expect(response).to redirect_to(project_path(project))
      expect(pull_request.reload.control_priority).to be_nil
    end
  end

  describe "GET /projects/new" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get new_project_path
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      # @spec ONBOARD-CHAT-018
      it "offers the installation flow when no GitHub credential is available" do
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        get new_project_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Add Project")
        expect(response.body).to include(github_app_install_path, new_github_token_path)
      end

      # @spec ONBOARD-CHAT-018
      it "returns to the Add Project form after the App installation" do
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)

        get new_project_path

        link = Nokogiri::HTML(response.body).at_css("a[href^='#{github_app_install_path}']")
        expect(link["href"]).to include("return_to=#{CGI.escape(new_project_path)}")
      end

      # @spec ONBOARD-CHAT-018
      it "loads repositories from the sole installation without prompting for a token" do
        installation = create(:github_installation, account: account)
        get new_project_path
        document = Nokogiri::HTML(response.body)
        expect(document.at_css("select[name='project[github_installation_id]'] option[selected]")["value"]).to eq(installation.id.to_s)
        expect(document.at_css("select[name='project[github_token_id]']")).to be_nil
      end

      # @spec PROJECT-CREATION-001, PROJECT-CREATION-013
      it "offers both creation modes and a disabled repository combobox when a token is available", :aggregate_failures do
        github_token
        get new_project_path

        expect(response.body).to include("Repository")
        expect(response.body).to include("Select a token or installation first...")
        expect(response.body).to include("Connect existing repository")
        expect(response.body).to include("Create new repository")
        expect(response.body).to include("Repository name")
        expect(response.body).to include("Visibility")
        expect(response.body).to include('data-controller="repository-selector project-creation-mode"')
        document = Nokogiri::HTML(response.body)
        picker = document.at_css('[data-repository-selector-target="repoSelect"]')

        expect(response.body).to include('name="repository_selection"')
        expect(picker.name).to eq("input")
        expect(picker["role"]).to eq("combobox")
        expect(picker["disabled"]).to be_present
        expect(response.body).to include('data-repository-selector-target="repoList"')
      end

      it "does not show revoked tokens in the dropdown" do
        create(:github_token, :revoked, account: account, name: "Revoked Token")
        create(:github_token, account: account, name: "Active Token")
        get new_project_path
        expect(response.body).to include("Active Token")
        expect(response.body).not_to include("Revoked Token")
      end

      it "wires the installation selector to the repository loader" do
        create(:github_installation, account: account)

        get new_project_path

        expect(response.body).to include('data-repository-selector-target="installationSelect"')
        expect(response.body).to include("change-&gt;repository-selector#installationChanged")
      end

      it "shows a human-friendly label for each installation" do
        installation = create(:github_installation, account: account,
          account_login: "acme", github_installation_id: 12345)

        get new_project_path

        document = Nokogiri::HTML(response.body)
        select = document.at_css(%(select[data-repository-selector-target="installationSelect"]))
        option = select.at_css(%(option[value="#{installation.id}"]))

        expect(option).to be_present
        expect(option.text).to eq("acme (12345)")
      end
    end
  end

  describe "POST /projects" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        post projects_path, params: { project: { owner: "octocat", repo: "hello-world", github_token_id: 1 } }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      let(:valid_params) do
        {
          project: {
            github_token_id: github_token.id,
            owner: "octocat",
            repo: "hello-world",
            name: "My Test Project"
          }
        }
      end

      let(:repo_response) do
        OpenStruct.new(
          id: 123456,
          name: "hello-world",
          default_branch: "main",
          language: "Ruby"
        )
      end

      context "with valid parameters" do
        let(:github_client) { instance_double(GithubClient) }

        before do
          allow(GithubClient).to receive(:new).and_return(github_client)
          allow(github_client).to receive(:repository).with("octocat/hello-world").and_return(repo_response)
          allow(github_client).to receive(:code_scanning_available?).with("octocat/hello-world").and_return(true)
          allow(github_client).to receive(:labels).with("octocat/hello-world").and_return([])
          allow(github_client).to receive(:create_label)
        end

        it "creates a new project" do
          expect {
            post projects_path, params: valid_params
          }.to change(Project, :count).by(1)
        end

        # @spec ONBOARD-CHAT-018
        it "adds a repository through the App without a personal access token" do
          installation = create(:github_installation, account: account, account_login: "octocat",
            accessible_repositories: [ { "full_name" => "octocat/hello-world", "id" => 123456 } ])
          allow(Github::AppInstallation).to receive(:token_for).and_return("installation-token")
          post projects_path, params: {
            project: { owner: "octocat", repo: "hello-world", github_installation_id: installation.id }
          }
          project = account.projects.sole
          expect(response).to redirect_to(project_path(project))
          expect(project.github_installation).to eq(installation)
          expect(project.github_token).to be_nil
        end

        # @spec ONBOARD-CHAT-018
        it "rejects cached metadata for a suspended installation" do
          installation = create(:github_installation, account: account, suspended_at: Time.current)
          post projects_path, params: {
            project: { owner: "octocat", repo: "hello-world", github_installation_id: installation.id,
                       github_id: 123456, default_branch: "main" }
          }
          expect(response).to have_http_status(:unprocessable_content)
          expect(account.projects.reload).to be_empty
        end

        # @spec ONBOARD-CHAT-018
        it "checks access with the App even when the browser supplied cached metadata" do
          installation = create(:github_installation, account: account)
          allow(Github::AppInstallation).to receive(:token_for).and_raise(Github::AppInstallation::Error, "Access denied")
          post projects_path, params: {
            project: { owner: "octocat", repo: "hello-world", github_installation_id: installation.id,
                       github_id: 123456, default_branch: "main" }
          }
          expect(response).to have_http_status(:unprocessable_content)
          expect(account.projects.reload).to be_empty
        end

        # @spec ONBOARD-CHAT-018
        it "renders a retryable error when the App cannot authenticate the repository request" do
          installation = create(:github_installation, account: account)
          allow(Github::AppInstallation).to receive(:token_for)
            .and_raise(Github::AppJwt::ConfigurationError, "GitHub App private key is invalid")
          post projects_path, params: {
            project: { owner: "octocat", repo: "hello-world", github_installation_id: installation.id }
          }
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("GitHub App authentication failed")
          expect(account.projects.reload).to be_empty
        end

        it "redirects to the project show page with success message" do
          post projects_path, params: valid_params
          expect(response).to redirect_to(project_path(Project.last))
          expect(flash[:notice]).to include("successfully added")
        end

        it "associates the project with the current account" do
          post projects_path, params: valid_params
          expect(Project.last.account).to eq(account)
        end

        it "associates the project with the current user as creator" do
          post projects_path, params: valid_params
          expect(Project.last.created_by).to eq(user)
        end

        it "fetches GitHub metadata" do
          post projects_path, params: valid_params
          project = Project.last
          expect(project.github_id).to eq(123456)
          expect(project.default_branch).to eq("main")
        end

        it "stores the detected primary language" do
          post projects_path, params: valid_params
          expect(Project.last.primary_language).to eq("Ruby")
        end

        it "creates a connected project without touching GitHub label definitions" do # @spec LABEL-INTEGRATION-009
          post projects_path, params: valid_params.deep_merge(project: { label_integration_mode: "read_write" })

          expect(Project.last.label_integration_mode).to eq("read_only")
          expect(github_client).not_to have_received(:labels)
          expect(github_client).not_to have_received(:create_label)
        end

        it "uses repository name as display name if not provided" do
          post projects_path, params: {
            project: {
              github_token_id: github_token.id,
              owner: "octocat",
              repo: "hello-world"
            }
          }
          expect(Project.last.name).to eq("hello-world")
        end

        # @spec GITHUB-SYNC-020
        it "removes code scanning during import when GitHub explicitly says it is disabled" do
          allow(github_client).to receive(:code_scanning_available?)
            .and_raise(GithubClient::ApiError.new("Code scanning is not enabled for this repository.", status: 403))

          post projects_path, params: valid_params

          expect(Project.last.security_alert_types).not_to include("code_scanning")
          expect(Project.last.code_scanning_scan_error_kind).to eq("unavailable")
        end

        it "completes import when the availability probe has a transport failure" do # @spec GITHUB-SYNC-020
          allow(github_client).to receive(:code_scanning_available?)
            .and_raise(Faraday::Error.new("connection failed"))

          post projects_path, params: valid_params

          expect(response).to redirect_to(project_path(Project.last))
          expect(Project.last.security_alert_types).to include("code_scanning")
        end
      end

      context "without a github token selected" do
        it "re-renders the form with errors" do
          github_token # ensure at least one token exists so form renders
          post projects_path, params: {
            project: {
              owner: "octocat",
              repo: "hello-world"
            }
          }
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("must select either a GitHub token or GitHub App installation")
        end
      end

      context "when repository is not found" do
        before do
          github_client = instance_double(GithubClient)
          allow(GithubClient).to receive(:new).and_return(github_client)
          allow(github_client).to receive(:repository).and_raise(GithubClient::NotFoundError.new("Not Found"))
        end

        it "re-renders the form with error message" do
          post projects_path, params: valid_params
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("Repository not found")
        end

        it "does not create the project" do
          expect {
            post projects_path, params: valid_params
          }.not_to change(Project, :count)
        end
      end

      context "when GitHub API returns authentication error" do
        before do
          github_client = instance_double(GithubClient)
          allow(GithubClient).to receive(:new).and_return(github_client)
          allow(github_client).to receive(:repository).and_raise(GithubClient::AuthenticationError.new("Bad credentials"))
        end

        it "re-renders the form with error message" do
          post projects_path, params: valid_params
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("authentication failed")
        end
      end

      context "when GitHub API returns rate limit error" do
        before do
          github_client = instance_double(GithubClient)
          allow(GithubClient).to receive(:new).and_return(github_client)
          allow(github_client).to receive(:repository).and_raise(GithubClient::RateLimitError.new(1.hour.from_now))
        end

        it "re-renders the form with rate limit error message" do
          post projects_path, params: valid_params
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("rate limit exceeded")
        end
      end

      context "when using another account's token" do
        before do
          github_client = instance_double(GithubClient)
          allow(GithubClient).to receive(:new).and_return(github_client)
          allow(github_client).to receive(:repository).with("octocat/hello-world").and_return(repo_response)
        end

        it "does not allow creating project with another account's token" do
          other_account = create(:account)
          other_token = create(:github_token, account: other_account)
          github_token # ensure current account has at least one token

          post projects_path, params: {
            project: {
              github_token_id: other_token.id,
              owner: "octocat",
              repo: "hello-world"
            }
          }
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("must belong to the same account")
          expect(GithubClient).not_to have_received(:new)
        end
      end
    end
  end

  # @spec PROJECT-CREATION-001
  # @spec PROJECT-CREATION-002
  # @spec PROJECT-CREATION-006
  describe "POST /projects (create mode)" do
    let(:create_params) do
      {
        creation_mode: "create",
        project: {
          github_token_id: github_token.id,
          repo: "fresh-start",
          owner: "octocat",
          name: "Fresh Start"
        }
      }
    end

    before { sign_in user }

    def stub_blank_creation_client(client)
      allow(GithubClient).to receive(:new).and_return(client)
    end

    def blank_repo_client
      instance_double(GithubClient).tap do |double|
        allow(double).to receive_messages(
          authenticated_login: "octocat",
          organizations: [],
          create_repository: OpenStruct.new(
            id: 555_001, name: "fresh-start",
            owner: OpenStruct.new(login: "octocat"),
            default_branch: "main", language: nil
          ),
          labels: [],
          create_label: nil,
          create_issue: OpenStruct.new(html_url: "https://github.com/octocat/fresh-start/issues/1")
        )
      end
    end

    it "creates the repository and project, then redirects with setup guidance" do
      stub_blank_creation_client(blank_repo_client)

      expect {
        post projects_path, params: create_params
      }.to change(Project, :count).by(1)

      project = Project.last
      expect(project.creation_origin).to eq("blank")
      expect(project.setup_status).to eq("pending")
      expect(project.owner).to eq("octocat")
      expect(project.repo).to eq("fresh-start")
      expect(response).to redirect_to(project_path(project, anchor: "setup"))
      expect(flash[:notice]).to include("Chat setup is recommended")
    end

    it "renders the form in create mode with the error when validation fails" do
      stub_blank_creation_client(blank_repo_client)
      params = create_params.deep_merge(project: { repo: "not valid!" })

      expect { post projects_path, params: params }.not_to change(Project, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("may only contain letters, numbers")
      expect(response.body).to include("Create new repository")
    end

    it "renders the form with the error when GitHub rejects the creation" do
      client = blank_repo_client
      allow(client).to receive(:create_repository).and_raise(GithubClient::ApiError.new("name already exists", status: 422))
      stub_blank_creation_client(client)

      expect { post projects_path, params: create_params }.not_to change(Project, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("name already exists")
    end

    # @spec PROJECT-CREATION-002
    it "rejects a revoked token before creating a GitHub repository" do
      github_token.revoke!
      client = blank_repo_client
      stub_blank_creation_client(client)

      expect { post projects_path, params: create_params }.not_to change(Project, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(client).not_to have_received(:create_repository)
    end

    it "renders the form with the error when GitHub App token provisioning fails" do
      installation = create(:github_installation, account: account, account_login: "acme-org")
      params = create_params.deep_merge(project: {
        github_token_id: nil,
        github_installation_id: installation.id,
        owner: "acme-org"
      })
      allow(Github::AppInstallation).to receive(:provisioning_token_for)
        .with(installation_id: installation.github_installation_id)
        .and_raise(Github::AppInstallation::ConfigurationError, "Paid Agents GitHub App is not configured")

      expect { post projects_path, params: params }.not_to change(Project, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("Paid Agents GitHub App is not configured")
    end
  end

  # @spec PROJECT-CREATION-001
  describe "GET /github_tokens/:id/owners" do
    before { sign_in user }

    it "returns the token login and its organizations" do
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:new).and_return(client)
      allow(client).to receive_messages(
        authenticated_login: "octocat",
        organizations: [ OpenStruct.new(login: "acme-org") ]
      )

      get owners_github_token_path(github_token), headers: { "ACCEPT" => "application/json" }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(
        [
          { "login" => "octocat", "type" => "user" },
          { "login" => "acme-org", "type" => "organization" }
        ]
      )
    end

    it "returns an error payload when GitHub fails" do
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:new).and_return(client)
      allow(client).to receive_messages(authenticated_login: nil)
      allow(client).to receive(:organizations).and_raise(GithubClient::AuthenticationError.new("bad token"))

      get owners_github_token_path(github_token), headers: { "ACCEPT" => "application/json" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("bad token")
    end
  end

  # @spec PROJECT-CREATION-007
  # @spec PROJECT-CREATION-009
  # @spec PROJECT-CREATION-011
  describe "blank project setup" do
    before { sign_in user }

    let(:blank_project) do
      create(:project, account: account, github_token: github_token,
        creation_origin: "blank", setup_status: "pending")
    end

    def create_api_chat_runner
      create(:llm_model, provider: "openrouter", model_id: "moonshotai/kimi-k2", tier: "low", supports_tools: true)
      create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "moonshotai/kimi-k2" } })
    end

    it "shows the setup banner recommending chat on the project page" do
      get project_path(blank_project)

      expect(response.body).to include("Finish setting up your new project")
      expect(response.body).to include("Set up in chat (recommended)")
      expect(response.body).to include("setup questionnaire")
    end

    it "does not show the setup banner once setup is completed" do
      blank_project.update!(setup_status: "completed")

      get project_path(blank_project)

      expect(response.body).not_to include("Finish setting up your new project")
    end

    describe "POST /projects/:id/start_setup_chat" do
      it "creates a project chat session with the standard prompt and setup guidance" do
        create_api_chat_runner

        expect {
          post start_setup_chat_project_path(blank_project)
        }.to change(ChatSession, :count).by(1)

        chat_session = ChatSession.last
        system_prompt = chat_session.messages.find_by!(role: "system").content
        expect(chat_session.project).to eq(blank_project)
        expect(system_prompt).to include("AI assistant helping manage software projects via Paid")
        expect(system_prompt).to include("Current Project: #{blank_project.name} (#{blank_project.full_name})")
        expect(system_prompt).to include("grill")
        expect(system_prompt).to include(blank_project.full_name)
        expect(blank_project.reload.setup_status).to eq("in_progress")
        expect(response).to redirect_to(chat_session_path(chat_session))
      end

      it "redirects with a notice when setup is already completed" do
        blank_project.update!(setup_status: "completed")

        expect {
          post start_setup_chat_project_path(blank_project)
        }.not_to change(ChatSession, :count)

        expect(response).to redirect_to(project_path(blank_project))
      end
    end

    describe "POST /projects/:id/finish_setup" do
      it "marks the setup as completed" do
        post finish_setup_project_path(blank_project)

        expect(blank_project.reload.setup_status).to eq("completed")
        expect(response).to redirect_to(project_path(blank_project))
        expect(flash[:notice]).to include("completed")
      end

      it "is a no-op for already-completed setups" do
        blank_project.update!(setup_status: "completed")

        post finish_setup_project_path(blank_project)

        expect(blank_project.reload.setup_status).to eq("completed")
      end
    end
  end

  describe "GET /projects/:id" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        get project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "shows the project details" do
        project = create(:project, account: account, github_token: github_token, name: "My Project")
        get project_path(project)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("My Project")
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "shows every open Dependabot alert coverage record up to the page cap" do
        project = create(:project, account: account, github_token: github_token)
        21.times do |index|
          create(
            :dependabot_alert_coverage,
            project: project,
            account: account,
            alert_number: index + 1,
            dependency_name: "dependency-#{index + 1}",
            advisory_ghsa_id: "GHSA-#{format('%012d', index + 1)}"
          )
        end

        get project_path(project)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("dependency-1", "dependency-21")
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "bounds the open Dependabot alert coverage list to 50 entries so a large backlog does not blow up the projects#show render path" do
        project = create(:project, account: account, github_token: github_token)
        base_time = Time.current
        75.times do |index|
          create(
            :dependabot_alert_coverage,
            project: project,
            account: account,
            alert_number: index + 1,
            dependency_name: "dependency-#{index + 1}",
            advisory_ghsa_id: "GHSA-#{format('%012d', index + 1)}",
            first_detected_at: base_time - 1.day,
            last_detected_at: base_time + index.seconds
          )
        end

        get project_path(project)

        expect(response).to have_http_status(:ok)
        # The 50 most recently detected alerts must be present; the rest are
        # bounded out so a project with hundreds of open alerts doesn't blow
        # up the projects#show render path.
        expect(response.body).to include("dependency-75", "dependency-26")
        expect(response.body).not_to include("dependency-25")
      end

      it "shows each open issue's actual internal Paid state" do # @spec AUTO-PICK-QUEUE-008
        project = create(:project, account: account, github_token: github_token)
        create(:issue, project: project, paid_state: "recommend_close")
        create(:issue, project: project, paid_state: "analyzed")

        get project_path(project)

        expect(response.body).to include("Recommend Close")
        expect(response.body).to include("Analyzed")
      end

      it "shows the Apple verification link when the feature is enabled" do # @spec APPLE-VERIFY-001
        project = create(:project, account: account, github_token: github_token)
        FeatureFlags.enable!(:apple_verification_workers, project:)

        get project_path(project)

        expect(response.body).to include(project_apple_verification_path(project))
        expect(response.body).to include("Apple Verification")
      end

      it "hides the Apple verification link when the feature is disabled" do # @spec APPLE-VERIFY-001
        project = create(:project, account: account, github_token: github_token)

        get project_path(project)

        expect(response.body).not_to include(project_apple_verification_path(project))
      end

      it "renders the review depth badge in the review summary when paid_agent review is enabled" do # @spec REVIEW-DEPTH-009
        allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "enabled" => true,
          "methods" => {
            "paid_agent" => { "enabled" => true, "review_depth" => "thorough" }
          }
        })

        get project_path(project)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Review depth: Thorough")
      end

      it "renders the effective balanced review depth badge for an unconfigured preset" do # @spec REVIEW-DEPTH-009
        allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "enabled" => true,
          "methods" => {
            "paid_agent" => { "enabled" => true }
          }
        })

        get project_path(project)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Review depth: Balanced")
      end

      it "omits the review depth badge when the paid_agent review method is disabled" do # @spec REVIEW-DEPTH-009
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "enabled" => true,
          "methods" => {
            "paid_agent" => { "enabled" => false, "review_depth" => "thorough" },
            "manual" => { "enabled" => true, "reviewer_login" => "alice" }
          }
        })

        get project_path(project)

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("Review depth:")
      end

      it "hides the OKF export link when the project has no effectively exportable knowledge" do
        project = create(:project, account: account, github_token: github_token)
        project_version = create(:project_version, project:)
        collector_run = create(:collector_run, project_version:, collector_type: "okf")
        redacted_artifact = create(:knowledge_artifact, collector_run:, project:, artifact_type: "okf_concept", identifier: "Redacted")
        create(:knowledge_chunk, knowledge_artifact: redacted_artifact, project:, chunk_type: "definition",
          content: "[REDACTED]", status: "redacted")
        qa_artifact = create(:knowledge_artifact, collector_run:, project:, artifact_type: "qa_pair", identifier: "Q and A")
        create(:knowledge_chunk, knowledge_artifact: qa_artifact, project:, chunk_type: "qa_pair",
          content: "Question and answer", status: "active")

        get project_path(project)

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include(new_project_okf_export_path(project))
      end

      context "with a real cache store" do
        around do |example|
          original_cache = Rails.cache
          Rails.cache = ActiveSupport::Cache::MemoryStore.new
          example.run
        ensure
          Rails.cache = original_cache
        end

        it "caches the OKF export availability check and busts it when new exportable knowledge is indexed" do
          project = create(:project, account: account, github_token: github_token)

          get project_path(project)
          expect(response.body).not_to include(new_project_okf_export_path(project))
          expect(Rails.cache.read(KnowledgeArtifact.okf_export_available_cache_key(project.id))).to be(false)

          project_version = create(:project_version, project:)
          collector_run = create(:collector_run, project_version:, collector_type: "okf")
          artifact = create(:knowledge_artifact, collector_run:, project:, artifact_type: "okf_concept", identifier: "Auth")
          create(:knowledge_chunk, knowledge_artifact: artifact, project:, chunk_type: "definition",
            content: "Body", status: "active")

          get project_path(project)
          expect(response.body).not_to include(new_project_okf_export_path(project))

          KnowledgeArtifact.bust_artifact_counts_cache(project.id)

          get project_path(project)
          expect(response.body).to include(new_project_okf_export_path(project))
        end
      end

      it "shows the preview panel with current session details" do
        project = create(:project, account: account, github_token: github_token, name: "My Project")
        session = create(:preview_session, :ready, project: project, branch_name: "feature/preview", framework: "phoenix",
          tunnel_port: 8242, expires_at: 20.minutes.from_now)

        get project_path(project)

        expect(response.body).to include(
          "Live Preview",
          "Ready",
          "feature/preview",
          "Phoenix",
          "8242",
          "Preview is live.",
          %(src="#{preview_path(session.token)}/"),
          %(sandbox="allow-forms allow-modals allow-popups allow-presentation allow-scripts"),
          %(referrerpolicy="no-referrer"),
          stop_preview_project_path(project),
          restart_preview_project_path(project)
        )
        expect(response.body).not_to include("allow-same-origin")
      end

      it "surfaces a provisioning lifecycle state without embedding an iframe" do
        project = create(:project, account: account, github_token: github_token)
        create(:preview_session, :provisioning, project: project, branch_name: "feature/wip",
          tunnel_port: nil, expires_at: 20.minutes.from_now)

        get project_path(project)

        expect(response.body).to include("Provisioning")
        expect(response.body).to include("Booting the container and installing dependencies")
        expect(response.body).not_to include("<iframe")
      end

      it "surfaces a failed state with the error message" do
        project = create(:project, account: account, github_token: github_token)
        create(:preview_session, :failed, project: project, branch_name: "feature/broken",
          error_message: "Could not install dependencies")

        get project_path(project)

        expect(response.body).to include("Failed")
        expect(response.body).to include("Could not install dependencies")
      end

      it "shows the latest terminal preview session instead of an expired active session" do
        project = create(:project, account: account, github_token: github_token)
        create(:preview_session, :stopped, project: project, branch_name: "feature/old", created_at: 5.minutes.ago)
        create(:preview_session, :expired, project: project, branch_name: "feature/stale", created_at: 1.minute.ago)

        get project_path(project)

        expect(response.body).to include("feature/old")
        expect(response.body).not_to include("feature/stale")
      end

      it "hides preview controls for viewers" do
        viewer = create(:user, :viewer, account: account)
        project = create(:project, account: account, github_token: github_token)
        create(:preview_session, :ready, project: project)

        sign_in viewer
        get project_path(project)

        expect(response.body).to include("Live Preview")
        expect(response.body).not_to include(start_preview_project_path(project))
        expect(response.body).not_to include(stop_preview_project_path(project))
        expect(response.body).not_to include(restart_preview_project_path(project))
      end

      it "shows project statistics" do
        project = create(:project, :with_metrics, account: account, github_token: github_token)
        create_list(:agent_run, 3, project: project, status: "completed")
        get project_path(project)
        expect(response.body).to include("Runs:")
        expect(response.body).to include("Completed:")
        expect(response.body).to include("$15.00")
      end

      it "shows quality summary when quality metrics exist" do
        project = create(:project, account: account, github_token: github_token)
        agent_run = create(:agent_run, project: project, status: "completed")
        create(:quality_metric, agent_run: agent_run, composite_score: 0.85)

        get project_path(project)

        expect(response.body).to include("Average Quality Score")
        expect(response.body).to include("Bundle Analysis")
        expect(response.body).to include("View Dashboard")
      end

      it "does not show quality summary when no quality metrics exist" do
        project = create(:project, account: account, github_token: github_token)

        get project_path(project)

        expect(response.body).not_to include("Average Quality Score")
      end

      it "shows a quality pause banner with resume action when quality-paused" do
        project = create(:project, account: account, github_token: github_token,
          quality_paused_at: 1.hour.ago,
          quality_pause_metadata: {
            "composite_score" => 0.32,
            "threshold" => 0.5,
            "metric_type" => "composite_score"
          })

        get project_path(project)

        expect(response.body).to include("Quality Paused")
        expect(response.body).to include("32.0%")
        expect(response.body).to include("50.0%")
        expect(response.body).to include(quality_resume_project_path(project))
        expect(response.body).to include("Review details")
      end

      it "hides the quality pause review details link and resume action for users without update permission" do
        viewer = create(:user, :viewer, account: account)
        project = create(:project, account: account, github_token: github_token,
          quality_paused_at: 1.hour.ago,
          quality_pause_metadata: {
            "composite_score" => 0.32,
            "threshold" => 0.5,
            "metric_type" => "composite_score"
          })

        sign_in viewer
        get project_path(project)

        expect(response.body).to include("Quality Paused")
        expect(response.body).not_to include("Review details")
        expect(response.body).not_to include(quality_resume_project_path(project))
      end

      it "does not show a quality pause banner when not quality-paused" do
        project = create(:project, account: account, github_token: github_token)

        get project_path(project)

        expect(response.body).not_to include("Quality Paused")
      end

      it "shows recent agent runs" do
        project = create(:project, account: account, github_token: github_token)
        run = create(:agent_run, project: project, agent_type: "claude_code", status: "completed")
        get project_path(project)
        expect(response.body).to include("Recent Agent Runs")
        expect(response.body).to include(project_agent_run_path(project, run))
      end

      it "shows the provider column for recent agent runs" do
        project = create(:project, account: account, github_token: github_token, created_by: user)
        provider = create(:runner, user: user, runner_key: "codex")
        run = create(:agent_run, project: project, provider: provider, final_runner: provider.routing_key)

        get project_path(project)

        document = Nokogiri::HTML(response.body)
        section = document.at_css(%(div[id="#{ActionView::RecordIdentifier.dom_id(project, :agent_runs)}"]))

        expect(section).to be_present
        expect(section.css("thead th").map { |header| header.text.squish }).to include("Runner")

        row = section.at_css(%(a[href="#{project_agent_run_path(project, run)}"]))&.ancestors("tr")&.first

        expect(row).to be_present
        expect(row.text).to include(provider.display_name)
      end

      it "shows the final provider label for legacy fallback runs in recent agent runs" do
        project = create(:project, account: account, github_token: github_token, created_by: user)
        initial_provider = create(:runner, user: user, runner_key: "codex")
        run = create(:agent_run, project: project, provider: initial_provider, final_runner: "cursor")

        get project_path(project)

        document = Nokogiri::HTML(response.body)
        section = document.at_css(%(div[id="#{ActionView::RecordIdentifier.dom_id(project, :agent_runs)}"]))
        row = section.at_css(%(a[href="#{project_agent_run_path(project, run)}"]))&.ancestors("tr")&.first

        expect(row).to be_present
        expect(row.text).to include(Runner.display_name_for("cursor"))
      end

      it "renders unsupported provider identifiers in recent agent runs without error" do
        project = create(:project, account: account, github_token: github_token, created_by: user)
        run = create(:agent_run, project: project, provider: nil, final_runner: "api", agent_type: "api")

        get project_path(project)

        document = Nokogiri::HTML(response.body)
        section = document.at_css(%(div[id="#{ActionView::RecordIdentifier.dom_id(project, :agent_runs)}"]))
        row = section.at_css(%(a[href="#{project_agent_run_path(project, run)}"]))&.ancestors("tr")&.first

        expect(response).to have_http_status(:ok)
        expect(row).to be_present
        expect(row.text).to include("Api")
      end

      it "links to PR in context column for review goal runs on project page" do
        project = create(:project, account: account, github_token: github_token)
        run = create(:agent_run, :review_goal, :completed, project: project)
        get project_path(project)
        expect(response.body).to include("PR ##{run.source_pull_request_number}")
        expect(response.body).to include("#{project.github_url}/pull/#{run.source_pull_request_number}")
      end

      it "shows review link in actions column when review_url is present on project page" do
        project = create(:project, account: account, github_token: github_token)
        create(:agent_run, :with_review, project: project)
        get project_path(project)
        expect(response.body).to include("Review")
        expect(response.body).to include("https://github.com/example/repo/pull/10#pullrequestreview-123456")
      end

      it "shows PR link in actions column for completed create_pr runs on project page" do
        project = create(:project, account: account, github_token: github_token)
        create(:agent_run, :completed, project: project)
        get project_path(project)
        expect(response.body).to include(">PR</a>")
        expect(response.body).to include("https://github.com/example/repo/pull/1")
      end

      it "shows the stale cleanup button when stale runs exist and the user can update the project" do
        project = create(:project, account: account, github_token: github_token)
        create(:agent_run, :running, project: project, started_at: AgentRun.stale_running_cutoff - 1.minute)

        get project_path(project)

        expect(response.body).to include("Clean Up Stale Runs")
        expect(response.body).to include(cleanup_stale_runs_project_path(project))
      end

      it "hides the stale cleanup button when no stale runs exist" do
        project = create(:project, account: account, github_token: github_token)
        create(:agent_run, :running, project: project, started_at: AgentRun.stale_running_cutoff + 1.minute)

        get project_path(project)

        expect(response.body).not_to include("Clean Up Stale Runs")
      end

      it "shows the stale cleanup button for stale claimed runs" do
        project = create(:project, account: account, github_token: github_token)
        stale_run = create(:agent_run, status: "queued", temporal_workflow_id: "test-wf", project: project)
        stale_run.update_column(:updated_at, AgentRun.stale_claimed_cutoff - 1.minute)

        get project_path(project)

        expect(response.body).to include("Clean Up Stale Runs")
      end

      it "hides the stale cleanup button for viewers" do
        viewer = create(:user, :viewer, account: account)
        project = create(:project, account: account, github_token: github_token)
        create(:agent_run, :running, project: project, started_at: AgentRun.stale_running_cutoff - 1.minute)

        sign_out user
        sign_in viewer

        get project_path(project)

        expect(response.body).not_to include("Clean Up Stale Runs")
      end

      it "shows the Goal column with the PR Creation label for create_pr runs" do
        project = create(:project, account: account, github_token: github_token)
        agent_run = create(:agent_run, project: project, status: "completed", goal: "create_pr")
        get project_path(project)
        document = Nokogiri::HTML(response.body)
        goal_index = document.css("table thead th").find_index { |header| header.text.squish == "Goal" }
        row = document.at_css(%(tr#agent_run_#{agent_run.id}))

        expect(goal_index).not_to be_nil
        expect(row).to be_present
        expect(row.css("td")[goal_index].text).to include("PR Creation")
      end

      it "shows the Goal column with the Issue Creation label for create_issue runs" do
        project = create(:project, account: account, github_token: github_token)
        agent_run = create(:agent_run, :create_issue_goal, project: project, status: "completed")
        get project_path(project)
        document = Nokogiri::HTML(response.body)
        goal_index = document.css("table thead th").find_index { |header| header.text.squish == "Goal" }
        row = document.at_css(%(tr#agent_run_#{agent_run.id}))

        expect(goal_index).not_to be_nil
        expect(row).to be_present
        expect(row.css("td")[goal_index].text).to include("Issue Creation")
      end

      it "shows issue link when created_issue_url is present" do
        project = create(:project, account: account, github_token: github_token)
        create(:agent_run, :with_created_issue, :completed, project: project)
        get project_path(project)
        expect(response.body).to include("Issue #42")
        expect(response.body).to include("https://github.com/example/repo/issues/42")
      end

      it "shows empty state when no agent runs exist" do
        project = create(:project, account: account, github_token: github_token)
        get project_path(project)
        expect(response.body).to include("No agent runs yet")
      end

      it "links to the GitHub repository" do
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")
        get project_path(project)
        expect(response.body).to include("https://github.com/octocat/hello")
      end

      it "shows Quick Run buttons next to issues" do
        project = create(:project, account: account, github_token: github_token)
        issue = create(:issue, project: project, github_number: 5, title: "Test issue", github_state: "open")
        get project_path(project)
        expect(response.body).to include(quick_create_project_agent_runs_path(project, issue_id: issue.id))
        expect(response.body).to include("Quick Run")
      end

      it "disables Quick Run when the issue has an open paid-generated PR" do
        project = create(:project, account: account, github_token: github_token)
        issue = create(:issue, project: project, github_number: 5, title: "Test issue", github_state: "open")
        pr = create(:issue, :pull_request, project: project, github_number: 77,
          github_state: "open", parent_issue: issue)
        create(:agent_run, :completed, project: project, issue: issue,
          pull_request_number: pr.github_number,
          pull_request_url: pr.github_url)

        get project_path(project)

        expect(response.body).not_to include(quick_create_project_agent_runs_path(project, issue_id: issue.id))
        expect(response.body).to include(%(data-issue-quick-run-disabled="true"))
        expect(response.body).to include("Quick run on PR ##{pr.github_number}")
      end

      it "keeps Quick Run enabled and still shows a PR-link icon when the PR was not paid-generated" do
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")
        issue = create(:issue, project: project, github_number: 5, title: "Test issue", github_state: "open")
        create(:issue, :pull_request, project: project, github_number: 78,
          github_state: "open", parent_issue: issue)

        get project_path(project)

        expect(response.body).to include(quick_create_project_agent_runs_path(project, issue_id: issue.id))
        expect(response.body).to include("https://github.com/octocat/hello/pull/78")
        expect(response.body).to include("PR #78")
      end

      it "re-enables Quick Run after the paid-generated PR is closed" do
        project = create(:project, account: account, github_token: github_token)
        issue = create(:issue, project: project, github_number: 5, title: "Test issue", github_state: "open")
        pr = create(:issue, :pull_request, :closed, project: project, github_number: 77,
          parent_issue: issue)
        create(:agent_run, :completed, project: project, issue: issue,
          pull_request_number: pr.github_number,
          pull_request_url: pr.github_url)

        get project_path(project)

        expect(response.body).to include(quick_create_project_agent_runs_path(project, issue_id: issue.id))
      end

      it "color-codes only priority labels in synced issues" do
        project = create(:project, account: account, github_token: github_token,
          priority_labels: { "P1" => "urgent", "P2" => "high-touch", "P3" => "later" })
        create(:issue, project: project, github_number: 5, title: "Styled labels",
          github_state: "open", labels: [ "urgent", "bug", "later", "P0" ])

        get project_path(project)

        expect(response.body).to match(/<span class="[^"]*bg-red-100 text-red-800[^"]*">urgent<\/span>/)
        expect(response.body).to match(/<span class="[^"]*bg-blue-100 text-blue-800[^"]*">later<\/span>/)
        expect(response.body).to match(/<span class="[^"]*bg-red-700 text-red-50[^"]*">P0<\/span>/)
        expect(response.body).to match(/<span class="[^"]*bg-gray-100 text-gray-600[^"]*">bug<\/span>/)
      end

      it "shows Quick Run buttons next to pull requests" do
        project = create(:project, account: account, github_token: github_token)
        pr = create(:issue, :pull_request, project: project, github_number: 8, title: "Test PR", github_state: "open")
        get project_path(project)
        expect(response.body).to include(quick_create_project_agent_runs_path(project, pull_request_id: pr.id))
        expect(response.body).to include("Quick Run")
      end

      it "shows recently merged PRs with linked closed issues when auto-merge is enabled" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "all")
        issue = create(:issue, project: project, github_number: 21, title: "Fix flaky spec")
        pr = create(:issue, :pull_request, :closed, project: project, parent_issue: issue,
          github_number: 34, title: "Fix flaky spec in CI", pr_review_phase: "merged",
          github_updated_at: Time.utc(2026, 4, 1, 12, 0, 0))

        get project_path(project)

        expect(response.body).to include("Recently Merged PRs")
        expect(response.body).to include(%(id="recent_merge_issue_#{pr.id}"))

        recent_merge_row = response.body.match(/<tr[^>]*id="recent_merge_issue_#{pr.id}"[^>]*>.*?<\/tr>/m)&.[](0)
        expect(recent_merge_row).to be_present, "expected to find a <tr> with id='recent_merge_issue_#{pr.id}'"

        expect(recent_merge_row).to include(">#34<")
        expect(recent_merge_row).to include(">Fix flaky spec in CI<")
        expect(recent_merge_row).to match(/<a [^>]*>#21<\/a>/)
        expect(recent_merge_row).to include(">Fix flaky spec<")
      end

      it "shows the issue from cached closing references when parent_issue is absent" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "all")
        create(:issue, project: project, github_number: 21, title: "Fix flaky spec")
        pr = create(:issue, :pull_request, :closed, project: project,
          github_number: 34, title: "Fix flaky spec in CI", pr_review_phase: "merged",
          body: "Closes #21")

        get project_path(project)

        expect(response.body).to include("Recently Merged PRs")
        expect(response.body).to include(%(id="recent_merge_issue_#{pr.id}"))

        recent_merge_row = response.body.match(/<tr[^>]*id="recent_merge_issue_#{pr.id}"[^>]*>.*?<\/tr>/m)&.[](0)
        expect(recent_merge_row).to be_present, "expected to find a <tr> with id='recent_merge_issue_#{pr.id}'"

        expect(recent_merge_row).to include(">#34<")
        expect(recent_merge_row).to include(">Fix flaky spec in CI<")
        expect(recent_merge_row).to match(/<a [^>]*>#21<\/a>/)
        expect(recent_merge_row).to include(">Fix flaky spec<")
      end

      it "shows the empty recent merged PR state when auto-merge is enabled but nothing has merged" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "all")

        get project_path(project)

        expect(response.body).to include("Recently Merged PRs")
        expect(response.body).to include("No recently merged PRs")
      end

      it "hides the recent merged PR section when auto-merge is disabled" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "off")
        issue = create(:issue, project: project, github_number: 21, title: "Fix flaky spec")
        create(:issue, :pull_request, :closed, project: project, parent_issue: issue,
          github_number: 34, title: "Fix flaky spec in CI", pr_review_phase: "merged")

        get project_path(project)

        expect(response.body).not_to include("Recently Merged PRs")
      end

      it "shows pause button for PRs with automation label" do
        project = create(:project, account: account, github_token: github_token)
        pr = create(:issue, :pull_request, project: project, github_number: 10, title: "Automated PR",
          github_state: "open", labels: [ project.automation_label_name ])
        get project_path(project)
        expect(response.body).to include(
          toggle_auto_continue_pause_project_agent_runs_path(project, pull_request_id: pr.id)
        )
        expect(response.body).to include("Pause auto-continue")
      end

      it "hides pause button for PRs without automation label" do
        project = create(:project, account: account, github_token: github_token)
        pr = create(:issue, :pull_request, project: project, github_number: 11, title: "Release PR",
          github_state: "open", labels: [ "release" ])
        get project_path(project)
        expect(response.body).not_to include(
          toggle_auto_continue_pause_project_agent_runs_path(project, pull_request_id: pr.id)
        )
        expect(response.body).not_to include("Pause auto-continue")
      end

      it "shows Paused badge for paused PRs with automation label" do
        project = create(:project, account: account, github_token: github_token)
        create(:issue, :pull_request, project: project, github_number: 12, title: "Automated PR",
          github_state: "open", labels: [ project.automation_label_name ], auto_continue_paused: true)
        get project_path(project)
        expect(response.body).to include("bg-yellow-100")
        expect(response.body).to include(">Paused</span>")
      end

      it "surfaces paused PR runs with an inline resume action" do
        project = create(:project, account: account, github_token: github_token)
        pr = create(:issue, :pull_request, project: project, github_number: 12, title: "Automated PR",
          github_state: "open", labels: [ project.automation_label_name ])
        run = create(:agent_run, :paused, project: project, issue: pr,
          source_pull_request_number: pr.github_number, goal: "create_pr",
          guardrail_violation_type: "time_limit",
          guardrail_context: { "details" => "Execution time limit of 3600s exceeded" })

        get project_path(project)

        expect(response.body).to include("Paused Work")
        expect(response.body).to include("Paused by time limit")
        expect(response.body).to include("Execution time limit of 3600s exceeded")
        expect(response.body).to include(resume_project_agent_run_path(project, run))
        expect(response.body).to include("Resume Run")
      end

      it "does not show a redundant generic paused badge when a paused PR run is present" do
        project = create(:project, account: account, github_token: github_token)
        pr = create(:issue, :pull_request, project: project, github_number: 14, title: "Guardrail-paused PR",
          github_state: "open", labels: [ project.automation_label_name ], auto_continue_paused: true)
        create(:agent_run, :paused, project: project, issue: pr,
          source_pull_request_number: pr.github_number, goal: "create_pr",
          guardrail_violation_type: "time_limit",
          guardrail_context: { "details" => "Execution time limit of 3600s exceeded" })

        get project_path(project)

        pr_row = Nokogiri::HTML(response.body).at_css(%(li[id="#{ActionView::RecordIdentifier.dom_id(pr)}"]))

        expect(pr_row).to be_present
        expect(pr_row.text).to include("Paused by time limit")
        expect(pr_row.text).not_to include("PausedPaused")
      end

      it "surfaces paused issue runs with an inline resume action" do
        project = create(:project, account: account, github_token: github_token)
        issue = create(:issue, project: project, github_number: 25, title: "Fix sync bug")
        run = create(:agent_run, :paused, project: project, issue: issue,
          goal: "create_pr", guardrail_violation_type: "time_limit",
          guardrail_context: { "details" => "Execution time limit of 3600s exceeded" })

        get project_path(project)

        expect(response.body).to include("Paused by time limit")
        expect(response.body).to include(resume_project_agent_run_path(project, run))
        expect(response.body).to include("Resume Run")
      end

      it "hides Paused badge for paused PRs without automation label" do
        project = create(:project, account: account, github_token: github_token)
        create(:issue, :pull_request, project: project, github_number: 13, title: "Release PR",
          github_state: "open", labels: [ "release" ], auto_continue_paused: true)
        get project_path(project)
        expect(response.body).not_to include(">Paused</span>")
      end

      it "shows automation settings with their current state" do
        project = create(:project, account: account, github_token: github_token,
          auto_add_labels_enabled: true, automation_on_label_enabled: false,
          auto_pick_enabled: true, auto_merge_mode: "off", auto_fix_merge_conflicts: true,
          auto_scan_security: true)
        get project_path(project)
        expect(response.body).to include("Configuration")
        # Ensure the old separate "Automation" section header is gone (the word still appears in setting labels)
        expect(response.body).not_to match(%r{<summary[^>]*>\s*Automation\s*</summary>}m)
        # Ensure the Configuration details element is collapsed by default (no `open` attribute)
        expect(response.body).to match(
          %r{<details[^>]*>\s*<summary[^>]*>\s*Configuration\s*</summary>}m
        )
        expect(response.body).not_to match(%r{<details[^>]*\bopen\b}m)

        {
          "Auto-Add Labels" => "Enabled", "Automation on Label" => "Disabled",
          "Auto-Pick Issues" => "Enabled", "Auto-Merge" => "Off",
          "Auto-Fix Merge Conflicts" => "Enabled"
        }.each do |label, state|
          expect(response.body).to match(
            %r{<dt[^>]*>\s*#{Regexp.escape(label)}\s*</dt>\s*<dd[^>]*>.*?\b#{state}\b.*?</dd>}m
          )
        end
      end

      it "shows security scanning as enabled without a severity threshold" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: true)
        get project_path(project)

        expect(response.body).to match(
          %r{<dt[^>]*>\s*Auto-Scan Security Alerts\s*</dt>\s*<dd[^>]*>.*?\bEnabled\b.*?</dd>}m
        )
        expect(response.body).not_to include("Severity Threshold")
      end

      it "shows security scanning as disabled when off" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: false)

        get project_path(project)

        expect(response.body).to match(
          %r{<dt[^>]*>\s*Auto-Scan Security Alerts\s*</dt>\s*<dd[^>]*>.*?\bDisabled\b.*?</dd>}m
        )
        expect(response.body).to include("Code Scanning Coverage")
        expect(response.body).to include("Security scanning is disabled")
        expect(response.body).to match(
          %r{Code Scanning Coverage\s*</dt>\s*<dd[^>]*>\s*<span class="[^"]*bg-gray-100[^"]*"[^>]*>\s*Disabled\s*</span>}m
        )
      end

      it "shows unconfigured code-scanning coverage as inert" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: true, security_alert_types: [])

        get project_path(project)

        expect(response.body).to match(
          %r{Code Scanning Coverage\s*</dt>\s*<dd[^>]*>\s*<span class="[^"]*bg-gray-100[^"]*"[^>]*>\s*Not configured\s*</span>}m
        )
      end

      # @spec GITHUB-SYNC-018
      it "shows an unavailable security coverage failure and its retry" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: true,
          code_scanning_scan_error_kind: "permission",
          code_scanning_scan_error_reason: "Missing code-scanning permission",
          next_code_scanning_scan_at: 1.hour.from_now)

        get project_path(project)

        expect(response.body).to include("Code Scanning Coverage")
        expect(response.body).to include("Unavailable")
        expect(response.body).to include("Missing code-scanning permission")
        expect(response.body).to include("Next retry:")
        expect(response.body).to match(
          %r{Code Scanning Coverage\s*</dt>\s*<dd[^>]*>\s*<span class="[^"]*bg-amber-100[^"]*"[^>]*>\s*Unavailable\s*</span>}m
        )
      end

      it "shows edit automation link for users with update permission" do
        owner = create(:user, :owner, account: account)
        sign_in owner
        project = create(:project, account: account, github_token: github_token)
        get project_path(project)
        expect(response.body).to include("Edit automation settings")
      end

      it "hides edit automation link for users without update permission" do
        viewer = create(:user, :viewer, account: account)
        sign_in viewer
        project = create(:project, account: account, github_token: github_token)
        get project_path(project)
        expect(response.body).not_to include("Edit automation settings")
      end

      context "when knowledge collection has failed" do
        it "shows failure banner with failed collector names and error messages" do
          project = create(:project, account: account, github_token: github_token, knowledge_status: "failed")
          version = create(:project_version, project: project)
          create(:collector_run, :failed, project_version: version, collector_type: "code_structure",
            error_message: "Repository clone failed")
          create(:collector_run, :failed, project_version: version, collector_type: "dependency_graph",
            error_message: "Timeout parsing lockfile")

          get project_path(project)

          expect(response.body).to include("Knowledge collection failed")
          expect(response.body).to include("code_structure")
          expect(response.body).to include("Repository clone failed")
          expect(response.body).to include("dependency_graph")
          expect(response.body).to include("Timeout parsing lockfile")
        end

        it "shows fallback message when no collector-level errors exist" do
          project = create(:project, account: account, github_token: github_token, knowledge_status: "failed")
          create(:project_version, project: project)

          get project_path(project)

          expect(response.body).to include("Knowledge collection failed")
          expect(response.body).to include("no collector-level error details are available")
        end

        it "shows inline error rows for failed collector runs in the table" do
          project = create(:project, account: account, github_token: github_token, knowledge_status: "failed")
          version = create(:project_version, project: project)
          create(:collector_run, :failed, project_version: version, collector_type: "code_structure",
            error_message: "Clone failed")

          get project_path(project)

          expect(response.body).to include("bg-red-50")
          expect(response.body).to include("Error:")
          expect(response.body).to include("Clone failed")
        end

        it "redacts secrets from error messages in the banner and inline rows" do
          project = create(:project, account: account, github_token: github_token, knowledge_status: "failed")
          version = create(:project_version, project: project)
          token = [ "ghp_", "abc123def456ghi789jkl012mno345pqr678" ].join
          create(:collector_run, :failed, project_version: version, collector_type: "code_structure",
            error_message: "Clone failed: https://#{token}@github.com/org/repo.git")

          get project_path(project)

          expect(response.body).to include("code_structure")
          expect(response.body).not_to include(token)
        end

        it "does not show stale errors from previous versions in the banner" do
          project = create(:project, account: account, github_token: github_token, knowledge_status: "failed")
          old_version = create(:project_version, project: project, created_at: 1.day.ago)
          create(:collector_run, :failed, project_version: old_version, collector_type: "old_collector",
            error_message: "Old error from previous version")
          new_version = create(:project_version, project: project, created_at: Time.current)
          create(:collector_run, :completed, project_version: new_version, collector_type: "new_collector")

          get project_path(project)

          doc = Nokogiri::HTML(response.body)
          banner = doc.at_css("[role='alert']")
          expect(banner).to be_present
          expect(banner.text).not_to include("old_collector")
          expect(banner.text).to include("no collector-level error details are available")
        end
      end

      it "does not allow viewing projects from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, account: other_account)
        other_project = create(:project, account: other_account, github_token: other_token)
        get project_path(other_project)
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /projects/:id/start_preview" do
    before { sign_in user }

    it "queues a preview session in the pending state and redirects back to the preview panel" do
      project = create(:project, account: account, github_token: github_token, default_branch: "develop")
      previous = create(:preview_session, :ready, project: project, branch_name: "develop", tunnel_port: 8242,
        container_id: "container-live", agent_run: create(:agent_run, :running, :with_custom_prompt, project: project))
      stub_preview_container_removal(previous.container_id)

      expect {
        post start_preview_project_path(project)
      }.to have_enqueued_job(PreviewSessions::ProvisionJob)

      expect(response).to redirect_to("#{project_path(project)}#preview")
      expect(flash[:notice]).to include("Preview queued for develop.")
      session = project.preview_sessions.recent.first
      expect(session).to be_present
      expect(session.id).not_to eq(previous.id)
      expect(session.branch_name).to eq("develop")
      expect(session.status).to eq("pending")
      expect(session.tunnel_port).to be_nil
      preview_job = ActiveJob::Base.queue_adapter.enqueued_jobs.find do |job|
        job[:job] == PreviewSessions::ProvisionJob
      end
      expect(preview_job[:args]).to eq([ session.id ])
    end

    it "starts a preview session for an explicit branch name" do
      project = create(:project, account: account, github_token: github_token, default_branch: "main")

      post start_preview_project_path(project), params: { branch_name: "feature/review-me" }

      expect(response).to redirect_to("#{project_path(project)}#preview")
      expect(flash[:notice]).to include("feature/review-me")
      expect(project.preview_sessions.recent.first.branch_name).to eq("feature/review-me")
    end

    it "forbids viewers from starting a preview" do
      viewer = create(:user, :viewer, account: account)
      project = create(:project, account: account, github_token: github_token)

      sign_in viewer

      post start_preview_project_path(project)

      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq("You are not authorized to perform this action.")
    end
  end

  describe "POST /projects/:id/stop_preview" do
    before { sign_in user }

    it "stops the active preview session and tears down its live infrastructure" do
      project = create(:project, account: account, github_token: github_token)
      session = create(:preview_session, :ready, project: project, tunnel_port: 8251)
      reservation = PreviewTunnelPortReservation.create!(
        reservation_key: "preview_session:#{session.id}",
        tunnel_port: 8251
      )
      stub_preview_container_removal(session.container_id)

      post stop_preview_project_path(project)

      expect(response).to redirect_to("#{project_path(project)}#preview")
      expect(flash[:notice]).to eq("Preview stopped.")
      expect(session.reload.status).to eq("stopped")
      expect(session.tunnel_port).to be_nil
      # Real teardown: the tunnel port reservation is released back to the pool
      # and the preview container is removed, not just the row updated.
      expect_preview_infrastructure_torn_down(reservation:)
    end
  end

  describe "POST /projects/:id/restart_preview" do
    before { sign_in user }

    it "restarts the latest preview branch and replaces the active session" do
      project = create(:project, account: account, github_token: github_token)
      previous = create(:preview_session, :ready, project: project, branch_name: "feature/restart", tunnel_port: 8252)
      stub_preview_container_removal(previous.container_id)

      expect {
        post restart_preview_project_path(project)
      }.to have_enqueued_job(PreviewSessions::ProvisionJob)

      expect(response).to redirect_to("#{project_path(project)}#preview")
      expect(flash[:notice]).to include("Preview restarted for feature/restart.")
      expect(previous.reload.status).to eq("stopped")

      current = project.preview_sessions.recent.first
      expect(current.id).not_to eq(previous.id)
      expect(current.branch_name).to eq("feature/restart")
      expect(current.status).to eq("pending")
      expect(enqueued_preview_job_arg).to eq([ current.id ])
    end

    it "tears down the previous session's infrastructure before queueing the new one" do
      project = create(:project, account: account, github_token: github_token)
      previous = create(:preview_session, :ready, project: project, branch_name: "feature/restart", tunnel_port: 8252)
      reservation = PreviewTunnelPortReservation.create!(
        reservation_key: "preview_session:#{previous.id}",
        tunnel_port: 8252
      )
      stub_preview_container_removal(previous.container_id)

      post restart_preview_project_path(project)

      # Repeated restarts would otherwise leak reservations until the port pool
      # is exhausted and keep serving a preview the UI reports as stopped.
      expect_preview_infrastructure_torn_down(reservation:)
    end

    it "stops and tears down every in-flight session, so no session is stopped without its infrastructure being released" do
      project = create(:project, account: account, github_token: github_token)
      first = create(:preview_session, :ready, project: project, branch_name: "feature/a", tunnel_port: 8261)
      second = create(:preview_session, :ready, project: project, branch_name: "feature/b", tunnel_port: 8262)
      first_reservation = PreviewTunnelPortReservation.create!(
        reservation_key: "preview_session:#{first.id}", tunnel_port: 8261
      )
      second_reservation = PreviewTunnelPortReservation.create!(
        reservation_key: "preview_session:#{second.id}", tunnel_port: 8262
      )
      backend = stub_preview_container_removal_for_any

      post restart_preview_project_path(project)

      expect(first.reload).to be_stopped
      expect(second.reload).to be_stopped
      # The set we stop must be exactly the set we tear down: every stopped
      # session's tunnel port reservation and container is released, not just a
      # pre-lock snapshot subset (which would leak a session made non-terminal
      # between selection and the mark_stopped! sweep).
      expect(PreviewTunnelPortReservation.exists?(first_reservation.id)).to be(false)
      expect(PreviewTunnelPortReservation.exists?(second_reservation.id)).to be(false)
      expect(backend).to have_received(:delete_container).twice.with(anything, force: true, v: true)
    end
  end

  describe "GET /previews/:token" do
    before { sign_in user }

    it "redirects the exact token root to the trailing-slash proxy path" do
      project = create(:project, account: account, github_token: github_token, name: "My Project")
      session = create(:preview_session, :ready, project: project, branch_name: "feature/preview", framework: "rails",
        tunnel_port: 8242, expires_at: 20.minutes.from_now)
      session.update!(container_id: "container-live")

      get preview_path(session.token)

      # The exact `/previews/:token` root is not matched by the PreviewsProxy
      # middleware; the controller redirects to the trailing-slash URL so the
      # full proxy path serves it instead of proxying directly here.
      expect(response).to have_http_status(:moved_permanently)
      expect(response).to redirect_to("/previews/#{session.token}/")
    end

    it "supports nested preview paths on the same token route" do
      project = create(:project, account: account, github_token: github_token)
      session = create(:preview_session, :ready, project: project, branch_name: "feature/preview",
        tunnel_port: 8242, expires_at: 20.minutes.from_now)
      session.update!(container_id: "container-live")
      stub_preview_proxy_response

      get preview_path(session.token, path: "health")

      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("<html>ok</html>")
    end

    it "strips sensitive upstream headers while preserving safe caching headers" do
      project = create(:project, account: account, github_token: github_token)
      session = create(:preview_session, project: project, branch_name: "feature/proxy", status: "ready",
        tunnel_port: 8242, container_id: "container-123", expires_at: 20.minutes.from_now)
      stub_preview_proxy_response

      get preview_path(session.token, path: "health")

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Etag"]).to eq(%("preview-etag"))
      expect(response.headers["Set-Cookie"]).not_to include("_paid_session=attacker")
      expect(response.headers["Connection"]).to be_nil
      expect(response.headers["X-Frame-Options"]).to eq("SAMEORIGIN")
      expect(response.body).to eq("<html>ok</html>")
    end

    it "returns bad gateway over the proxy path when the tunnel never accepts the connection" do
      project = create(:project, account: account, github_token: github_token)
      session = create(:preview_session, project: project, branch_name: "feature/proxy", status: "ready",
        tunnel_port: 8242, container_id: "container-123", expires_at: 20.minutes.from_now)
      allow(Net::HTTP).to receive(:new).with("127.0.0.1", 8242).and_raise(Errno::ECONNREFUSED, "Connection refused")

      get "#{session.proxy_prefix}/"

      expect(response).to have_http_status(:bad_gateway)
      expect(response.body).to include("Preview upstream unavailable")
    end

    it "returns not found for expired preview sessions" do
      project = create(:project, account: account, github_token: github_token)
      session = create(:preview_session, :expired, project: project, branch_name: "feature/preview", tunnel_port: 8242)

      get preview_path(session.token)

      expect(response).to have_http_status(:not_found)
    end
  end

  def stub_preview_proxy_response
    upstream_response = instance_double(Net::HTTPResponse, code: "200", content_type: "text/html", body: "<html>ok</html>")
    http = instance_double(Net::HTTP)
    request = instance_double(Net::HTTP::Get)

    allow(Net::HTTP).to receive(:new).with("127.0.0.1", 8242).and_return(http)
    allow(http).to receive(:open_timeout=).with(2)
    allow(http).to receive(:read_timeout=).with(5)
    allow(http).to receive(:active?).and_return(false)
    allow(http).to receive(:request).with(request).and_yield(upstream_response)
    allow(Net::HTTP::Get).to receive(:new).and_return(request)
    allow(request).to receive(:[]=)
    allow(request).to receive(:request_body_permitted?).and_return(false)
    allow(request).to receive(:body=)
    allow(upstream_response).to receive(:each_header).and_yield("cache-control", "no-store")
      .and_yield("etag", %("preview-etag"))
      .and_yield("set-cookie", "_paid_session=attacker")
      .and_yield("connection", "keep-alive")
      .and_yield("x-frame-options", "DENY")
    allow(upstream_response).to receive(:get_fields).with("set-cookie").and_return([ "_paid_session=attacker" ])
    allow(upstream_response).to receive(:read_body).and_yield("<html>ok</html>")
  end

  describe "GET /projects/:id/edit" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        get edit_project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before do
        sign_in user
        allow(Projects::Screenshots::RepoConfig).to receive(:call).and_return(empty_screenshot_repo_config_result)
        allow(Projects::ForkParentPrefill).to receive(:call).and_return(empty_upstream_prefill)
      end

      it "shows the edit form" do
        project = create(:project, account: account, github_token: github_token, name: "My Project")
        get edit_project_path(project)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Edit Project")
        expect(response.body).to include("My Project")
      end

      it "shows security automation controls in the automation section" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: true)

        get edit_project_path(project)

        expect(response.body).to include("Auto-Scan Security Alerts")
        expect(response.body).to include('name="project[auto_scan_security]"')
      end

      it "shows security scanning controls when auto_scan_security is disabled" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: false)

        get edit_project_path(project)

        expect(response.body).to include("Auto-Scan Security Alerts")
        expect(response.body).to include('name="project[auto_scan_security]"')
      end

      it "shows the confidence-driven policy selection and enrollment guard" do # @spec CONFIDENCE-DELIVERY-001 @spec CONFIDENCE-DELIVERY-014
        project = create(:project, account: account, github_token: github_token, new_feature_delivery_policy: "confidence_driven")

        get edit_project_path(project)

        expect(response.body).to include("New Feature Delivery Policy")
        expect(response.body).to include('name="project[new_feature_delivery_policy]"')
        expect(response.body).to include('name="project[confidence_delivery_enrollment_enabled]"')
        expect(response.body).to include("Confidence-driven work remains held")
      end

      it "shows the question-exploration rollout setting, disabled by default" do # @spec QUESTION-EXPLORATION-019
        project = create(:project, account: account, github_token: github_token)

        expect(project.question_exploration_enabled).to be(false)
        get edit_project_path(project)

        expect(response.body).to include('name="project[question_exploration_enabled]"')
        expect(response.body).to include("Enable question exploration conversations")
      end

      it "updates the question-exploration rollout setting through the settings form" do # @spec QUESTION-EXPLORATION-019
        project = create(:project, account: account, github_token: github_token)

        patch project_path(project), params: { project: { question_exploration_enabled: true } }

        expect(project.reload.question_exploration_enabled).to be(true)
      end

      # @spec GITHUB-SYNC-020
      it "explains unavailable code scanning and offers a refresh in settings" do
        allow(ProjectWorkflowManager).to receive(:start_polling)
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "dependabot" ],
          code_scanning_scan_error_kind: "unavailable",
          code_scanning_scan_error_reason: "Code scanning is not enabled for this repository.")

        get edit_project_path(project)

        expect(response.body).to include("Code scanning is not enabled for this repository.")
        expect(response.body).to include("Refresh code-scanning availability")
        expect(response.body).to include("form=\"code-scanning-refresh-form\"")
        expect(response.body).to include(%(action="#{refresh_code_scanning_availability_project_path(project)}"))
      end

      it "shows the repository name (not editable)" do
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")
        get edit_project_path(project)
        expect(response.body).to include("octocat/hello")
        expect(response.body).to include("cannot be changed")
      end

      it "defaults the auth source selector to PAT for token-backed projects" do
        project = create(:project, account: account, github_token: github_token)

        get edit_project_path(project)

        expect(response.body).to include('value="pat" checked="checked"')
        expect(response.body).to include('class="mt-4 hidden" data-project-settings-form-target="appPanel"')
        expect(response.body).to include('class="mt-4" data-project-settings-form-target="patPanel"')
        expect(response.body).to include("Add GitHub Token")
      end

      it "defaults the auth source selector to the Paid Agents App for app-backed projects" do
        project = create(:project, :with_github_installation, account: account)

        get edit_project_path(project)

        expect(response.body).to include('value="app" checked="checked"')
        expect(response.body).to include('class="mt-4" data-project-settings-form-target="appPanel"')
        expect(response.body).to include('class="mt-4 hidden" data-project-settings-form-target="patPanel"')
      end

      it "shows install instructions when the Paid Agents App does not cover the repository" do
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")

        get edit_project_path(project)

        expect(response.body).to include("Install the Paid Agents App for this repository")
        expect(response.body).to include(Github::AppRegistry.install_url)
      end

      it "hides install instructions when an installation covers the repository" do
        create(:github_installation, account: account, accessible_repositories: [ { "full_name" => "octocat/hello", "id" => 123 } ])
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")

        get edit_project_path(project)

        expect(response.body).to include("Paid Agents App detected")
        expect(response.body).not_to include("Install the Paid Agents App for this repository")
      end

      it "shows quality pause details and resume action when paused" do
        project = create(:project, account: account, github_token: github_token,
          quality_paused_at: 1.hour.ago,
          quality_pause_metadata: {
            "composite_score" => 0.32,
            "threshold" => 0.5,
            "metric_type" => "composite_score",
            "goal_type" => "create_pr",
            "sample_size" => 3,
            "recent_scores" => [ 0.2, 0.3, 0.46 ]
          })

        get edit_project_path(project)

        expect(response.body).to include("Quality Pause")
        expect(response.body).to include("Paused")
        expect(response.body).to include("32.0%")
        expect(response.body).to include("50.0%")
        expect(response.body).to include("20.0%")
        expect(response.body).to include(quality_resume_project_path(project))
      end

      it "shows running quality pause status when not paused" do
        project = create(:project, account: account, github_token: github_token)

        get edit_project_path(project)

        expect(response.body).to include("Quality Pause")
        expect(response.body).to include("Automatic work is not paused by quality gates.")
        expect(response.body).not_to include(quality_resume_project_path(project))
      end

      it "hides review method settings for disabled review types" do
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "enabled" => false,
          "methods" => {
            "copilot" => { "enabled" => false, "termination" => { "max_review_rounds" => 3 } }
          }
        })

        get edit_project_path(project)

        doc = Nokogiri::HTML(response.body)
        panel = doc.at_css("#review_copilot_settings")
        checkbox = doc.at_css("#review_copilot_enabled")

        expect(panel).to be_present
        expect(panel.has_attribute?("inert")).to be true
        expect(panel["data-collapsible-panel-target"]).to eq("panel")
        expect(checkbox["data-action"]).to eq("change->collapsible-panel#toggle")
      end

      it "shows review method settings for enabled review types" do
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "enabled" => true,
          "methods" => {
            "manual" => {
              "enabled" => true,
              "reviewer_login" => "octocat",
              "termination" => { "max_review_rounds" => 2 }
            }
          }
        })

        get edit_project_path(project)

        doc = Nokogiri::HTML(response.body)
        panel = doc.at_css("#review_manual_settings")

        expect(panel).to be_present
        expect(panel.has_attribute?("inert")).to be false
        expect(panel["class"]).to include("max-h-[2000px]")
      end

      it "renders the review_depth preset selector inside the paid_agent settings" do # @spec REVIEW-DEPTH-002
        allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "enabled" => true,
          "methods" => {
            "paid_agent" => {
              "enabled" => true,
              "review_depth" => "thorough",
              "termination" => { "max_review_rounds" => 2, "stop_when_no_comments" => true }
            }
          }
        })

        get edit_project_path(project)

        doc = Nokogiri::HTML(response.body)
        select = doc.at_css("select[name='project[review_settings][methods][paid_agent][review_depth]']")

        expect(select).to be_present
        selected = doc.css("select[name='project[review_settings][methods][paid_agent][review_depth]'] option[selected]")
        expect(selected.map { |opt| opt["value"] }).to include("thorough")
        expect(doc.css("option[value='focused']")).not_to be_empty
        expect(doc.css("option[value='balanced']")).not_to be_empty
        expect(doc.css("option[value='thorough']")).not_to be_empty
      end

      # @spec MAIN-CI-007
      it "renders main CI recovery controls with the configured policy" do
        project = create(:project, account: account, github_token: github_token, review_settings: {
          "main_ci_recovery" => {
            "enabled" => true,
            "required_workflows" => [ ".github/workflows/ci.yml" ],
            "executor_revision" => "e" * 40
          }
        })

        get edit_project_path(project)

        doc = Nokogiri::HTML(response.body)
        expect(doc.at_css("#project_main_ci_recovery_enabled")["checked"]).to eq("checked")
        expect(doc.at_css("#project_main_ci_recovery_required_workflows").text).to include(".github/workflows/ci.yml")
        expect(doc.at_css("#project_main_ci_recovery_executor_revision")["value"]).to eq("e" * 40)
      end

      it "shows screenshot settings preview and repo conflicts" do
        project = create(:project, account: account, github_token: github_token, screenshot_settings: {
          "enabled" => true,
          "driver" => "cuprite",
          "service_dependencies" => [ "postgres" ],
          "setup_commands" => [ "bin/setup --skip-server" ],
          "config_path" => ".paid/screenshots.yml"
        })

        allow(Projects::Screenshots::RepoConfig).to receive(:call).and_return(screenshot_repo_config_result(
          config: { "driver" => "playwright", "services" => [ "redis" ] },
          content: <<~YAML
            driver: playwright
            services:
              - redis
          YAML
        ))

        get edit_project_path(project)

        expect(response.body).to include("Screenshots")
        expect(response.body).to include("Merged Config Preview")
        expect(response.body).to include("Config Conflicts")
        expect(response.body).to include("driver: cuprite")
      end

      it "wires Enter in settings inputs to the save submitter" do
        project = create(:project, account: account, github_token: github_token)

        get edit_project_path(project)

        doc = Nokogiri::HTML(response.body)
        form = doc.at_css("form[action='#{project_path(project)}']")
        save_button = form.at_css("input[data-project-settings-form-target='saveButton']")
        auto_detect_button = doc.at_css("button[name='screenshot_action'][value='detect']")

        expect(form["data-controller"]).to include("project-settings-form")
        expect(form["data-action"]).to include("keydown->project-settings-form#submitOnEnter")
        expect(save_button).to be_present
        expect(auto_detect_button["type"]).to eq("submit")
      end
    end
  end

  describe "PATCH /projects/:id" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        patch project_path(project), params: { project: { name: "Updated Name" } }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before do
        sign_in user
        allow(Projects::Screenshots::RepoConfig).to receive(:call).and_return(empty_screenshot_repo_config_result)
        allow(Projects::ForkParentPrefill).to receive(:call).and_return(empty_upstream_prefill)
      end

  let(:screenshot_update_params) do
        {
          project: {
            screenshot_settings: {
              enabled: "1",
              driver: "cuprite",
              config_path: ".paid/screenshots.yml",
              auto_capture: "1",
              service_dependencies: [ "postgres", "redis" ],
              setup_commands_text: "bin/setup --skip-server\nbin/rails db:prepare\n"
            }
          }
        }
      end

      def expect_lid_redetection(project, detection_result)
        expect(response).to redirect_to(project_path(project))
        expect(Projects::DetectLidMode).to have_received(:from_project_repository).with(project:, force: true)
        expect(project.reload.lid_mode).to eq("full")
        expect(project.lid_detection).to include(
          "version" => detection_result[:version],
          "sources" => detection_result[:sources]
        )
      end

      # @spec PR-ESCALATION-030
      it "preserves an invalid suspension input and the stored deadline on validation failure" do
        deadline = 1.week.from_now.utc.change(usec: 0)
        project = create(:project, account: account, github_token: github_token,
          pr_escalation_limits_suspended_until: deadline)

        patch project_path(project), params: { project: { pr_escalation_limits_suspended_until: "tomorrow" } }

        expect(response).to have_http_status(:unprocessable_content)
        input = Nokogiri::HTML(response.body).at_css("input[name='project[pr_escalation_limits_suspended_until]']")
        expect(input["value"]).to eq("tomorrow")
        expect(project.reload.pr_escalation_limits_suspended_until).to eq(deadline)
      end

      # @spec DEPENDABOT-COVERAGE-002
      it "keeps the Dependabot warning and enable action when a settings save fails validation" do
        allow(ProjectWorkflowManager).to receive(:start_polling)
        project = create(:project, account: account, github_token: github_token)
        publish_dependabot_ingestion_notification(project, reason: "disabled_repository_configuration")

        patch project_path(project), params: { project: { pr_escalation_limits_suspended_until: "tomorrow" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("Dependabot alerts are disabled for")
        expect(response.body).to include("<code>#{project.full_name}</code>")
        expect(response.body).to include("Enable Dependabot alerts")
      end

      # @spec PR-ESCALATION-030
      it "sets and clears the PR escalation suspension deadline" do
        project = create(:project, account: account, github_token: github_token)
        deadline = 1.week.from_now.utc.change(usec: 0)

        patch project_path(project), params: { project: { pr_escalation_limits_suspended_until: deadline.iso8601 } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.pr_escalation_limits_suspended_until).to eq(deadline)
        event = account.account_activity_events.where(action: "project.updated", subject: project).last
        expect(event.metadata.fetch("pr_escalation_limits_suspended_until")).to eq(deadline.iso8601(6))
        expect(event.actor_id).to eq(user.id)

        patch project_path(project), params: { project: { pr_escalation_limits_suspended_until: "" } }

        expect(project.reload.pr_escalation_limits_suspended_until).to be_nil
        event = account.account_activity_events.where(action: "project.updated", subject: project).last
        expect(event.metadata.fetch("pr_escalation_limits_suspended_until")).to be_nil
      end

      it "updates the project and redirects with a success message" do
        project = create(:project, account: account, github_token: github_token, name: "Old Name")
        patch project_path(project), params: { project: { name: "New Name" } }
        expect(project.reload.name).to eq("New Name")
        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to include("successfully updated")
      end

      describe "label integration opt-in" do # @spec LABEL-INTEGRATION-009
        let(:project) { create(:project, account: account, github_token: github_token, label_integration_mode: "read_only") }
        let(:provisioning_result) do
          instance_double(Projects::EnsureStandardLabels::Result, any_errors?: false, notice_message: "Labels synced.")
        end

        before do
          allow(Projects::EnsureStandardLabels).to receive(:call).and_return(provisioning_result)
        end

        it "explains the per-project label opt-in in settings" do
          get edit_project_path(project)

          expect(response.body).to include("New projects start read-only")
          expect(response.body).to include("Read &amp; write")
        end

        it "requires confirmation before enabling read and write" do
          patch project_path(project), params: { project: { label_integration_mode: "read_write" } }

          expect(project.reload.label_integration_mode).to eq("read_only")
          expect(Projects::EnsureStandardLabels).not_to have_received(:call)
        end

        it "provisions labels after a confirmed transition to read and write" do
          patch project_path(project), params: {
            project: { label_integration_mode: "read_write" }, label_mode_transition_confirmed: "true"
          }

          expect(project.reload.label_integration_mode).to eq("read_write")
          expect(Projects::EnsureStandardLabels).to have_received(:call).with(project: project)
        end

        it "saves the mode and exposes a retryable provisioning failure" do
          allow(provisioning_result).to receive_messages(
            any_errors?: true,
            notice_message: "GitHub denied label creation."
          )

          patch project_path(project), params: {
            project: { label_integration_mode: "read_write" }, label_mode_transition_confirmed: "true"
          }

          expect(project.reload.label_integration_mode).to eq("read_write")
          expect(response).to redirect_to(edit_project_path(project, anchor: "labels"))
          expect(flash[:alert]).to include("settings were saved", "Sync Labels to GitHub")
        end

        it "does not provision when changing between non-writing modes" do
          patch project_path(project), params: {
            project: { label_integration_mode: "ignored" }, label_mode_transition_confirmed: "true"
          }

          expect(project.reload.label_integration_mode).to eq("ignored")
          expect(Projects::EnsureStandardLabels).not_to have_received(:call)
        end

        it "retries a failed opt-in through Sync Labels to GitHub" do
          project.update!(label_integration_mode: "read_write")

          post ensure_labels_project_path(project)

          expect(Projects::EnsureStandardLabels).to have_received(:call).with(project: project)
        end
      end

      it "allows updating poll interval" do
        project = create(:project, account: account, github_token: github_token, poll_interval_seconds: 60)
        patch project_path(project), params: { project: { poll_interval_seconds: 120 } }
        expect(project.reload.poll_interval_seconds).to eq(120)
      end

      it "allows toggling active status" do
        project = create(:project, account: account, github_token: github_token, active: true)
        patch project_path(project), params: { project: { active: false } }
        expect(project.reload.active).to be false
      end

      it "updates the confidence-driven enrollment policy" do # @spec CONFIDENCE-DELIVERY-001
        project = create(:project, account: account, github_token: github_token)
        FeatureFlags.enable!(:confidence_driven_delivery, project: project)
        FeatureFlags.enable!(:approved_intent_amendments, project: project)
        FeatureFlags.enable!(:intent_conformance_enforcement, project: project)

        patch project_path(project), params: { project: {
          new_feature_delivery_policy: "confidence_driven",
          confidence_delivery_enrollment_enabled: true
        } }

        expect(project.reload).to have_attributes(
          new_feature_delivery_policy: "confidence_driven",
          confidence_delivery_enrollment_enabled: true
        )
      end

      it "allows updating auto_fix_merge_conflicts" do
        project = create(:project, account: account, github_token: github_token, auto_fix_merge_conflicts: false)
        patch project_path(project), params: { project: { auto_fix_merge_conflicts: true } }
        expect(project.reload.auto_fix_merge_conflicts).to be true
      end

      it "persists max draft review rounds" do
        project = create(:project, account: account, github_token: github_token, max_draft_review_rounds: 10)

        expect {
          patch project_path(project), params: { project: { max_draft_review_rounds: 4 } }
        }.to change { project.reload.max_draft_review_rounds }.from(10).to(4)

        expect(response).to redirect_to(project_path(project))
      end

      it "persists zero max draft review rounds" do
        project = create(:project, account: account, github_token: github_token, max_draft_review_rounds: 10)

        expect {
          patch project_path(project), params: { project: { max_draft_review_rounds: 0 } }
        }.to change { project.reload.max_draft_review_rounds }.from(10).to(0)

        expect(response).to redirect_to(project_path(project))
      end

      # @spec PR-ESCALATION-024
      it "persists the PR approval escalation ceiling" do
        project = create(:project, account: account, github_token: github_token, pr_approval_escalation_hours: 24)

        expect {
          patch project_path(project), params: { project: { pr_approval_escalation_hours: 6 } }
        }.to change { project.reload.pr_approval_escalation_hours }.from(24).to(6)

        expect(response).to redirect_to(project_path(project))
      end

      it "persists screenshot settings" do
        project = create(:project, account: account, github_token: github_token)
        patch project_path(project), params: screenshot_update_params

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.screenshot_settings).to include(
          "enabled" => true,
          "driver" => "cuprite",
          "config_path" => ".paid/screenshots.yml",
          "auto_capture" => true,
          "service_dependencies" => %w[postgres redis],
          "setup_commands" => [ "bin/setup --skip-server", "bin/rails db:prepare" ]
        )
      end

      it "persists verification_enabled and attaches the playwright-mcp MCP definition" do
        project = create(:project, account: account, github_token: github_token)

        patch project_path(project), params: {
          project: {
            screenshot_settings: {
              enabled: "0",
              auto_capture: "0",
              verification_enabled: "1"
            }
          }
        }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.verification_enabled?).to be true

        definition = project.account.mcp_server_definitions.find_by(name: Project::PLAYWRIGHT_MCP_NAME)
        expect(definition).to be_present
        expect(project.project_mcp_servers.exists?(mcp_server_definition: definition)).to be true
      end

      it "re-renders validation errors when screenshot repo config loading fails" do
        project = create(:project, account: account, github_token: github_token)
        allow(Projects::Screenshots::RepoConfig).to receive(:call).and_raise(StandardError, "GitHub is down")

        patch project_path(project), params: { project: { name: "" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("Could not load repository screenshot config: GitHub is down")
      end

      describe "PR target / upstream contributions (#4076)" do # @spec PR-TARGET-001
        let(:project) do
          create(:project, account: account, github_token: github_token,
            owner: "stenoai", repo: "stenoai", name: "stenoai fork")
        end

        it "persists pr_target=upstream and upstream_full_name when both are valid" do # @spec PR-TARGET-001, PR-TARGET-006
          patch project_path(project), params: {
            project: {
              pr_target: "upstream", upstream_full_name: "stenolabs/stenoai",
              auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false
            }
          }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload).to have_attributes(
            pr_target: "upstream",
            upstream_full_name: "stenolabs/stenoai"
          )
        end

        it "rejects pr_target=upstream when upstream_full_name is missing" do # @spec PR-TARGET-005
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.detected("stenolabs/stenoai")
          )

          patch project_path(project), params: {
            project: { pr_target: "upstream", upstream_full_name: "" }
          }

          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("required when PR target is upstream")
          expect(response.body).to match(
            /<input(?=[^>]*id="project_upstream_full_name")(?=[^>]*value="")[^>]*>/
          )
          expect(project.reload.pr_target).to eq("own_repo")
        end

        it "rejects upstream_full_name matching the project's own repository" do # @spec PR-TARGET-008
          patch project_path(project), params: {
            project: { pr_target: "upstream", upstream_full_name: "stenoai/stenoai" }
          }

          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("must differ")
          expect(project.reload.pr_target).to eq("own_repo")
        end

        it "shows the self-match error when own_repo is selected" do # @spec PR-TARGET-008
          patch project_path(project), params: {
            project: { pr_target: "own_repo", upstream_full_name: "stenoai/stenoai" }
          }

          expect(response).to have_http_status(:unprocessable_content)
          document = Nokogiri::HTML5(response.body)
          expect(document.text).to include("must differ from this project's repository (stenoai/stenoai)")
          upstream_panel = document.at_css('[data-project-settings-form-target="prTargetUpstreamPanel"]')
          expect(upstream_panel["class"]).to include("hidden")
          expect(upstream_panel.at_xpath('.//p[contains(., "must differ")]')).to be_nil
          expect(project.reload.pr_target).to eq("own_repo")
        end

        it "rejects a malformed upstream_full_name slug" do # @spec PR-TARGET-006
          patch project_path(project), params: {
            project: { pr_target: "upstream", upstream_full_name: "not a slug" }
          }

          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("must be a valid owner/repo")
        end

        it "switches back to pr_target=own_repo without requiring upstream_full_name" do # @spec PR-TARGET-002
          project.update!(pr_target: "upstream", upstream_full_name: "stenolabs/stenoai",
            auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false)

          patch project_path(project), params: { project: { pr_target: "own_repo" } }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload).to have_attributes(pr_target: "own_repo")
        end
      end

      describe "PR target settings form rendering (#4076)" do # @spec PR-TARGET-002, PR-TARGET-003, PR-TARGET-009
        let(:project) do
          create(:project, account: account, github_token: github_token,
            owner: "stenoai", repo: "stenoai", name: "stenoai fork")
        end

        it "renders the upstream fieldset with own_repo selected by default" do
          get edit_project_path(project)

          expect(response).to have_http_status(:ok)
          expect(response.body).to include("Open Source / Upstream Contributions")
          expect(response.body).to include("Open PRs in this repository")
          expect(response.body).to include("Open PRs in the upstream repository")
          expect(response.body).to include('value="own_repo"')
        end

        it "prefills the upstream field from the detected fork parent while allowing edits" do # @spec PR-TARGET-009
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.detected("stenolabs/stenoai")
          )

          get edit_project_path(project)

          expect(response.body).to match(
            /<input(?=[^>]*id="project_upstream_full_name")(?=[^>]*value="stenolabs\/stenoai")[^>]*>/
          )
          expect(response.body).to include("Detected from fork parent:")
        end

        it "renders the upstream option as selected when pr_target is upstream" do
          project.update!(pr_target: "upstream", upstream_full_name: "stenolabs/stenoai",
            auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false)
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.detected("stenolabs/stenoai")
          )

          get edit_project_path(project)

          expect(response.body).to include("Detected from fork parent:")
          expect(response.body).to include("stenolabs/stenoai")
        end

        it "applies opacity-50 to gated sections when pr_target=upstream" do # @spec PR-TARGET-003
          project.update!(pr_target: "upstream", upstream_full_name: "stenolabs/stenoai",
            auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false)

          get edit_project_path(project)

          assert_gated_sections_greyed_out(response.body)
        end

        it "does not apply opacity-50 when pr_target=own_repo" do
          get edit_project_path(project)

          matcher = /<[^>]+data-attribute="owner_reviewer_login"[^>]*opacity-50|<[^>]+class="[^"]*opacity-50[^"]*"[^>]*data-attribute="owner_reviewer_login"/m
          expect(response.body).not_to match(matcher)
        end

        it "renders the manual upstream entry hint when fork-parent detection fails" do # @spec PR-TARGET-009, PR-TARGET-013
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.unavailable("github_request_failed")
          )

          get edit_project_path(project)

          expect(response.body).to include("Open Source / Upstream Contributions")
          expect(response.body).to include("Enter the")
          expect(response.body).not_to include("Detected from fork parent")
        end
      end

      describe "Upstream section visibility (#4145)" do # @spec PR-TARGET-013
        let(:project) do
          create(:project, account: account, github_token: github_token,
            owner: "stenoai", repo: "stenoai", name: "stenoai fork")
        end

        it "shows the section when a fork parent is detected" do
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.detected("stenolabs/stenoai")
          )

          get edit_project_path(project)

          expect(response.body).to include("Open Source / Upstream Contributions")
        end

        it "hides the section when the repository is definitively not a fork" do
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.unavailable(Projects::ForkParentPrefill::NOT_A_FORK_REASON)
          )

          get edit_project_path(project)

          expect(response.body).not_to include("Open Source / Upstream Contributions")
          document = Nokogiri::HTML5(response.body)
          expect(document.at_css("#pr-target")).to be_nil
        end

        it "keeps the section visible when already configured for upstream, even if not detected as a fork" do
          project.update!(pr_target: "upstream", upstream_full_name: "stenolabs/stenoai",
            auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false)
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.unavailable(Projects::ForkParentPrefill::NOT_A_FORK_REASON)
          )

          get edit_project_path(project)

          expect(response.body).to include("Open Source / Upstream Contributions")
        end

        it "fails open and shows the section when GitHub credentials are missing" do
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.unavailable("no_github_credential")
          )

          get edit_project_path(project)

          expect(response.body).to include("Open Source / Upstream Contributions")
        end

        it "fails open and shows the section when detection raises a controller failure" do
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.unavailable("controller_failure")
          )

          get edit_project_path(project)

          expect(response.body).to include("Open Source / Upstream Contributions")
        end

        it "fails open and shows the section when the detected parent is the project itself" do # @spec PR-TARGET-013
          allow(Projects::ForkParentPrefill).to receive(:call).and_return(
            Projects::ForkParentPrefill::Prefill.unavailable("same_as_project")
          )

          get edit_project_path(project)

          expect(response.body).to include("Open Source / Upstream Contributions")
        end
      end

      it "links to project pre-commit requirements from settings" do
        project = create(:project, account: account, github_token: github_token)
        get edit_project_path(project)

        expect(response.body).to include(project_pre_commit_requirements_path(project))
      end

      it "allows updating priority label names" do
        project = create(:project, account: account, github_token: github_token)
        patch project_path(project), params: {
          project: { priority_labels: { "P1" => "urgent", "P2" => "normal", "P3" => "low" } }
        }
        expect(response).to redirect_to(project)
        expect(project.reload.priority_labels).to eq("P1" => "urgent", "P2" => "normal", "P3" => "low")
      end

      it "allows updating project auto-pick skip labels" do
        project = create(:project, account: account, github_token: github_token)

        patch project_path(project), params: {
          project: {
            auto_pick_skip_labels_override: "1",
            auto_pick_skip_labels_csv: "planning, research"
          }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.auto_pick_skip_labels).to eq(%w[planning research])
      end

      it "allows a project override to skip no labels" do
        project = create(:project, account: account, github_token: github_token, auto_pick_skip_labels: %w[planning])

        patch project_path(project), params: {
          project: {
            auto_pick_skip_labels_override: "1",
            auto_pick_skip_labels_csv: ""
          }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.auto_pick_skip_labels).to eq([])
      end

      it "clears the project skip-label override when override is disabled" do
        project = create(:project, account: account, github_token: github_token, auto_pick_skip_labels: %w[planning])

        patch project_path(project), params: {
          project: {
            auto_pick_skip_labels_override: "0",
            auto_pick_skip_labels_csv: "planning, research"
          }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.auto_pick_skip_labels).to be_nil
      end

      it "rejects blank priority label values" do
        project = create(:project, account: account, github_token: github_token,
          priority_labels: { "P1" => "P1", "P2" => "P2", "P3" => "P3" })
        patch project_path(project), params: {
          project: { priority_labels: { "P1" => "", "P2" => "normal", "P3" => "low" } }
        }
        expect(response).to have_http_status(:unprocessable_content)
        expect(project.reload.priority_labels).to eq("P1" => "P1", "P2" => "P2", "P3" => "P3")
      end

      it "preserves priority labels when param is omitted" do
        project = create(:project, account: account, github_token: github_token,
          priority_labels: { "P1" => "urgent", "P2" => "normal", "P3" => "low" })
        patch project_path(project), params: { project: { generated_label_name: "ai-gen" } }
        expect(response).to redirect_to(project)
        expect(project.reload.priority_labels).to eq("P1" => "urgent", "P2" => "normal", "P3" => "low")
      end

      it "allows updating security scanning settings" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: false)

        patch project_path(project), params: { project: { auto_scan_security: true } }

        expect(project.reload.auto_scan_security).to be true
      end

      # @spec GITHUB-SYNC-020
      it "checks availability before restoring code scanning when security scanning is enabled" do
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: false, security_alert_types: [ "dependabot" ])
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:code_scanning_available?)
          .with(project.full_name)
          .and_raise(GithubClient::ApiError.new("Code scanning is not enabled for this repository.", status: 403))

        patch project_path(project), params: { project: { auto_scan_security: true } }

        expect(project.reload).to have_attributes(
          auto_scan_security: true,
          security_alert_types: [ "dependabot" ],
          code_scanning_scan_error_kind: "unavailable"
        )
      end

      it "keeps settings updates successful when the availability probe has a transport failure" do # @spec GITHUB-SYNC-020
        project = create(:project, account: account, github_token: github_token,
          auto_scan_security: false, security_alert_types: [ "dependabot" ])
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:code_scanning_available?)
          .with(project.full_name).and_raise(Faraday::Error.new("connection failed"))

        patch project_path(project), params: { project: { auto_scan_security: true } }

        expect(response).to redirect_to(project)
        expect(project.reload.security_alert_types).to eq([ "dependabot" ])
      end

      # @spec GITHUB-SYNC-020
      it "refreshes and explicitly restores code scanning after GitHub setup" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "dependabot" ], code_scanning_scan_error_kind: "unavailable")
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:code_scanning_available?)
          .with(project.full_name).and_return(true)

        post refresh_code_scanning_availability_project_path(project)

        expect(project.reload.security_alert_types).to contain_exactly("dependabot", "code_scanning")
      end

      it "reports a transport failure when refreshing availability" do # @spec GITHUB-SYNC-020
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "dependabot" ], code_scanning_scan_error_kind: "unavailable")
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:code_scanning_available?)
          .with(project.full_name).and_raise(Faraday::Error.new("connection failed"))

        post refresh_code_scanning_availability_project_path(project)

        expect(response).to redirect_to(edit_project_path(project))
        expect(flash[:alert]).to include("Could not refresh code-scanning availability")
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "lets operators opt Dependabot back in for projects left by #619 with only code scanning" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "code_scanning" ])

        patch project_path(project), params: {
          project: { security_alert_types: [ "dependabot", "code_scanning" ] }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.security_alert_types).to contain_exactly("dependabot", "code_scanning")
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "lets operators opt out of Dependabot without touching code scanning" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: %w[dependabot code_scanning])

        patch project_path(project), params: {
          project: { security_alert_types: [ "code_scanning" ] }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.security_alert_types).to eq([ "code_scanning" ])
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "lets operators disable every alert source by unchecking every checkbox" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: %w[dependabot code_scanning])

        patch project_path(project), params: {
          project: { security_alert_types: [ "" ] }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.security_alert_types).to eq([])
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "preserves the existing selection when the form omits security_alert_types entirely" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "code_scanning" ])

        patch project_path(project), params: { project: { generated_label_name: "ai-gen" } }

        expect(response).to redirect_to(project)
        expect(project.reload.security_alert_types).to eq([ "code_scanning" ])
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "drops unknown security_alert_types values submitted via tampering" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "code_scanning" ])

        patch project_path(project), params: {
          project: { security_alert_types: [ "code_scanning", "bogus_source" ] }
        }

        expect(response).to redirect_to(project)
        expect(project.reload.security_alert_types).to eq([ "code_scanning" ])
      end

      # @spec DEPENDABOT-COVERAGE-001
      it "renders security alert source checkboxes in the edit form" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: %w[dependabot code_scanning])

        get edit_project_path(project)

        expect(response.body).to include("Dependabot alerts")
        expect(response.body).to include("Code scanning alerts")
        expect(response.body).to include('name="project[security_alert_types][]"')
        expect(response.body).to include('value="dependabot"')
        expect(response.body).to include('value="code_scanning"')
      end

      it "allows updating the TDD mode" do # @spec TDD-MODE-002
        project = create(:project, account: account, github_token: github_token, tdd_mode: "off")

        patch project_path(project), params: { project: { tdd_mode: "strict" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.tdd_mode).to eq("strict")
      end

      it "allows forcing lid mode from project settings" do
        project = create(:project, account: account, github_token: github_token, lid_mode: nil)

        patch project_path(project), params: { project: { lid_mode: "scoped" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.lid_mode).to eq("scoped")
        expect(project.lid_mode_overridden?).to be true
      end

      it "does not lock lid mode when the form re-submits an unchanged value" do
        project = create(:project, account: account, github_token: github_token,
          lid_mode: "full", lid_mode_overridden: false)

        patch project_path(project), params: { project: { lid_mode: "full" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.lid_mode).to eq("full")
        expect(project.lid_mode_overridden?).to be false
      end

      it "preserves an existing lid mode override when the value is unchanged" do
        project = create(:project, account: account, github_token: github_token,
          lid_mode: "scoped", lid_mode_overridden: true)

        patch project_path(project), params: { project: { lid_mode: "scoped" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.lid_mode).to eq("scoped")
        expect(project.lid_mode_overridden?).to be true
      end

      it "does not override lid mode when an unrelated save resubmits a nil value" do
        project = create(:project, account: account, github_token: github_token, lid_mode: nil)

        patch project_path(project), params: { project: { lid_mode: "" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.lid_mode).to be_nil
        expect(project.lid_mode_overridden?).to be false
      end

      it "overrides lid mode when the user explicitly turns it off" do
        project = create(:project, account: account, github_token: github_token,
          lid_mode: "full", lid_mode_overridden: false)

        patch project_path(project), params: { project: { lid_mode: "" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.lid_mode).to be_nil
        expect(project.lid_mode_overridden?).to be true
      end

      it "does not let background detection overwrite a manually forced lid mode" do
        project = create(:project, account: account, github_token: github_token, lid_mode: nil)
        patch project_path(project), params: { project: { lid_mode: "scoped" } }
        project.reload

        Projects::DetectLidMode.call(project:, repo_path: Rails.root)

        expect(project.reload.lid_mode).to eq("scoped")
      end

      it "re-detects lid mode from the repository when requested" do
        project = create(:project, account: account, github_token: github_token, lid_mode: "scoped")
        detection_result = {
          mode: "full",
          version: "1.3.0",
          sources: [ "AGENTS.md ## LID block" ],
          warnings: []
        }

        allow(Projects::DetectLidMode).to receive(:from_project_repository).with(project:, force: true) do
          project.reload.update!(
            lid_mode: detection_result[:mode],
            lid_detection: detection_result.stringify_keys,
            lid_mode_overridden: false
          )
          detection_result
        end

        patch project_path(project), params: { project: { lid_mode: "scoped", redetect_lid_mode: "1" } }

        expect_lid_redetection(project, detection_result)
        expect(project.lid_mode_overridden?).to be false
      end

      it "allows updating github_token to another valid token" do
        project = create(:project, account: account, github_token: github_token)
        new_token = create(:github_token, account: account, name: "New Token")
        patch project_path(project), params: { project: { github_token_id: new_token.id } }
        expect(project.reload.github_token).to eq(new_token)
      end

      # @spec POSTGRESQL-PERSISTENCE-006
      it "switches a project from PAT auth to app auth when an installation covers the repository" do
        installation = create(:github_installation, account: account, accessible_repositories: [ { "full_name" => "octocat/hello", "id" => 123 } ])
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")

        patch project_path(project), params: { project: { github_auth_source: "app" } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.github_installation).to eq(installation)
        expect(project.github_token).to be_nil
      end

      it "ignores stale PAT params when switching a project from PAT auth to app auth" do
        installation = create(:github_installation, account: account, accessible_repositories: [ { "full_name" => "octocat/hello", "id" => 123 } ])
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")

        patch project_path(project), params: { project: { github_auth_source: "app", github_token_id: github_token.id } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.github_installation).to eq(installation)
        expect(project.github_token).to be_nil
      end

      it "re-renders the form when switching to app auth before installation exists" do
        project = create(:project, account: account, github_token: github_token, owner: "octocat", repo: "hello")

        patch project_path(project), params: { project: { github_auth_source: "app" } }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("must be installed for octocat/hello")
        expect(response.body).to include("Install the Paid Agents App for this repository")
        expect(project.reload.github_token).to eq(github_token)
      end

      it "switches a project from app auth back to PAT auth" do
        project = create(:project, :with_github_installation, account: account)
        new_token = create(:github_token, account: account, name: "Fallback Token")

        patch project_path(project), params: { project: { github_auth_source: "pat", github_token_id: new_token.id } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.github_token).to eq(new_token)
        expect(project.github_installation).to be_nil
      end

      it "ignores stale app params when switching a project from app auth back to PAT auth" do
        installation = create(:github_installation, account: account)
        project = create(:project, :with_github_installation, account: account, github_installation: installation)
        new_token = create(:github_token, account: account, name: "Fallback Token")

        patch project_path(project), params: { project: { github_auth_source: "pat", github_token_id: new_token.id, github_installation_id: installation.id } }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.github_token).to eq(new_token)
        expect(project.github_installation).to be_nil
      end

      it "does not allow updating to a revoked token" do
        project = create(:project, account: account, github_token: github_token)
        revoked_token = create(:github_token, :revoked, account: account, name: "Revoked Token")
        patch project_path(project), params: { project: { github_token_id: revoked_token.id } }
        expect(response).to have_http_status(:unprocessable_content)
        expect(project.reload.github_token).to eq(github_token)
      end

      context "with invalid parameters" do
        it "re-renders the form with errors" do
          project = create(:project, account: account, github_token: github_token)
          patch project_path(project), params: { project: { poll_interval_seconds: 30 } }
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include("greater than or equal to 60")
        end
      end

      context "with review_settings params" do
        let(:project) { create(:project, account: account, github_token: github_token) }

        let(:valid_review_params) do
          { enabled: "1", wait_for_reviews: "1",
            methods: { copilot: { enabled: "1",
                                  termination: { max_review_rounds: "2", stop_when_no_comments: "1",
                                                 quality_threshold: "", timeout_minutes: "" } } } }
        end

        # @spec STAGED-CI-006
        it "accepts explicit staged CI settings through the project settings endpoint" do
          policy = { "ready_checks" => [ "Ready CI" ], "deferred_checks" => [ "fuzz" ] }
          patch project_path(project), params: { project: { review_settings: valid_review_params.merge(ci_stages: policy) } }
          expect(response).to redirect_to(project)
          expect(project.reload.review_settings["ci_stages"]).to eq(policy)
        end

        # @spec STAGED-CI-006
        it "preserves staged CI policy when editing ordinary review settings" do
          policy = { "ready_checks" => [ "Ready CI" ], "deferred_checks" => [ "fuzz" ] }
          project.update!(review_settings: { "ci_stages" => policy })
          patch project_path(project), params: { project: { review_settings: valid_review_params } }
          expect(response).to redirect_to(project)
          expect(project.reload.review_settings["ci_stages"]).to eq(policy)
        end

        it "persists review_settings with correct JSON types" do
          patch project_path(project), params: { project: { review_settings: valid_review_params } }

          expect(response).to redirect_to(project_path(project))
          rs = project.reload.review_settings
          expect(rs).to include("enabled" => true, "wait_for_reviews" => true)
          term = rs.dig("methods", "copilot", "termination")
          expect(term).to include("max_review_rounds" => 2, "stop_when_no_comments" => true)
          expect(term.values_at("quality_threshold", "timeout_minutes")).to eq([ nil, nil ])
        end

        it "re-renders form when enabled method has invalid max_review_rounds" do
          invalid_params = { enabled: "0",
                             methods: { copilot: { enabled: "1",
                                                   termination: { max_review_rounds: "0", stop_when_no_comments: "0",
                                                                  quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: invalid_params } }

          expect(response).to have_http_status(:unprocessable_content)
          expect(project.reload.review_settings).to eq({})
        end

        it "persists max_review_goal_retries for paid_agent and casts correctly" do
          allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
          params_with_retries = { enabled: "1", wait_for_reviews: "0",
                                  methods: { paid_agent: { enabled: "1",
                                                           termination: { max_review_rounds: "5", max_review_goal_retries: "3",
                                                                          stop_when_no_comments: "1",
                                                                          quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params_with_retries } }

          expect(response).to redirect_to(project_path(project))
          term = project.reload.review_settings.dig("methods", "paid_agent", "termination")
          expect(term).to include("max_review_goal_retries" => 3, "max_review_rounds" => 5)
        end

        it "rejects max_review_goal_retries exceeding max_review_rounds" do
          allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
          params_with_retries = { enabled: "1", wait_for_reviews: "0",
                                  methods: { paid_agent: { enabled: "1",
                                                           termination: { max_review_rounds: "3", max_review_goal_retries: "5",
                                                                          stop_when_no_comments: "1",
                                                                          quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params_with_retries } }

          expect(response).to have_http_status(:unprocessable_entity)
          expect(project.reload.review_settings.dig("methods", "paid_agent", "termination", "max_review_goal_retries")).to be_nil
        end

        it "persists manual reviewer_login and casts blank to nil" do
          params_with_reviewer = { enabled: "1", wait_for_reviews: "0",
                                   methods: { manual: { enabled: "1", reviewer_login: "alice",
                                                        termination: { max_review_rounds: "3", stop_when_no_comments: "1",
                                                                       quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params_with_reviewer } }

          expect(response).to redirect_to(project_path(project))
          manual = project.reload.review_settings.dig("methods", "manual")
          expect(manual).to include("enabled" => true, "reviewer_login" => "alice")

          params_blank_reviewer = { enabled: "0", wait_for_reviews: "0",
                                    methods: { manual: { enabled: "0", reviewer_login: "" } } }
          patch project_path(project), params: { project: { review_settings: params_blank_reviewer } }

          expect(response).to redirect_to(project_path(project))
          manual = project.reload.review_settings.dig("methods", "manual")
          expect(manual["reviewer_login"]).to be_nil
        end

        it "persists address_all_bot_reviews as a boolean" do
          params = { enabled: "1", wait_for_reviews: "1", address_all_bot_reviews: "1",
                     methods: { copilot: { enabled: "1",
                                           termination: { max_review_rounds: "2", stop_when_no_comments: "1",
                                                          quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params } }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload.review_settings).to include("address_all_bot_reviews" => true)
        end

        # @spec MAIN-CI-007
        it "allows an owner to enable main CI recovery with required workflow paths" do
          params = {
            enabled: "0",
            main_ci_recovery: {
              enabled: "1",
              required_workflows_text: ".github/workflows/ci.yml\n.github/workflows/security.yaml",
              executor_revision: "e" * 40
            }
          }

          patch project_path(project), params: { project: { review_settings: params } }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload.review_settings.fetch("main_ci_recovery")).to eq(
            "enabled" => true,
            "required_workflows" => [ ".github/workflows/ci.yml", ".github/workflows/security.yaml" ],
            "executor_revision" => "e" * 40
          )
        end

        # @spec MAIN-CI-007
        it "rejects an enabled main CI recovery policy without required workflow paths" do
          params = {
            enabled: "0",
            main_ci_recovery: { enabled: "1", required_workflows_text: "", executor_revision: "e" * 40 }
          }

          patch project_path(project), params: { project: { review_settings: params } }

          expect(response).to have_http_status(:unprocessable_content)
          expect(project.reload.review_settings).to eq({})
          expect(response.body).to include("has invalid main CI recovery policy")
        end

        # @spec MAIN-CI-007
        it "preserves main CI recovery when other review settings are updated" do
          recovery = {
            "enabled" => true,
            "required_workflows" => [ ".github/workflows/ci.yml" ],
            "executor_revision" => "e" * 40
          }
          project.update!(review_settings: { "main_ci_recovery" => recovery })

          patch project_path(project), params: { project: { review_settings: { enabled: "0" } } }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload.review_settings.fetch("main_ci_recovery")).to eq(recovery)
        end
      end

      describe "review_depth persistence" do # @spec REVIEW-DEPTH-003, REVIEW-DEPTH-004
        let(:project) { create(:project, account: account, github_token: github_token) }

        before do
          allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
        end

        it "persists the paid_agent review_depth preset" do
          params = { enabled: "1", wait_for_reviews: "1",
                     methods: { paid_agent: { enabled: "1", review_depth: "thorough",
                                               termination: { max_review_rounds: "3", stop_when_no_comments: "1",
                                                              quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params } }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload.review_settings.dig("methods", "paid_agent", "review_depth")).to eq("thorough")
        end

        it "normalizes a blank paid_agent review_depth submission to nil" do
          params = { enabled: "1", wait_for_reviews: "1",
                     methods: { paid_agent: { enabled: "1", review_depth: "",
                                               termination: { max_review_rounds: "3", stop_when_no_comments: "1",
                                                              quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params } }

          expect(response).to redirect_to(project_path(project))
          expect(project.reload.review_settings.dig("methods", "paid_agent")).not_to have_key("review_depth")
        end

        it "re-renders form when an unknown review_depth preset is submitted" do
          params = { enabled: "1", wait_for_reviews: "1",
                     methods: { paid_agent: { enabled: "1", review_depth: "extremely-thorough",
                                               termination: { max_review_rounds: "3", stop_when_no_comments: "1",
                                                              quality_threshold: "", timeout_minutes: "" } } } }
          patch project_path(project), params: { project: { review_settings: params } }

          expect(response).to have_http_status(:unprocessable_content)
          expect(project.reload.review_settings).to eq({})
        end
      end
    end
  end

  describe "POST /projects/:id/enable_dependabot_alerts" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        allow(ProjectWorkflowManager).to receive(:start_polling)
        project = create(:project, account: account, github_token: github_token)
        post enable_dependabot_alerts_project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before do
        sign_in user
        allow(ProjectWorkflowManager).to receive(:start_polling)
      end

      it "does not allow users from another account to enable alerts" do
        project = create(:project, account: account, github_token: github_token)
        other_user = create(:user)
        sign_out user
        sign_in other_user

        post enable_dependabot_alerts_project_path(project)

        expect(response).to have_http_status(:not_found)
      end

      # @spec DEPENDABOT-COVERAGE-002
      it "enables alerts, records the actor and repository, and resolves the ingestion warning" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "dependabot" ])
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name).and_return(false, true)
        allow(client).to receive(:enable_dependabot_alerts).with(project.full_name).and_return(true)
        allow(client).to receive(:dependabot_alerts).with(project.full_name).and_return([])
        publish_dependabot_ingestion_notification(project, reason: "disabled_repository_configuration")

        post enable_dependabot_alerts_project_path(project)

        expect(response).to redirect_to(edit_project_path(project))
        expect(flash[:notice]).to include("alert discovery was verified")
        event = account.account_activity_events.where(action: "project.dependabot_alerts_enabled", subject: project).last
        expect(event).to be_present
        expect(event.actor).to eq(user)
        expect(event.metadata["repository"]).to eq(project.full_name)
        expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_nil
      end

      # @spec DEPENDABOT-COVERAGE-002
      it "retains the warning and shows the GitHub settings route when enablement is denied" do
        project = create(:project, account: account, github_token: github_token,
          security_alert_types: [ "dependabot" ])
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name).and_return(false)
        allow(client).to receive(:enable_dependabot_alerts).with(project.full_name)
          .and_raise(GithubClient::ApiError.new("Resource not accessible by integration", status: 403))
        publish_dependabot_ingestion_notification(project, reason: "disabled_repository_configuration")

        post enable_dependabot_alerts_project_path(project)

        expect(response).to redirect_to(edit_project_path(project))
        expect(flash[:alert]).to include(project.github_security_settings_url)
        expect(account.account_activity_events.where(action: "project.dependabot_alerts_enablement_failed", subject: project)).to be_present
        expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_present
      end
    end
  end

  describe "POST /projects/:id/toggle_auto_pick" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_auto_pick_project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      before { sign_in user }

      it "enables auto_pick when currently disabled" do
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: false)
        post toggle_auto_pick_project_path(project)
        expect(project.reload.auto_pick_enabled).to be true
      end

      it "disables auto_pick when currently enabled" do
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: true)
        post toggle_auto_pick_project_path(project)
        expect(project.reload.auto_pick_enabled).to be false
      end

      it "redirects to the project for HTML requests" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_auto_pick_project_path(project)
        expect(response).to redirect_to(project_path(project))
      end

      it "responds with turbo_stream when requested" do
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: false)
        post toggle_auto_pick_project_path(project), headers: { "Accept" => "text/vnd.turbo-stream.html" }
        expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        expect(response.body).to include("turbo-stream")
        expect(response.body).to include("auto_pick_toggle_project_#{project.id}")
      end

      it "responds with index partial for turbo_stream index context" do
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: false)

        post toggle_auto_pick_project_path(project),
          params: { context: "index" },
          headers: { "Accept" => "text/vnd.turbo-stream.html" }

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        expect(response.body).to include("auto_pick_toggle_project_#{project.id}")
        expect(response.body).to include("Auto-Pick")
        expect(response.body).not_to include("Auto-Pick Issues")
      end

      it "bulk seeds eligible issues when enabling auto_pick" do
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: false)
        allow(Issues::BulkEnqueueEligible).to receive(:call)

        post toggle_auto_pick_project_path(project)

        expect(Issues::BulkEnqueueEligible).to have_received(:call).with(project: project, skip_project_gate: true)
      end

      it "does not bulk seed when disabling auto_pick" do
        project = create(:project, account: account, github_token: github_token, auto_pick_enabled: true)
        allow(Issues::BulkEnqueueEligible).to receive(:call)

        post toggle_auto_pick_project_path(project)

        expect(Issues::BulkEnqueueEligible).not_to have_received(:call)
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "redirects with authorization error" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_auto_pick_project_path(project)
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /projects/:id/toggle_pause" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_pause_project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      before { sign_in user }

      it "pauses the project when currently unpaused" do
        project = create(:project, account: account, github_token: github_token, paused: false)
        post toggle_pause_project_path(project)
        expect(project.reload.paused?).to be true
      end

      it "unpauses the project when currently paused" do
        project = create(:project, account: account, github_token: github_token, paused: true)
        post toggle_pause_project_path(project)
        expect(project.reload.paused?).to be false
      end

      it "redirects to the project for HTML requests" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_pause_project_path(project)
        expect(response).to redirect_to(project_path(project))
      end

      it "responds with turbo_stream when requested" do
        project = create(:project, account: account, github_token: github_token, paused: false)
        post toggle_pause_project_path(project), headers: { "Accept" => "text/vnd.turbo-stream.html" }
        expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        expect(response.body).to include("turbo-stream")
        expect(response.body).to include("pause_toggle_project_#{project.id}")
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "redirects with authorization error" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_pause_project_path(project)
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /projects/:project_id/issues/:id/toggle_pause" do
    let(:project) { create(:project, account: account, github_token: github_token) }

    def stub_github_client
      github_client = instance_double(GithubClient)
      allow(GithubClient).to receive(:new).and_return(github_client)
      allow(github_client).to receive(:add_labels_to_issue)
      allow(github_client).to receive(:remove_label_from_issue)
      github_client
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        issue = create(:issue, project: project)
        post toggle_pause_project_issue_path(project, issue)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      before { sign_in user }

      it "pauses the issue when currently unpaused" do
        stub_github_client
        issue = create(:issue, project: project, paused: false)

        post toggle_pause_project_issue_path(project, issue)

        expect(issue.reload.paused).to be true
      end

      it "pushes the paid-paused label to GitHub (App -> GitHub direction)" do
        github_client = stub_github_client
        issue = create(:issue, project: project, github_number: 42, paused: false)

        post toggle_pause_project_issue_path(project, issue)

        expect(github_client).to have_received(:add_labels_to_issue).with(
          project.full_name, 42, [ Issue::PAUSED_LABEL ]
        )
      end

      it "removes the paid-paused label when unpausing" do
        github_client = stub_github_client
        issue = create(:issue, project: project, github_number: 43, paused: true)

        post toggle_pause_project_issue_path(project, issue)

        expect(github_client).to have_received(:remove_label_from_issue).with(
          project.full_name, 43, Issue::PAUSED_LABEL
        )
        expect(issue.reload.paused).to be false
      end

      it "stamps the sync epoch when pausing from the UI" do
        stub_github_client
        issue = create(:issue, project: project, paused: false)

        freeze_time do
          post toggle_pause_project_issue_path(project, issue)
          expect(issue.reload.paused_at).to eq(Time.current)
        end
      end

      it "works for pull requests as well as issues" do
        stub_github_client
        pr = create(:issue, :pull_request, project: project, paused: false)

        post toggle_pause_project_issue_path(project, pr)

        expect(pr.reload.paused).to be true
      end

      it "does not 500 when pausing a synthetic code-scanning issue (no GitHub backing)" do
        github_client = stub_github_client
        issue = create(:issue, project: project,
          source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
          github_number: 200_000_010,
          paused: false)

        post toggle_pause_project_issue_path(project, issue)

        expect(response).to redirect_to(project_path(project, anchor: "issue_#{issue.id}"))
        expect(issue.reload.paused).to be true
        expect(github_client).not_to have_received(:add_labels_to_issue)
      end

      it "redirects to the project for HTML requests" do
        stub_github_client
        issue = create(:issue, project: project)

        post toggle_pause_project_issue_path(project, issue)

        expect(response).to redirect_to(project_path(project, anchor: "issue_#{issue.id}"))
      end

      it "responds with turbo_stream when requested" do
        stub_github_client
        issue = create(:issue, project: project, paused: false)

        post toggle_pause_project_issue_path(project, issue),
          headers: { "Accept" => "text/vnd.turbo-stream.html" }

        expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        expect(response.body).to include("turbo-stream")
        expect(response.body).to include("pause_toggle_issue_#{issue.id}")
        expect(response.body).to include("Resume")
      end

      it "does not toggle issues belonging to other projects" do
        stub_github_client
        other_project = create(:project, account: account, github_token: github_token)
        issue = create(:issue, project: other_project, paused: false)

        post toggle_pause_project_issue_path(project, issue)

        expect(response).to have_http_status(:not_found)
        expect(issue.reload.paused).to be false
      end

      context "when the project has pr_target=upstream" do # @spec UPSTREAM-ISSUE-004
        let(:project) do
        create(:project, :upstream_pr_target,
          account: account,
          github_token: github_token,
          owner: "fork-owner",
          repo: "my-fork",
          upstream_full_name: "upstream/widgets")
        end

        it "flips the local paused flag without pushing a label to the fork or upstream repo" do
          github_client = stub_github_client
          issue = create(:issue, project: project, github_number: 42, paused: false)

          post toggle_pause_project_issue_path(project, issue)

          expect(issue.reload.paused).to be true
          expect(github_client).not_to have_received(:add_labels_to_issue)
          expect(github_client).not_to have_received(:add_labels_to_issue)
            .with("fork-owner/my-fork", 42, anything)
          expect(github_client).not_to have_received(:add_labels_to_issue)
            .with("upstream/widgets", 42, anything)
        end

        it "does not push a label remove when unpausing an upstream-synced issue" do
          github_client = stub_github_client
          issue = create(:issue, project: project, github_number: 42, paused: true)

          post toggle_pause_project_issue_path(project, issue)

          expect(issue.reload.paused).to be false
          expect(github_client).not_to have_received(:remove_label_from_issue)
        end
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "redirects with authorization error" do
        stub_github_client
        issue = create(:issue, project: project)

        post toggle_pause_project_issue_path(project, issue)

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /projects/:id/quality_resume" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token, quality_paused_at: Time.current)

        post quality_resume_project_path(project)

        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      before { sign_in user }

      it "resumes a quality-paused project and records an audit event" do
        project = create(:project, account: account, github_token: github_token,
          quality_paused_at: 1.hour.ago,
          quality_pause_metadata: { "threshold" => 0.5 })

        post quality_resume_project_path(project)

        expect(response).to redirect_to(edit_project_path(project))
        expect(flash[:notice]).to eq("Quality pause was resumed.")
        expect(project.reload.quality_paused?).to be false

        event = project.quality_pause_events.resumes.last
        expect(event.metadata).to include(
          "resumed_by_user_id" => user.id,
          "resumed_by_user_email" => user.email
        )
      end

      it "returns resume state as JSON" do
        project = create(:project, account: account, github_token: github_token, quality_paused_at: Time.current)

        post quality_resume_project_path(project, format: :json)

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq("resumed" => true, "quality_paused" => false)
      end

      it "does not create an audit event when the project is not paused" do
        project = create(:project, account: account, github_token: github_token)

        expect {
          post quality_resume_project_path(project)
        }.not_to change(QualityPauseEvent, :count)

        expect(response).to redirect_to(edit_project_path(project))
        expect(flash[:notice]).to eq("Project is not quality-paused.")
      end

      it "does not resume projects from other accounts" do
        other_account = create(:account)
        other_project = create(:project, account: other_account, quality_paused_at: Time.current)

        expect {
          post quality_resume_project_path(other_project)
        }.not_to change(QualityPauseEvent, :count)

        expect(response).to have_http_status(:not_found)
        expect(other_project.reload.quality_paused?).to be true
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "redirects with authorization error" do
        project = create(:project, account: account, github_token: github_token, quality_paused_at: Time.current)

        post quality_resume_project_path(project)

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
        expect(project.reload.quality_paused?).to be true
      end
    end
  end

  describe "POST /projects/:id/toggle_auto_merge" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_auto_merge_project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      before { sign_in user }

      it "cycles to dependabot_only when currently off" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "off")
        post toggle_auto_merge_project_path(project)
        expect(project.reload.auto_merge_mode).to eq("dependabot_only")
      end

      it "cycles to all when currently dependabot_only" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "dependabot_only")
        post toggle_auto_merge_project_path(project)
        expect(project.reload.auto_merge_mode).to eq("all")
      end

      it "cycles to off when currently all" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "all")
        post toggle_auto_merge_project_path(project)
        expect(project.reload.auto_merge_mode).to eq("off")
      end

      it "redirects to the project for HTML requests" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_auto_merge_project_path(project)
        expect(response).to redirect_to(project_path(project))
      end

      it "responds with turbo_stream when requested" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "off")
        post toggle_auto_merge_project_path(project), headers: { "Accept" => "text/vnd.turbo-stream.html" }
        expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        expect(response.body).to include("turbo-stream")
        expect(response.body).to include("auto_merge_toggle_project_#{project.id}")
      end

      it "responds with index partial for turbo_stream index context" do
        project = create(:project, account: account, github_token: github_token, auto_merge_mode: "off")

        post toggle_auto_merge_project_path(project),
          params: { context: "index" },
          headers: { "Accept" => "text/vnd.turbo-stream.html" }

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        expect(response.body).to include("auto_merge_toggle_project_#{project.id}")
        expect(response.body).to include("Auto-Merge")
      end
    end

    # @spec UPSTREAM-GATE-004
    context "when the project targets PRs at the upstream repository" do
      before { sign_in user }

      it "redirects with an alert and leaves auto_merge_mode off" do
        project = create(:project, :upstream_pr_target, account: account, github_token: github_token)

        post toggle_auto_merge_project_path(project)

        expect(response).to redirect_to(project_path(project))
        expect(flash[:alert]).to include("Auto-merge is not available")
        expect(project.reload.auto_merge_mode).to eq("off")
      end

      it "does not cycle auto_merge_mode even when the request asks for turbo_stream" do
        project = create(:project, :upstream_pr_target, account: account, github_token: github_token)

        post toggle_auto_merge_project_path(project),
          headers: { "Accept" => "text/vnd.turbo-stream.html" }

        expect(response).to redirect_to(project_path(project))
        expect(project.reload.auto_merge_mode).to eq("off")
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "redirects with authorization error" do
        project = create(:project, account: account, github_token: github_token)
        post toggle_auto_merge_project_path(project)
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /projects/:id/cleanup_paid_labels" do
    context "when authenticated" do
      before { sign_in user }

      it "renders each affected item and its Paid labels before cleanup" do # @spec LABEL-INTEGRATION-006
        project = create(:project, account: account, github_token: github_token, label_integration_mode: "ignored")
        issue = create(:issue, project:, labels: [ Issue::PAUSED_LABEL, "bug" ])
        pull_request = create(:issue, :pull_request, project:, labels: [ Issue::ESCALATED_LABEL, "enhancement" ])

        post cleanup_paid_labels_project_path(project)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Preview Paid label cleanup")
        expect(response.body).to include("Open item ##{issue.github_number}")
        expect(response.body).to include(Issue::PAUSED_LABEL)
        expect(response.body).to include("Open item ##{pull_request.github_number}")
        expect(response.body).to include(Issue::ESCALATED_LABEL)
        expect(response.body).to include("Remove Paid labels from these open items")
      end

      it "redirects with a missing-credential alert when the project has no usable GitHub credential" do # @spec LABEL-INTEGRATION-006
        project = create(:project, account: account, github_token: github_token, label_integration_mode: "ignored")
        allow(Projects::CleanupPaidLabels).to receive(:execute).and_raise(
          GithubClient::Error, "Project has no usable GitHub credential — re-link the token or GitHub App installation before cleaning up Paid labels."
        )

        post cleanup_paid_labels_project_path(project, execute: true)

        expect(response).to redirect_to(edit_project_path(project, anchor: "labels"))
        expect(flash[:alert]).to include("Could not clean up Paid labels")
        expect(flash[:alert]).to include("no usable GitHub credential")
      end
    end
  end

  describe "POST /projects/:id/cleanup_stale_runs" do
    context "when authenticated" do
      before { sign_in user }

      it "cleans up stale running runs and redirects back to the project" do
        project = create(:project, account: account, github_token: github_token)
        stale_run = create(:agent_run, :running, project: project, started_at: AgentRun.stale_running_cutoff - 1.minute)

        post cleanup_stale_runs_project_path(project)

        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to eq("Cleaned up 1 stale agent run(s).")
        expect(stale_run.reload.status).to eq("timeout")
      end

      it "unclaims stale claimed runs" do
        project = create(:project, account: account, github_token: github_token)
        stale_run = create(:agent_run, status: "queued", temporal_workflow_id: "test-wf", project: project)
        stale_run.update_column(:updated_at, AgentRun.stale_claimed_cutoff - 1.minute)

        handle = instance_double(Temporalio::Client::WorkflowHandle)
        temporal_client = instance_double(Temporalio::Client)
        allow(Paid).to receive(:temporal_client).and_return(temporal_client)
        allow(temporal_client).to receive(:workflow_handle).with("test-wf").and_return(handle)
        allow(handle).to receive(:cancel)

        post cleanup_stale_runs_project_path(project)

        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to eq("Cleaned up 1 stale agent run(s).")
        expect(stale_run.reload.temporal_workflow_id).to be_nil
        expect(stale_run.stale_requeue_count).to eq(1)
      end

      it "shows a no-op notice when no stale runs need cleanup" do
        project = create(:project, account: account, github_token: github_token)

        post cleanup_stale_runs_project_path(project)

        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to eq("No stale agent runs needed cleanup.")
      end

      it "forbids viewers" do
        viewer = create(:user, :viewer, account: account)
        project = create(:project, account: account, github_token: github_token)

        sign_out user
        sign_in viewer

        post cleanup_stale_runs_project_path(project)

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to eq("You are not authorized to perform this action.")
      end
    end
  end

  describe "POST /projects/:id/detect_services" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        post detect_services_project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      let(:project) { create(:project, account: account, github_token: github_token) }
      let(:detect_result) do
        Projects::DetectServices::Result.new(detected: [], matched: [], unmatched: [])
      end

      before do
        sign_in user
        allow(Projects::DetectServices).to receive(:call).and_return(detect_result)
      end

      it "redirects to the edit page" do
        post detect_services_project_path(project)
        expect(response).to redirect_to(edit_project_path(project))
      end

      it "shows a notice when no services are detected" do
        post detect_services_project_path(project)
        expect(flash[:notice]).to include("No service dependencies detected")
      end

      context "when services are detected and matched" do
        let(:postgres_container) do
          ServiceContainer.find_by(name: "postgres", account: account) ||
            create(:service_container, account: account, name: "postgres")
        end
        let(:detect_result) do
          Projects::DetectServices::Result.new(
            detected: [ { service: "postgres", source: "Gemfile", dependency: "pg" } ],
            matched: [ postgres_container ],
            unmatched: []
          )
        end

        it "creates project service container associations" do
          expect {
            post detect_services_project_path(project)
          }.to change(ProjectServiceContainer, :count).by(1)
        end

        it "shows a notice with added services" do
          post detect_services_project_path(project)
          expect(flash[:notice]).to include("postgres")
        end

        it "does not duplicate existing associations" do
          create(:project_service_container, project: project, service_container: postgres_container)
          expect {
            post detect_services_project_path(project)
          }.not_to change(ProjectServiceContainer, :count)
        end
      end

      context "when services are detected but unmatched" do
        let(:detect_result) do
          Projects::DetectServices::Result.new(
            detected: [ { service: "elasticsearch", source: "Gemfile", dependency: "searchkick" } ],
            matched: [],
            unmatched: [ { service: "elasticsearch", source: "Gemfile", dependency: "searchkick" } ]
          )
        end

        it "shows a notice about unmatched services" do
          post detect_services_project_path(project)
          expect(flash[:notice]).to include("elasticsearch")
          expect(flash[:notice]).to include("no matching service container")
        end
      end

      context "when GitHub API returns an error" do
        before do
          allow(Projects::DetectServices).to receive(:call)
            .and_raise(GithubClient::ApiError.new("API rate limit exceeded"))
        end

        it "redirects with an alert" do
          post detect_services_project_path(project)
          expect(response).to redirect_to(edit_project_path(project))
          expect(flash[:alert]).to include("Could not detect services")
        end
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "redirects with authorization error" do
        project = create(:project, account: account, github_token: github_token)
        post detect_services_project_path(project)
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /projects/:id/detect_screenshot_settings" do
    let(:project) { create(:project, account: account, github_token: github_token) }

    before { sign_in user }

    it "stores detected screenshot suggestions and redirects to the screenshots section" do
      result = Projects::Screenshots::DetectFramework::Result.new(
        framework: "Rails",
        confidence: "high",
        driver: "cuprite",
        service_dependencies: [ "postgres" ],
        setup_commands: [ "bin/setup --skip-server" ],
        suggested_config: { "driver" => "cuprite" },
        suggested_yaml: "driver: cuprite\n",
        detected_at: Time.current.iso8601
      )
      allow(Projects::Screenshots::DetectFramework).to receive(:call).and_return(result)

      post detect_screenshot_settings_project_path(project)

      expect(response).to redirect_to(edit_project_path(project, anchor: "screenshots"))
      expect(project.reload.screenshot_settings).to include(
        "driver" => "cuprite",
        "service_dependencies" => [ "postgres" ],
        "setup_commands" => [ "bin/setup --skip-server" ]
      )
      expect(project.reload.screenshot_settings.dig("detection", "framework")).to eq("Rails")
    end
  end

  describe "POST /projects/:id/commit_screenshot_config" do
    let(:pull_request_url) { "https://github.com/acme/widgets/pull/42" }
    let(:submitted_screenshot_settings) do
      {
        enabled: "1",
        driver: "cuprite",
        config_path: ".paid/custom-screenshots.yml",
        auto_capture: "0",
        service_dependencies: [ "postgres", "redis" ],
        setup_commands_text: "bin/setup --skip-server\nbin/rails db:prepare\n"
      }
    end
    let(:generated_yaml) do
      <<~YAML
        ---
        driver: cuprite
        auto_capture: false
        services:
        - postgres
        - redis
        setup:
        - bin/setup --skip-server
        - bin/rails db:prepare
      YAML
    end
    let(:project) do
      create(:project, account: account, github_token: github_token, screenshot_settings: {
        "config_path" => ".paid/screenshots.yml",
        "auto_capture" => true,
        "detection" => { "suggested_yaml" => "driver: playwright\n" }
      })
    end
    let(:repo_config_result) do
      Projects::Screenshots::RepoConfig::Result.new(config: {}, content: nil, error: nil)
    end
    let(:commit_result) do
      Projects::Screenshots::CommitConfig::Result.new(pull_request_url: pull_request_url)
    end

    before { sign_in user }

    def stub_commit_config(commit_result, captured_args = nil)
      allow(Projects::Screenshots::CommitConfig).to receive(:call) do |**kwargs|
        captured_args&.replace(kwargs)
        commit_result
      end
    end

    def expect_committed_screenshot_settings(project, generated_yaml)
      expect(project.reload.screenshot_settings).to include(
        "config_path" => ".paid/custom-screenshots.yml",
        "driver" => "cuprite",
        "auto_capture" => false,
        "service_dependencies" => %w[postgres redis],
        "setup_commands" => [ "bin/setup --skip-server", "bin/rails db:prepare" ]
      )
      expect(project.screenshot_settings.dig("detection", "suggested_yaml")).to eq(generated_yaml)
    end

    it "stores the created pull request url" do
      stub_commit_config(commit_result)
      allow(Projects::Screenshots::RepoConfig).to receive(:call).and_return(repo_config_result)

      post commit_screenshot_config_project_path(project)

      expect(response).to redirect_to(edit_project_path(project, anchor: "screenshots"))
      expect(project.reload.screenshot_settings.dig("detection", "commit_pull_request_url"))
        .to eq(pull_request_url)
    end

    it "commits config generated from current submitted settings" do
      allow(Projects::Screenshots::RepoConfig).to receive(:call).and_return(repo_config_result)

      captured_args = {}
      stub_commit_config(commit_result, captured_args)

      post commit_screenshot_config_project_path(project), params: {
        project: { screenshot_settings: submitted_screenshot_settings }
      }

      expect(response).to redirect_to(edit_project_path(project, anchor: "screenshots"))
      expect(captured_args).to include(
        config_path: ".paid/custom-screenshots.yml",
        content: generated_yaml
      )
      expect_committed_screenshot_settings(project, captured_args[:content])
    end
  end

  describe "POST /projects/:project_id/screenshot_config/detect" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)

        post detect_project_screenshot_config_path(project)

        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as owner" do
      let(:project) { create(:project, account: account, github_token: github_token) }
      let(:result) do
        Projects::Screenshots::DetectFramework::Result.new(
          framework: "Rails",
          confidence: "high",
          driver: "cuprite",
          service_dependencies: [ "postgres" ],
          setup_commands: [ "bin/setup --skip-server", "bin/rails db:prepare" ],
          suggested_config: {
            "framework" => "Rails",
            "driver" => "cuprite",
            "auto_capture" => true,
            "services" => [ "postgres" ],
            "setup" => [ "bin/setup --skip-server", "bin/rails db:prepare" ]
          },
          suggested_yaml: <<~YAML,
            ---
            framework: Rails
            driver: cuprite
            auto_capture: true
            services:
            - postgres
            setup:
            - bin/setup --skip-server
            - bin/rails db:prepare
          YAML
          detected_at: Time.current.iso8601
        )
      end
      let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new }

      around do |example|
        original_cache = Rails.cache
        Rails.cache = memory_cache
        example.run
      ensure
        Rails.cache = original_cache
      end

      before do
        sign_in user
        allow(Projects::Screenshots::DetectFramework).to receive(:call).and_return(result)
      end

      it "redirects to the edit page and stores the suggested YAML in cache" do
        post detect_project_screenshot_config_path(project)

        expect(response).to redirect_to(edit_project_path(project))
        expect(flash[:notice]).to include("Suggested screenshot config generated for Rails.")
        expect(flash[:screenshot_config_suggestion_cache_key]).to be_present
        expect(Rails.cache.read(flash[:screenshot_config_suggestion_cache_key])).to include("driver: cuprite")
      end

      it "returns JSON when requested" do
        post detect_project_screenshot_config_path(project), headers: { "ACCEPT" => "application/json" }

        expect(response).to have_http_status(:ok)
        body = JSON.parse(response.body)
        expect(body["framework"]).to eq("Rails")
        expect(body["confidence"]).to eq("high")
        expect(body["suggested_yaml"]).to include("driver: cuprite")
        expect(body["suggested_yaml"]).to include("setup:")
        expect(body["suggested_yaml"]).to include("- bin/setup --skip-server")
        expect(body["service_dependencies"]).to eq([ "postgres" ])
      end

      context "when detection fails" do
        before do
          allow(Projects::Screenshots::DetectFramework).to receive(:call)
            .and_raise(GithubClient::ApiError.new("boom"))
        end

        it "redirects with an alert for HTML requests" do
          post detect_project_screenshot_config_path(project)

          expect(response).to redirect_to(edit_project_path(project))
          expect(flash[:alert]).to include("Could not detect screenshot config")
        end

        it "returns a JSON error for API requests" do
          post detect_project_screenshot_config_path(project), headers: { "ACCEPT" => "application/json" }

          expect(response).to have_http_status(:unprocessable_content)
          expect(JSON.parse(response.body)["error"]).to include("Could not detect screenshot config")
        end
      end
    end

    context "when authenticated as viewer" do
      let(:viewer_user) { create(:user, :viewer, account: account) }

      before { sign_in viewer_user }

      it "rejects the request" do
        project = create(:project, account: account, github_token: github_token)

        post detect_project_screenshot_config_path(project)

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "DELETE /projects/:id" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        project = create(:project, account: account, github_token: github_token)
        delete project_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      context "when user has permission" do
        # First user in account automatically gets owner role

        it "deletes the project when name confirmation matches" do
          project = create(:project, account: account, github_token: github_token)
          expect {
            delete project_path(project), params: { name_confirmation: project.name }
          }.to change(Project, :count).by(-1)
        end

        it "redirects with success message" do
          project = create(:project, account: account, github_token: github_token)
          delete project_path(project), params: { name_confirmation: project.name }
          expect(response).to redirect_to(projects_path)
          expect(flash[:notice]).to include("deleted")
        end

        it "also deletes associated agent runs" do
          project = create(:project, account: account, github_token: github_token)
          create_list(:agent_run, 3, project: project)
          expect {
            delete project_path(project), params: { name_confirmation: project.name }
          }.to change(AgentRun, :count).by(-3)
        end

        it "rejects deletion when name confirmation does not match" do
          project = create(:project, account: account, github_token: github_token)
          expect {
            delete project_path(project), params: { name_confirmation: "wrong-name" }
          }.not_to change(Project, :count)
          expect(response).to redirect_to(edit_project_path(project))
          expect(flash[:alert]).to include("does not match")
        end

        it "rejects deletion when name confirmation is missing" do
          project = create(:project, account: account, github_token: github_token)
          expect {
            delete project_path(project)
          }.not_to change(Project, :count)
          expect(response).to redirect_to(edit_project_path(project))
          expect(flash[:alert]).to include("does not match")
        end
      end

      context "when user does not have permission" do
        let(:non_owner_user) { create(:user, account: account) }

        before { sign_in non_owner_user }

        it "redirects with authorization error" do
          project = create(:project, account: account, github_token: github_token)
          delete project_path(project)
          expect(response).to redirect_to(root_path)
          expect(flash[:alert]).to include("not authorized")
        end
      end
    end
  end

  describe "POST /projects/:id/start_lid" do
    let(:account) { create(:account) }
    let(:user) { create(:user, :owner, account: account) }
    let(:project) { create(:project, account: account, github_token: github_token, created_by: user) }
    let!(:runner) { create(:runner, user: project.effective_owner, enabled_for_agent_runs: true) }

    before { sign_in user }

    # @spec LID-RUNS-002
    it "queues a lid_planning run and redirects" do
      expect {
        post start_lid_project_path(project)
      }.to change { project.agent_runs.where(goal: "lid_planning").count }.by(1)

      expect(response).to redirect_to(project_path(project))
      expect(flash[:notice]).to include("LID planning run queued")
      run = project.agent_runs.where(goal: "lid_planning").last
      expect(run.status).to eq("queued")
      expect(run.trigger_type).to eq("manual")
    end

    # @spec LID-RUNS-002
    it "passes the plan_doc_source into the queued run" do
      post start_lid_project_path(project), params: { plan_doc_source: "docs/rdrs/RDR-051.md" }

      run = project.agent_runs.where(goal: "lid_planning").last
      expect(run.plan_doc_source).to eq("docs/rdrs/RDR-051.md")
    end

    it "strips whitespace from plan_doc_source" do
      post start_lid_project_path(project), params: { plan_doc_source: "  docs/plan.md  " }

      expect(project.agent_runs.where(goal: "lid_planning").last.plan_doc_source).to eq("docs/plan.md")
    end

    it "allows queuing with no plan_doc_source" do
      post start_lid_project_path(project)

      expect(project.agent_runs.where(goal: "lid_planning").last.plan_doc_source).to be_nil
    end

    it "rejects a duplicate when a lid_planning run is already queued" do
      create(:agent_run, project: project, goal: "lid_planning", status: "queued",
             custom_prompt: nil, issue: nil, runner: runner)

      expect {
        post start_lid_project_path(project)
      }.not_to change { project.agent_runs.where(goal: "lid_planning").count }

      expect(response).to redirect_to(project_path(project))
      expect(flash[:alert]).to include("already queued or in progress")
    end

    it "rejects a duplicate when a lid_planning run is running" do
      create(:agent_run, project: project, goal: "lid_planning", status: "running",
             custom_prompt: nil, issue: nil, runner: runner)

      expect {
        post start_lid_project_path(project)
      }.not_to change { project.agent_runs.where(goal: "lid_planning").count }

      expect(flash[:alert]).to include("already queued or in progress")
    end

    it "allows queuing after a previous lid_planning run finished" do
      create(:agent_run, project: project, goal: "lid_planning", status: "completed",
             custom_prompt: nil, issue: nil, runner: runner)

      expect {
        post start_lid_project_path(project)
      }.to change { project.agent_runs.where(goal: "lid_planning").count }.by(1)
    end

    it "rejects when LID is already configured" do
      project.update!(lid_mode: "full")

      expect {
        post start_lid_project_path(project)
      }.not_to change { project.agent_runs.where(goal: "lid_planning").count }

      expect(response).to redirect_to(project_path(project))
      expect(flash[:alert]).to include("LID is already configured")
    end

    it "forbids viewers from starting LID planning" do
      viewer = create(:user, :viewer, account: account)
      sign_in viewer

      post start_lid_project_path(project)

      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq("You are not authorized to perform this action.")
    end
  end
end
