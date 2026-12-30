# frozen_string_literal: true

require "rails_helper"

RSpec.describe "CodexLoginSessions" do
  let(:account) { create(:account) }
  let(:owner_user) { create(:user, :owner, account: account) }

  describe "GET /codex_login_sessions/new" do
    before { sign_in owner_user }

    it "renders the form" do
      get new_codex_login_session_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Connect Codex")
    end

    it "renders the opencode-targeted device flow when requested" do
      get new_codex_login_session_path(target_runner_key: "opencode")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Connect OpenCode to Codex")
      expect(response.body).to include("OpenCode")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-004
    context "with an active codex runner credential" do
      let!(:runner) { create(:runner, user: owner_user, runner_key: "codex") }
      let!(:credential) do
        create(
          :runner_credential,
          account: account,
          runner_key: "codex",
          name: "Existing Codex Credential",
          created_by: owner_user,
          expires_at: 1.week.from_now
        )
      end

      it "shows the active credential status with a link to it" do
        get new_codex_login_session_path

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Active #{Runner.display_name_for('codex')} credential")
        expect(response.body).to include("Existing Codex Credential")
        expect(response.body).to include("second concurrent active credential")

        hrefs = Nokogiri::HTML.parse(response.body).css("a").map { |link| link["href"] }
        expect(hrefs).to include(runner_runner_credential_path(runner, credential))
        expect(hrefs).to include(integration_credentials_path(category: "llm_provider", service_key: "codex"))
      end

      it "never renders token material" do
        get new_codex_login_session_path

        expect(response.body).not_to include(credential.token)
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-004
    context "with only an inactive codex runner credential" do
      it "renders the fresh login form without a status banner" do
        create(
          :runner_credential,
          account: account,
          runner_key: "codex",
          name: "Revoked Codex Credential",
          created_by: owner_user,
          revoked_at: 1.hour.ago
        )

        get new_codex_login_session_path

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("Active #{Runner.display_name_for('codex')} credential")
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-004
    context "with an active credential but no codex runner record" do
      it "shows the banner and links to the credentials hub instead" do
        create(
          :runner_credential,
          account: account,
          runner_key: "codex",
          name: "Runnerless Codex Credential",
          created_by: owner_user,
          expires_at: 1.week.from_now
        )

        get new_codex_login_session_path

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Runnerless Codex Credential")

        hrefs = Nokogiri::HTML.parse(response.body).css("a").map { |link| link["href"] }
        expect(hrefs.grep(/runner_credentials/)).to be_empty
        expect(hrefs).to include(integration_credentials_path(category: "llm_provider", service_key: "codex"))
      end
    end

    it "drops unsafe return_to targets before rendering links" do
      get new_codex_login_session_path(return_to: "https://evil.example/phish")

      document = Nokogiri::HTML.parse(response.body)
      cancel_link = document.at_css("a[href^='/integration_credentials']")
      hidden_return_to = document.at_css("input[name='codex_login_session[metadata][return_to]']")

      expect(response).to have_http_status(:ok)
      expect(cancel_link["href"]).to eq(integration_credentials_path(category: "llm_provider", service_key: "codex"))
      expect(hidden_return_to["value"]).to be_nil
    end

    it "drops protocol-relative return_to targets before rendering links" do
      get new_codex_login_session_path(return_to: "//evil.example/phish")

      document = Nokogiri::HTML.parse(response.body)
      cancel_link = document.at_css("a[href^='/integration_credentials']")
      hidden_return_to = document.at_css("input[name='codex_login_session[metadata][return_to]']")

      expect(response).to have_http_status(:ok)
      expect(cancel_link["href"]).to eq(integration_credentials_path(category: "llm_provider", service_key: "codex"))
      expect(hidden_return_to["value"]).to be_nil
    end
  end

  describe "POST /codex_login_sessions" do
    before do
      sign_in owner_user
      allow(CodexLoginSessions::DeviceFlow).to receive(:call)
    end

    it "creates a session and starts the device flow" do
      expect {
        post codex_login_sessions_path, params: {
          codex_login_session: {
            credential_name: "Codex Connect Login"
          }
        }
      }.to change(CodexLoginSession, :count).by(1)

      session = CodexLoginSession.order(:id).last
      expect(CodexLoginSessions::DeviceFlow).to have_received(:call).with(session: session)
      expect(response).to redirect_to(codex_login_session_path(session.external_id))
    end

    it "persists the requested target runner key in session metadata" do
      post codex_login_sessions_path, params: {
        codex_login_session: {
          credential_name: "OpenCode Connect Login",
          metadata: {
            target_runner_key: "opencode"
          }
        }
      }

      expect(CodexLoginSession.order(:id).last.metadata["target_runner_key"]).to eq("opencode")
    end

    it "sanitizes a tampered return_to before persisting metadata" do
      post codex_login_sessions_path, params: {
        codex_login_session: {
          credential_name: "Codex Connect Login",
          metadata: {
            return_to: "https://evil.example/phish"
          }
        }
      }

      expect(CodexLoginSession.order(:id).last.metadata["return_to"]).to be_nil
    end

    it "drops a protocol-relative return_to before persisting metadata" do
      post codex_login_sessions_path, params: {
        codex_login_session: {
          credential_name: "Codex Connect Login",
          metadata: {
            return_to: "//evil.example/phish"
          }
        }
      }

      expect(CodexLoginSession.order(:id).last.metadata["return_to"]).to be_nil
    end
  end

  describe "PATCH /codex_login_sessions/:id" do
    let!(:session_record) do
      create(
        :codex_login_session,
        :awaiting_authorization,
        account: account,
        created_by: owner_user
      )
    end

    before { sign_in owner_user }

    it "forwards the submitted session_token to the device flow" do
      flow = instance_double(CodexLoginSessions::DeviceFlow, poll!: { status: :pending, completed: false, error: nil })
      allow(CodexLoginSessions::DeviceFlow).to receive(:new).with(session: session_record).and_return(flow)

      patch codex_login_session_path(session_record.external_id), params: {
        session_token: session_record.session_token
      }

      expect(flow).to have_received(:poll!).with(session_token: session_record.session_token)
      expect(response).to redirect_to(codex_login_session_path(session_record.external_id))
    end

    # @spec RUNNER-PROVISIONING-003
    it "handles a stale poll after completion when the saved credential has been removed" do
      session_record.update!(status: "completed", runner_credential: nil)
      expect {
        patch codex_login_session_path(session_record.external_id), params: { session_token: "stale" }
        follow_redirect!
      }.not_to change { [ Runner.count, RunnerCredential.count ] }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("This connection is no longer available")
      expect(response.body).not_to include("Create runner")
    end

    it "still forwards a mismatched session_token so the flow can reject it" do
      flow = instance_double(CodexLoginSessions::DeviceFlow, poll!: { status: :failed, completed: false, error: "The Connect Codex login session token is invalid." })
      allow(CodexLoginSessions::DeviceFlow).to receive(:new).with(session: session_record).and_return(flow)

      patch codex_login_session_path(session_record.external_id), params: {
        session_token: "wrong-token"
      }

      expect(flow).to have_received(:poll!).with(session_token: "wrong-token")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("invalid")
    end

    it "forwards a nil session_token when the form omits it" do
      flow = instance_double(CodexLoginSessions::DeviceFlow, poll!: { status: :failed, completed: false, error: "The Connect Codex login session token is invalid." })
      allow(CodexLoginSessions::DeviceFlow).to receive(:new).with(session: session_record).and_return(flow)

      patch codex_login_session_path(session_record.external_id)

      expect(flow).to have_received(:poll!).with(session_token: nil)
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "renders the failure alert when polling fails" do
      flow = instance_double(CodexLoginSessions::DeviceFlow, poll!: { status: :failed, completed: false, error: "This Connect Codex login session has expired." })
      allow(CodexLoginSessions::DeviceFlow).to receive(:new).with(session: session_record).and_return(flow)

      patch codex_login_session_path(session_record.external_id), params: {
        session_token: session_record.session_token
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("expired")
    end
  end

  describe "GET /codex_login_sessions/:id" do
    let!(:session_record) do
      create(
        :codex_login_session,
        :awaiting_authorization,
        account: account,
        created_by: owner_user,
        metadata: { "return_to" => "https://evil.example/phish" }
      )
    end

    before { sign_in owner_user }

    # @spec RUNNER-PROVISIONING-003
    it "offers an explicit preselected runner setup after a completed login" do
      credential = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "codex", name: "Renewed Codex Connect Login", token: "renewed-codex-oauth-secret",
        expires_at: 2.days.from_now, metadata: { "source" => "device_code_login" })
      session_record.update!(status: "completed", runner_credential: credential)

      expect {
        get codex_login_session_path(session_record.external_id)
      }.not_to change(Runner, :count)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("connected", credential.name, "Create runner", "Not now")
      expect(response.body).to include("/runners/new?form_variant=subscription&amp;runner_key=codex")
      expect(response.body).not_to include(credential.token)

      not_now_path = Nokogiri::HTML.parse(response.body).at_xpath("//a[normalize-space()='Not now']")["href"]
      expect(not_now_path).to eq(integration_credentials_path(category: "llm_provider", service_key: "codex"))
      expect { get not_now_path }.not_to change(Runner, :count)
    end

    # @spec RUNNER-PROVISIONING-004
    it "does not treat an API-key runner as a compatible subscription runner" do
      api_key = create(:provider_api_key, user: owner_user, api_service_type: "openai")
      create(:runner, :api_key, user: owner_user, runner_key: "codex", provider_api_key: api_key)
      credential = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "opencode", name: "OpenCode Connect Login", expires_at: 2.days.from_now,
        metadata: { "source" => "device_code_login" })
      session_record.update!(status: "completed", runner_credential: credential,
        metadata: { "target_runner_key" => "codex" })

      get codex_login_session_path(session_record.external_id)

      expect(response.body).to include("Create runner")
    end

    it "does not render an unsafe persisted return_to link" do
      get codex_login_session_path(session_record.external_id)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("https://evil.example/phish")
      expect(response.body).not_to include("Return to Previous Page")
    end
  end
end
