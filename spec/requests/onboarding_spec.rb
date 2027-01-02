# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe "Onboarding" do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }

  before do
    Onboarding::StartOnboarding.call(account: account)
  end

  describe "GET /onboarding" do
    context "when not authenticated" do
      it "redirects to sign in" do
        get onboarding_path
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "renders the onboarding wizard" do
        get onboarding_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Welcome to Paid")
        expect(response.body).to include("Setup Progress")
      end

      it "redirects to dashboard if onboarding is already complete" do
        account.update!(onboarding_completed_at: Time.current)
        get onboarding_path
        expect(response).to redirect_to(dashboard_path)
      end

      it "mentions auto-release in the GitHub token permission guidance" do
        %w[account_profile chat_api_key].each do |step|
          Onboarding::CompleteStep.call(account: account, step: step)
        end

        get onboarding_path

        expect(response.body).to include("Actions: Read-only")
        expect(response.body).to include("Dependabot auto-merge")
        expect(response.body).to include("auto-release")
      end

      # @spec ONBOARD-CHAT-001
      it "defaults the chat key provider to OpenRouter" do
        Onboarding::CompleteStep.call(account: account, step: "account_profile")

        get onboarding_path

        document = Nokogiri::HTML(response.body)
        selected_provider = document.at_css('select[name="chat_api_key[api_service_type]"] option[selected]')
        expect(selected_provider["value"]).to eq("openrouter")
      end

      # @spec ONBOARD-CHAT-003
      it "shows the API-key retry form after asynchronous validation rejects a key" do
        Onboarding::CompleteStep.call(account: account, step: "account_profile")

        get onboarding_path, params: { onboarding_retry: "invalid" }

        expect(response.body).to include("That API key was rejected. Please try another key.")
        expect(response.body).to include('name="chat_api_key[api_key]"')
      end
    end
  end

  describe "PATCH /onboarding" do
    before { sign_in user }

    context "with account_profile step" do
      it "updates the account name and advances" do
        patch onboarding_path, params: { step: "account_profile", account: { name: "New Name" } }
        expect(account.reload.name).to eq("New Name")
        expect(account.onboarding_steps.find_by(step: "account_profile").status).to eq("completed")
        expect(response).to redirect_to(onboarding_path)
      end
    end

    # @spec ONBOARD-CHAT-018
    context "with a GitHub App installation and no token" do
      let(:installation) { create(:github_installation, account: account, repositories_synced_at: nil) }
      let(:project_params) { { owner: "test-org", repo: "repo", github_installation_id: installation.id } }

      before do
        %w[account_profile chat_api_key].each do |step|
          Onboarding::CompleteStep.call(account: account, step: step)
        end
      end

      def stub_installation_access
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        allow(Github::InstallationRepositories).to receive(:fetch).and_return(installation.accessible_repositories)
        allow(Github::AppInstallation).to receive(:token_for).with(
          installation_id: installation.github_installation_id, repo_full_name: "test-org/repo"
        ).and_return("installation-token")
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:repository).with("test-org/repo").and_return(
          OpenStruct.new(id: 123, name: "repo", default_branch: "main", language: "Ruby")
        )
      end

      it "connects the first project through the App alone" do
        installation
        get onboarding_path
        expect(response.body).to include("Use GitHub App")
        patch onboarding_path, params: { step: "github_token", github_installation_id: installation.id }
        expect(response).to redirect_to(onboarding_path)
        follow_redirect!
        expect(response.body).to include("project[github_installation_id]", installation.display_name)
        expect(response.body).not_to include("project[github_token_id]")

        stub_installation_access
        patch onboarding_path, params: { step: "first_project", project: project_params }
        expect(response).to redirect_to(onboarding_path)
        expect(account.projects.sole.github_installation).to eq(installation)
        expect(account.github_tokens).to be_empty
        expect(account.onboarding_steps.find_by!(step: "first_project")).to be_completed
      end

      it "rejects a foreign or suspended installation at the connection step" do
        foreign = create(:github_installation)
        installation.update!(suspended_at: Time.current)
        [ foreign, installation ].each do |other|
          patch onboarding_path, params: { step: "github_token", github_installation_id: other.id }
          expect(response).to have_http_status(:unprocessable_content)
        end
        expect(account.onboarding_steps.find_by!(step: "github_token")).to be_in_progress
      end

      # @spec ONBOARD-CHAT-018
      it "returns to onboarding after the App installation" do
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)

        get onboarding_path

        link = Nokogiri::HTML(response.body).at_css("a[href^='#{github_app_install_path}']")
        expect(link["href"]).to include("return_to=#{CGI.escape(onboarding_path)}")
      end

      # @spec ONBOARD-CHAT-018
      it "preserves the repository and selected installation when the user needs to retry" do
        Onboarding::CompleteStep.call(account: account, step: "github_token")
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        allow(Github::InstallationRepositories).to receive(:fetch).and_return(installation.accessible_repositories)
        patch onboarding_path, params: { step: "first_project", project: project_params.merge(repo: "private") }
        document = Nokogiri::HTML(response.body)
        expect(document.at_css("input[name='project[repo]']")["value"]).to eq("private")
        expect(document.at_css("select[name='project[github_installation_id]'] option[selected]")["value"]).to eq(installation.id.to_s)
      end

      it "keeps the project step retryable for an uncovered repository or a second credential" do
        Onboarding::CompleteStep.call(account: account, step: "github_token")
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        allow(Github::InstallationRepositories).to receive(:fetch).and_return(installation.accessible_repositories)
        expect(Github::AppInstallation).not_to receive(:token_for)
        token = create(:github_token, account: account)
        [ project_params.merge(repo: "private"), project_params.merge(github_token_id: token.id) ].each do |attrs|
          patch onboarding_path, params: { step: "first_project", project: attrs }
          expect(response).to have_http_status(:unprocessable_content)
        end
        expect(account.projects.reload).to be_empty
        expect(account.onboarding_steps.find_by!(step: "first_project")).to be_in_progress
      end

      # @spec ONBOARD-CHAT-018
      it "renders a retryable error when the App repository refresh fails" do
        Onboarding::CompleteStep.call(account: account, step: "github_token")
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        allow(Github::InstallationRepositories).to receive(:fetch)
          .and_raise(Github::AppJwt::ConfigurationError, "GitHub App private key is invalid")

        patch onboarding_path, params: { step: "first_project", project: project_params }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("repository access could not be refreshed")
      end

      # @spec ONBOARD-CHAT-018
      # An error outside the App error families keeps the step retryable.
      # WebMock::NetConnectNotAllowedError is intentionally not raised here:
      # it subclasses Exception so unstubbed network calls fail specs loudly
      # rather than become user-facing 422s, and RSpec cannot instantiate it
      # from a class-plus-message (it silently raises ArgumentError instead).
      it "keeps the project step retryable for an unexpected refresh failure" do
        Onboarding::CompleteStep.call(account: account, step: "github_token")
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        allow(Github::InstallationRepositories).to receive(:fetch)
          .and_raise(RuntimeError, "unexpected refresh failure")

        patch onboarding_path, params: { step: "first_project", project: project_params }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("repository access could not be refreshed")
      end

      # @spec ONBOARD-CHAT-018
      it "renders a retryable error when the App cannot authenticate the repository request" do
        Onboarding::CompleteStep.call(account: account, step: "github_token")
        allow(Github::AppRegistry).to receive(:configured?).and_return(true)
        allow(Github::InstallationRepositories).to receive(:fetch).and_return(installation.accessible_repositories)
        allow(Github::AppInstallation).to receive(:token_for)
          .and_raise(Github::AppJwt::ConfigurationError, "GitHub App private key is invalid")

        patch onboarding_path, params: { step: "first_project", project: project_params }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("GitHub error")
        expect(account.projects.reload).to be_empty
      end

      context "with an installation whose repository list is stale" do
        let(:installation) do
          create(:github_installation, account: account, repositories_synced_at: nil, accessible_repositories: [])
        end

        # @spec ONBOARD-CHAT-018
        it "checks coverage against the refreshed repository list" do
          Onboarding::CompleteStep.call(account: account, step: "github_token")
          allow(Github::AppRegistry).to receive(:configured?).and_return(true)
          allow(Github::InstallationRepositories).to receive(:fetch)
            .with(installation_id: installation.github_installation_id)
            .and_return([ { "full_name" => "test-org/repo", "id" => 123 } ])
          allow(Github::AppInstallation).to receive(:token_for).and_return("installation-token")
          client = instance_double(GithubClient)
          allow(GithubClient).to receive(:new).and_return(client)
          allow(client).to receive(:repository).with("test-org/repo").and_return(
            OpenStruct.new(id: 123, name: "repo", default_branch: "main", language: "Ruby")
          )

          patch onboarding_path, params: { step: "first_project", project: project_params }

          expect(response).to redirect_to(onboarding_path)
          expect(account.projects.sole.github_installation).to eq(installation)
        end
      end
    end

    context "with github_token step" do
      before do
        %w[account_profile chat_api_key].each do |step|
          Onboarding::CompleteStep.call(account: account, step: step)
        end
      end

      it "creates a GitHub token and advances" do
        expect {
          patch onboarding_path, params: {
            step: "github_token",
            github_token: { name: "My Token", token: "ghp_#{SecureRandom.alphanumeric(36)}" }
          }
        }.to change { account.github_tokens.count }.by(1)

        expect(account.onboarding_steps.find_by(step: "github_token").status).to eq("completed")
        expect(response).to redirect_to(onboarding_path)
      end
    end

    context "with chat_api_key step" do
      before { Onboarding::CompleteStep.call(account: account, step: "account_profile") }

      { "deepseek" => "refresh the catalog or contact your administrator", "openrouter" => "daily catalog" }.each do |provider, guidance|
        # @spec ONBOARD-CHAT-014 ONBOARD-CHAT-003
        it "shows #{provider} empty-catalog recovery without echoing the submitted credential" do
          patch onboarding_path, params: {
            step: "chat_api_key",
            chat_api_key: { api_service_type: provider, api_key: "private-fixture-only" }
          }

          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).to include(guidance)
          expect(response.body).not_to include("private-fixture-only")
          expect(user.provider_api_keys.reload).to be_empty
          expect(account.onboarding_steps.find_by!(step: "chat_api_key")).to be_in_progress
        end
      end

      # @spec ONBOARD-CHAT-001 ONBOARD-CHAT-002
      it "creates a chat-ready runner and redirects into the welcome chat" do
        create(:llm_model, :free, :chat_capable, catalog_source: "openrouter_sync")
        expect {
          patch onboarding_path, params: {
            step: "chat_api_key",
            chat_api_key: { api_service_type: "openrouter", api_key: "test-key" }
          }
        }.to change(ChatSession, :count).by(1)

        chat_session = ChatSession.last
        expect(chat_session.runner).to be_enabled_for_chat
        expect(response).to redirect_to(chat_session_path(chat_session))
      end

      # @spec ONBOARD-CHAT-003
      it "keeps the user on the API-key step after an authentication failure" do
        allow(AgentHarness).to receive(:check_provider).and_return(
          { status: "error", error_category: :authentication, message: "403 Forbidden" }
        )

        patch onboarding_path, params: {
          step: "chat_api_key",
          chat_api_key: { api_service_type: "openai", api_key: "invalid-key" }
        }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("verify that API key")
        expect(account.onboarding_steps.find_by(step: "chat_api_key")).to be_in_progress
      end
    end

    context "with first_project step" do
      let(:github_token) { create(:github_token, account: account) }
      let(:mock_client) { instance_double(GithubClient) }
      let(:repo_data) { OpenStruct.new(id: 123_456, name: "hello-world", default_branch: "main", language: "Ruby") }

      before do
        %w[account_profile chat_api_key github_token].each do |step|
          Onboarding::CompleteStep.call(account: account, step: step)
        end
        allow(GithubClient).to receive(:new).and_return(mock_client)
        allow(mock_client).to receive(:repository).and_return(repo_data)
      end

      it "creates a project and advances" do
        expect {
          patch onboarding_path, params: {
            step: "first_project",
            project: {
              name: "My Project",
              owner: "octocat",
              repo: "hello-world",
              github_token_id: github_token.id
            }
          }
        }.to change { account.projects.count }.by(1)

        expect(account.onboarding_steps.find_by(step: "first_project").status).to eq("completed")
      end

      it "stores the detected primary language on the created project" do
        patch onboarding_path, params: {
          step: "first_project",
          project: {
            name: "My Project",
            owner: "octocat",
            repo: "hello-world",
            github_token_id: github_token.id
          }
        }

        expect(account.projects.last.primary_language).to eq("Ruby")
      end
    end

    context "with configure_defaults step" do
      before do
        %w[account_profile chat_api_key github_token].each do |step|
          Onboarding::CompleteStep.call(account: account, step: step)
        end
        Onboarding::CompleteStep.call(account: account, step: "first_project")
        Onboarding::CompleteStep.call(account: account, step: "integrations")
      end

      it "provisions default prompts and style guides" do
        patch onboarding_path, params: { step: "configure_defaults" }

        expect(account.prompts.count).to eq(4)
        expect(account.style_guides.count).to eq(1)
        expect(account.reload.onboarding_completed_at).to be_present
        expect(response).to redirect_to(dashboard_path)
      end
    end

    context "with configure_defaults step and a first project" do
      let(:owner) { create(:user, :owner, account: account) }
      let!(:project) { create(:project, account: account, created_by: owner) }

      before do
        %w[account_profile chat_api_key github_token first_project integrations].each do |step|
          Onboarding::CompleteStep.call(account: account, step: step)
        end
      end

      # @spec FEATURE-APPROVAL-004
      it "proposes the human-led feature factory posture with a reviewable plan" do
        get onboarding_path

        expect(response.body).to include("Human-Led Feature Factory")
        expect(response.body).to include("human_led_feature_factory")
        expect(response.body).to include("Operating mode")
      end

      # @spec FEATURE-APPROVAL-004
      it "applies the proposed posture when the user accepts it" do
        patch onboarding_path, params: {
          step: "configure_defaults",
          operating_posture: "human_led_feature_factory"
        }

        expect(project.reload.operating_mode).to eq("human_led_feature_factory")
        expect(project.tdd_mode).to eq("non_strict")
        expect(project.auto_merge_mode).to eq("off")
        expect(response).to redirect_to(dashboard_path)
      end

      # @spec FEATURE-APPROVAL-004
      it "keeps standard defaults when the user declines the proposal" do
        patch onboarding_path, params: {
          step: "configure_defaults",
          operating_posture: "standard"
        }

        expect(project.reload.operating_mode).to eq("standard")
        expect(project.tdd_mode).to eq("off")
      end

      # @spec FEATURE-APPROVAL-003
      it "honors strict human test review and an explicit auto-merge choice" do
        patch onboarding_path, params: {
          step: "configure_defaults",
          operating_posture: "human_led_feature_factory",
          auto_merge_mode: "all",
          tdd_mode: "strict"
        }

        expect(project.reload.tdd_mode).to eq("strict")
        expect(project.reload.auto_merge_mode).to eq("all")
      end
    end
  end

  describe "POST /onboarding/skip" do
    before do
      sign_in user
      %w[account_profile chat_api_key github_token first_project integrations].each do |step|
        Onboarding::CompleteStep.call(account: account, step: step)
      end
    end

    it "skips the configure_defaults step" do
      post skip_onboarding_path, params: { step: "configure_defaults" }

      step = account.onboarding_steps.find_by(step: "configure_defaults")
      expect(step.status).to eq("skipped")
    end

    it "rejects skipping non-skippable steps" do
      post skip_onboarding_path, params: { step: "github_token" }
      expect(response).to redirect_to(onboarding_path)
      expect(flash[:alert]).to include("cannot be skipped")
    end
  end
end
