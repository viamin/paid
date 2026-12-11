# frozen_string_literal: true

require "rails_helper"

RSpec.describe "IntegrationCredentials" do
  let(:account) { create(:account) }
  let(:owner_user) { create(:user, :owner, account: account) }
  let(:admin_user) { create(:user, :admin, account: account) }
  let(:member_user) { create(:user, :member, account: account) }

  describe "GET /integration_credentials" do
    before { sign_in owner_user }

    # @spec SUBSCRIPTION-RUNNER-AUTH-017
    it "separately shows canonical runner OAuth connections from integration credentials" do
      runner = owner_user.runners.find_or_create_by!(runner_key: "claude")
      active = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "claude", name: "Claude Runner OAuth", token: "runner-oauth-secret",
        expires_at: 2.days.from_now, metadata: { "source" => "browser_completed_login" })
      expired = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "claude", name: "Expired Claude Runner OAuth", token: "expired-runner-oauth-secret",
        expires_at: 1.hour.ago, metadata: { "source" => "browser_completed_login" })
      revoked = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "claude", name: "Revoked Claude Runner OAuth", token: "revoked-runner-oauth-secret",
        revoked_at: 1.hour.ago, metadata: { "source" => "browser_completed_login" })

      get integration_credentials_path(category: "llm_provider", service_key: "claude")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Runner OAuth connections")
      expect(response.body).to include("used by subscription runners, not provider API keys")
      expect(response.body).to include(active.name, expired.name, revoked.name)
      expect(response.body).to include("Active", "Expired", "Revoked")
      expect(response.body).to include("Stored securely; token material is never shown.")
      expect(response.body).to include("Reconnect")
      expect(response.body).to include(runner_runner_credential_path(runner, active))
      expect(response.body).not_to include(active.token, expired.token, revoked.token)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-017
    it "does not imply that an empty API-key list means no runner OAuth connection exists" do
      create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "claude", name: "Claude Runner OAuth", expires_at: 2.days.from_now,
        metadata: { "source" => "browser_completed_login" })

      get integration_credentials_path(category: "llm_provider", service_key: "claude")

      expect(response.body).to include("No integration or API-key credentials yet")
      expect(response.body).to include("Runner OAuth connections are listed separately above")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-017
    it "does not display another account's runner OAuth connection" do
      other_credential = create(:runner_credential, runner_key: "claude", name: "Other Account OAuth",
        metadata: { "source" => "browser_completed_login" })

      get integration_credentials_path(category: "llm_provider", service_key: "claude")

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(other_credential.name)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-017
    it "does not list manual setup tokens as runner OAuth connections" do
      setup_token = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "claude", name: "Manual setup token")

      get integration_credentials_path(category: "llm_provider", service_key: "claude")

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(setup_token.name)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-017
    it "links an unassigned runner OAuth connection to runner setup for management" do
      credential = create(:runner_credential, account: account, created_by: owner_user,
        runner_key: "claude", name: "Claude Runner OAuth", expires_at: 2.days.from_now,
        metadata: { "source" => "browser_completed_login" })

      get integration_credentials_path(category: "llm_provider", service_key: "claude")

      expect(response.body).to include(credential.name)
      expect(response.body).to include("Set up a runner to manage or revoke")
      expect(response.body).to include(new_runner_path(form_variant: "subscription", runner_key: "claude"))
    end

    it "filters credentials by category" do
      matching = create(:integration_credential, account: account, created_by: owner_user, service_key: "claude", category: "llm_provider", name: "Claude Token")
      create(:integration_credential, :gitlab, account: account, created_by: owner_user, name: "GitLab Token")

      get integration_credentials_path(category: "llm_provider")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(matching.name)
      expect(response.body).not_to include("GitLab Token")
    end

    context "when user is an admin" do
      before { sign_in admin_user }

      it "allows access" do
        get integration_credentials_path

        expect(response).to have_http_status(:ok)
      end
    end

    context "when user is a member" do
      before { sign_in member_user }

      it "denies access" do
        get integration_credentials_path

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "GET /integration_credentials/new" do
    before { sign_in owner_user }

    it "prefills service-specific forms from query params" do
      get new_integration_credential_path(service_key: "github_signing", category: "signing")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Add Credential")
      expect(response.body).to include("GitHub Signing")
    end

    it "offers MiniMax in the LLM provider credential service list" do
      get new_integration_credential_path(category: "llm_provider")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('value="minimax"')
      expect(response.body).to include("MiniMax")
    end

    context "when user is an admin" do
      before { sign_in admin_user }

      it "allows access" do
        get new_integration_credential_path

        expect(response).to have_http_status(:ok)
      end
    end

    context "when user is a member" do
      before { sign_in member_user }

      it "denies access" do
        get new_integration_credential_path

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /integration_credentials" do
    before { sign_in owner_user }

    it "creates provider credentials" do
      post integration_credentials_path, params: {
        integration_credential: {
          name: "Gemini OAuth",
          service_key: "gemini",
          category: "llm_provider",
          auth_kind: "oauth_token",
          secret: "oauth-123"
        }
      }

      credential = IntegrationCredential.last
      expect(response).to redirect_to(integration_credential_path(credential, category: credential.category))
      expect(credential.service_key).to eq("gemini")
      expect(credential.created_by).to eq(owner_user)
    end

    it "creates MiniMax provider credentials" do
      post integration_credentials_path, params: {
        integration_credential: {
          name: "MiniMax API Key",
          service_key: "minimax",
          category: "llm_provider",
          auth_kind: "api_key",
          secret: "minimax-secret"
        }
      }

      credential = IntegrationCredential.last
      expect(response).to redirect_to(integration_credential_path(credential, category: credential.category))
      expect(credential.service_key).to eq("minimax")
      expect(credential.auth_kind).to eq("api_key")
    end

    context "when user is an admin" do
      before { sign_in admin_user }

      it "creates a credential" do
        post integration_credentials_path, params: {
          integration_credential: {
            name: "Admin GitLab",
            service_key: "gitlab",
            category: "repository",
            auth_kind: "api_key",
            secret: "secret-456"
          }
        }

        expect(IntegrationCredential.last.name).to eq("Admin GitLab")
        expect(response).to redirect_to(integration_credential_path(IntegrationCredential.last, category: "repository"))
      end
    end

    it "creates signing credentials with valid auth_kind" do
      post integration_credentials_path, params: {
        integration_credential: {
          name: "My Signing Key",
          service_key: "github_signing",
          category: "signing",
          auth_kind: "signing_token",
          secret: "test"
        }
      }

      credential = IntegrationCredential.last
      expect(response).to redirect_to(integration_credential_path(credential, category: "signing"))
      expect(credential.service_key).to eq("github_signing")
      expect(credential.auth_kind).to eq("signing_token")
    end

    it "rejects invalid signing auth types" do
      post integration_credentials_path, params: {
        integration_credential: {
          name: "Bad Signing Credential",
          service_key: "github_signing",
          category: "signing",
          auth_kind: "oauth_token",
          secret: "oauth-123"
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("is not supported for GitHub Signing")
    end

    context "when user is a member" do
      before { sign_in member_user }

      it "denies access" do
        post integration_credentials_path, params: {
          integration_credential: {
            name: "Test",
            service_key: "gitlab",
            category: "repository",
            auth_kind: "api_key",
            secret: "secret-123"
          }
        }

        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "GET /integration_credentials/:id" do
    before { sign_in owner_user }

    it "shows the credential details" do
      credential = create(:integration_credential, account: account, created_by: owner_user, name: "My Claude Key")

      get integration_credential_path(credential)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("My Claude Key")
    end

    context "when user is an admin" do
      before { sign_in admin_user }

      it "shows the credential" do
        credential = create(:integration_credential, account: account, created_by: owner_user, name: "Admin Visible Key")

        get integration_credential_path(credential)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Admin Visible Key")
      end
    end

    it "does not show credentials from other accounts" do
      other_account = create(:account)
      other_credential = create(:integration_credential, account: other_account)

      get integration_credential_path(other_credential)

      expect(response).to have_http_status(:not_found)
    end

    context "when user is a member" do
      before { sign_in member_user }

      it "denies access" do
        credential = create(:integration_credential, account: account, created_by: owner_user, name: "My Key")

        get integration_credential_path(credential)

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "DELETE /integration_credentials/:id" do
    context "when user has owner role" do
      before { sign_in owner_user }

      it "revokes the credential and redirects to index" do
        credential = create(:integration_credential, account: account, created_by: owner_user)

        delete integration_credential_path(credential)

        expect(credential.reload).to be_revoked
        expect(response).to redirect_to(integration_credentials_path(category: credential.category))
        follow_redirect!
        expect(response.body).to include("deactivated")
      end

      it "preserves return filter params when provided" do
        credential = create(:integration_credential, account: account, created_by: owner_user, service_key: "claude", category: "llm_provider")

        delete integration_credential_path(credential, category: "llm_provider", service_key: "claude")

        expect(response).to redirect_to(integration_credentials_path(category: "llm_provider", service_key: "claude"))
      end
    end

    context "when user has admin role" do
      before { sign_in admin_user }

      it "revokes the credential" do
        credential = create(:integration_credential, account: account, created_by: owner_user)

        delete integration_credential_path(credential)

        expect(credential.reload).to be_revoked
        expect(response).to redirect_to(integration_credentials_path(category: credential.category))
      end
    end

    context "when user is a member" do
      before { sign_in member_user }

      it "denies access" do
        credential = create(:integration_credential, account: account, created_by: owner_user)

        delete integration_credential_path(credential)

        expect(response).to have_http_status(:not_found)
      end
    end

    context "when credential belongs to another account" do
      before { sign_in owner_user }

      it "is not accessible" do
        other_account = create(:account)
        other_credential = create(:integration_credential, account: other_account)

        delete integration_credential_path(other_credential)

        expect(response).to have_http_status(:not_found)
      end
    end
  end
end
