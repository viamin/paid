# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Project interoperability" do
  let(:account) { create(:account) }
  let(:owner_user) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: owner_user) }

  describe "PATCH /projects/:project_id/interop_settings" do
    before { sign_in owner_user }

    it "updates the project adoption mode and enabled sources" do
      patch project_interop_settings_path(project), params: {
        project: {
          adoption_mode: "review_only",
          external_execution_sources: { cursor: true }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("interop_settings", "adoption_mode")).to eq("review_only")
      expect(response.parsed_body.dig("interop_settings", "external_execution_sources", "cursor")).to be(true)
      expect(project.reload.adoption_mode).to eq("review_only")
      expect(project.external_execution_enabled_for?(:cursor)).to be(true)
    end

    it "merges partial interop settings updates into the existing configuration" do
      project.update!(interop_settings: existing_interop_settings)
      patch project_interop_settings_path(project), params: { project: { adoption_mode: "review_only" } }

      expect(response).to have_http_status(:ok)
      expect(project.reload.interop_settings).to include(
        "adoption_mode" => "review_only",
        "connectors" => include("slack" => true),
        "imports" => include(
          "last_import" => existing_interop_settings.dig("imports", "last_import"),
          "prompts" => include(
            include(
              "source_identifier" => existing_prompt_import.fetch("source_identifier"),
              "target_slug" => existing_prompt_import.fetch("target_slug")
            )
          )
        )
      )
    end
  end

  describe "POST /api/projects/:project_id/external_agent_runs" do
    let!(:cursor_credential) do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "cursor",
        auth_kind: "api_key",
        secret: "cursor-shared-secret"
      )
    end
    let(:external_run_headers) { { "Authorization" => "Bearer #{cursor_credential.secret}" } }

    before do
      project.update!(interop_settings: {
        "adoption_mode" => "advisory",
        "external_execution_sources" => { "cursor" => true }
      })
    end

    it "ingests an external execution into agent_runs" do
      expect {
        post api_project_external_agent_runs_path(project), params: {
          external_agent_run: {
            external_source_key: "cursor",
            external_run_key: "cursor-run-42",
            custom_prompt: "Imported run",
            status: "completed"
          }
        }, headers: external_run_headers
      }.to change(project.agent_runs, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(project.agent_runs.last.execution_origin).to eq("external")
    end

    # @spec MODEL-SELECTION-006
    it "persists and returns an authorized explicit per-run model request" do
      model = create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid")

      post api_project_external_agent_runs_path(project), params: {
        external_agent_run: {
          external_source_key: "cursor",
          external_run_key: "cursor-run-explicit-model",
          custom_prompt: "Imported run",
          status: "completed",
          requested_model: model.model_id
        }
      }, headers: external_run_headers

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include(
        "requested_model" => model.model_id,
        "requested_model_source" => "explicit"
      )
      expect(project.agent_runs.last).to have_attributes(
        requested_model: model.model_id,
        requested_model_source: "explicit"
      )
    end

    # @spec MODEL-SELECTION-006
    it "reports an automatic model source when no model is requested" do
      post api_project_external_agent_runs_path(project), params: {
        external_agent_run: {
          external_source_key: "cursor",
          external_run_key: "cursor-run-automatic-model",
          custom_prompt: "Imported run",
          status: "completed"
        }
      }, headers: external_run_headers

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include(
        "requested_model" => nil,
        "requested_model_source" => "automatic"
      )
    end

    it "preserves nested external metadata for normalization" do
      post api_project_external_agent_runs_path(project), params: {
        external_agent_run: {
          external_source_key: "cursor",
          external_run_key: "cursor-run-nested-metadata",
          external_metadata: {
            session_type: "composer",
            metrics: {
              tokens_used: 55
            }
          }
        }
      }.to_json, headers: external_run_headers.merge("CONTENT_TYPE" => "application/json")

      expect(response).to have_http_status(:created)
      expect(project.agent_runs.last.external_metadata).to eq({
        "session_type" => "composer",
        "tokens_used" => 55
      })
    end

    it "returns 404 when the referenced issue is not part of the project" do
      other_project = create(:project, account: account, created_by: owner_user)
      other_issue = create(:issue, project: other_project)

      post api_project_external_agent_runs_path(project), params: {
        external_agent_run: {
          external_source_key: "cursor",
          external_run_key: "cursor-run-missing-issue",
          issue_id: other_issue.id,
          custom_prompt: "Imported run",
          status: "completed"
        }
      }, headers: external_run_headers

      expect(response).to have_http_status(:not_found)
    end

    it "blocks external run ingestion in observe_only mode" do
      project.update!(interop_settings: {
        "adoption_mode" => "observe_only",
        "external_execution_sources" => { "cursor" => true }
      })

      expect {
        post api_project_external_agent_runs_path(project), params: {
          external_agent_run: {
            external_source_key: "cursor",
            external_run_key: "cursor-run-blocked",
            custom_prompt: "Imported run",
            status: "completed"
          }
        }, headers: external_run_headers
      }.not_to change(project.agent_runs, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").first).to include('ingest_external_runs is not permitted')
    end

    it "rejects requests without a valid integration credential" do
      expect {
        post api_project_external_agent_runs_path(project), params: {
          external_agent_run: {
            external_source_key: "cursor",
            external_run_key: "cursor-run-unauthorized",
            custom_prompt: "Imported run",
            status: "completed"
          }
        }
      }.not_to change(project.agent_runs, :count)

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("errors")).to include("Invalid integration credential")
    end

    it "rejects oauth-only credentials for inbound external run ingestion" do
      cursor_credential.revoke!
      oauth_credential = create(
        :integration_credential,
        :oauth,
        account: account,
        created_by: owner_user,
        service_key: "cursor",
        secret: "cursor-oauth-secret"
      )

      expect {
        post api_project_external_agent_runs_path(project), params: {
          external_agent_run: {
            external_source_key: "cursor",
            external_run_key: "cursor-run-oauth-only",
            status: "completed"
          }
        }, headers: { "Authorization" => "Bearer #{oauth_credential.secret}" }
      }.not_to change(project.agent_runs, :count)

      expect(response).to have_http_status(:unauthorized)
    end

    it "accepts older active external-run credentials during rotation" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "cursor",
        auth_kind: "api_key",
        secret: "cursor-new-secret"
      )

      expect {
        post api_project_external_agent_runs_path(project), params: {
          external_agent_run: {
            external_source_key: "cursor",
            external_run_key: "cursor-run-rotated-secret",
            custom_prompt: "Imported run",
            status: "completed"
          }
        }, headers: external_run_headers
      }.to change(project.agent_runs, :count).by(1)

      expect(response).to have_http_status(:created)
    end
  end

  describe "GET /api/projects/:project_id/external_agent_contract" do
    let!(:cursor_credential) do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "cursor",
        auth_kind: "api_key",
        secret: "cursor-shared-secret"
      )
    end
    let(:external_contract_headers) { { "Authorization" => "Bearer #{cursor_credential.secret}" } }

    before do
      project.update!(
        lid_mode: "scoped",
        lid_detection: {
          "version" => "1.3.0",
          "sources" => [ "AGENTS.md ## LID block" ],
          "warnings" => [ "Scoped LID declared without a ## LID Scope section; defaulting future scope checks to in-scope." ],
          "scope_defaults_to_in_scope" => true
        },
        lid_mode_overridden: false,
        interop_settings: {
          "adoption_mode" => "advisory",
          "external_execution_sources" => { "cursor" => true }
        }
      )
    end

    it "returns the effective LID contract for authenticated external agents" do
      get api_project_external_agent_contract_path(project),
        params: { external_source_key: "cursor" },
        headers: external_contract_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "project_id" => project.id,
        "external_source_key" => "cursor"
      )
      expect(response.parsed_body.dig("lid", "configured")).to be(true)
      expect(response.parsed_body.dig("lid", "mode")).to eq("scoped")
      expect(response.parsed_body.dig("lid", "detection")).to include(
        "version" => "1.3.0",
        "sources" => [ "AGENTS.md ## LID block" ],
        "scope_defaults_to_in_scope" => true
      )
      expect(response.parsed_body.dig("lid", "workflow_contract", "implementation_prompt"))
        .to include("## LID-Aware Workflow", "This repository declares Linked-Intent Development mode: `scoped`.")
      expect(response.parsed_body.dig("lid", "planning", "trigger_goal")).to eq("lid_planning")
      expect(response.parsed_body.dig("lid", "planning", "planning_pr_correction_supported")).to be(true)
    end

    it "requires a valid inbound integration credential" do
      get api_project_external_agent_contract_path(project), params: { external_source_key: "cursor" }

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("errors")).to include("Invalid integration credential")
    end
  end

  describe "POST /projects/:project_id/interoperability_imports" do
    before do
      sign_in owner_user
      project.update!(interop_settings: { "adoption_mode" => "advisory" })
    end

    it "imports migration payloads into project-scoped configuration records" do
      post project_interoperability_imports_path(project), params: {
        interoperability_import: {
          source_system: "github_copilot",
          prompts: [
            {
              slug: "copilot.prompt",
              name: "Copilot Prompt",
              category: "coding",
              template: "Ship it"
            }
          ]
        }
      }

      expect(response).to have_http_status(:created)
      expect(project.prompts.find_by!(slug: "copilot.prompt")).to be_present
    end

    it "maps raw source-specific packages before applying them" do
      post project_interoperability_imports_path(project), params: devin_import_payload

      expect(response).to have_http_status(:created)
      expect(project.prompts.find_by!(slug: "devin.devin.prompt").current_version.template).to eq("Handle {{task}}")
      expect(project.coordination_policies.find_by!(policy_key: "devin.review").current_version.rules).to eq({
        "layer_order" => %w[lint test review]
      })
    end

    it "blocks imports in observe_only mode" do
      project.update!(interop_settings: { "adoption_mode" => "observe_only" })

      post project_interoperability_imports_path(project), params: {
        interoperability_import: {
          source_system: "github_copilot",
          prompts: [
            {
              slug: "copilot.blocked",
              name: "Blocked Prompt",
              category: "coding",
              template: "Ship it"
            }
          ]
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").first).to include('import_config is not permitted')
      expect(project.prompts.find_by(slug: "copilot.blocked")).to be_nil
    end
  end

  describe "POST /api/projects/:project_id/connector_events" do
    let(:slack_secret) { "signing-secret" }
    let(:slack_timestamp) { Time.current.to_i.to_s }
    let(:connector_event_params) do
      {
        connector_event: {
          connector_key: "slack",
          event_type: "message_posted",
          external_event_id: "slack-event-blocked",
          payload: {
            event: {
              ts: "123.456",
              type: "message",
              text: "hello"
            }
          }
        }
      }
    end
    let(:connector_event_json) { connector_event_params.to_json }
    let(:slack_signature) do
      digest = OpenSSL::HMAC.hexdigest("SHA256", slack_secret, "v0:#{slack_timestamp}:#{connector_event_json}")
      "v0=#{digest}"
    end
    let(:signed_slack_headers) do
      {
        "CONTENT_TYPE" => "application/json",
        "X-Slack-Request-Timestamp" => slack_timestamp,
        "X-Slack-Signature" => slack_signature
      }
    end

    before do
      project.update!(interop_settings: {
        "adoption_mode" => "advisory",
        "connectors" => { "slack" => true }
      })
    end

    it "blocks connector event ingestion in observe_only mode" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )

      project.update!(interop_settings: {
        "adoption_mode" => "observe_only",
        "connectors" => { "slack" => true }
      })

      expect {
        post api_project_connector_events_path(project), params: connector_event_params.to_json, headers: signed_slack_headers
      }.not_to change(project.external_connector_events, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").first).to include('receive_connector_events is not permitted')
    end

    it "verifies Slack signatures from request headers without requiring a body field" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )

      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers
      }.to change(project.external_connector_events, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    it "preserves nested connector payload JSON" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )

      post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers

      expect(response).to have_http_status(:created)
      expect(project.external_connector_events.last.payload).to eq({
        "event" => {
          "ts" => "123.456",
          "type" => "message",
          "text" => "hello"
        }
      })
    end

    it "accepts connector requests signed with an older active credential during rotation" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: "new-signing-secret"
      )

      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers
      }.to change(project.external_connector_events, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    it "rejects unsigned Slack requests when a signing credential is configured" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )

      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Slack-Request-Timestamp" => slack_timestamp
        }
      }.not_to change(project.external_connector_events, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").first).to include('signature is required for slack')
    end

    it "rejects stale Slack signatures" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )

      stale_timestamp = 10.minutes.ago.to_i.to_s
      stale_signature = "v0=#{OpenSSL::HMAC.hexdigest("SHA256", slack_secret, "v0:#{stale_timestamp}:#{connector_event_json}")}"

      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Slack-Request-Timestamp" => stale_timestamp,
          "X-Slack-Signature" => stale_signature
        }
      }.not_to change(project.external_connector_events, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").first).to include('signature verification failed for slack')
    end

    it "accepts GitLab secret-token headers" do
      create_connector_credential!("gitlab", gitlab_secret)
      enable_connector!("gitlab")

      expect {
        post api_project_connector_events_path(project), params: gitlab_event_body("gitlab-token-event", 42, "MR title"), headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Gitlab-Token" => gitlab_secret
        }
      }.to change(project.external_connector_events, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    it "accepts GitLab signing-token headers" do
      webhook_id = SecureRandom.uuid
      webhook_timestamp = Time.current.to_i.to_s
      gitlab_body = gitlab_event_body("gitlab-signed-event", 84, "Signed MR")
      create_connector_credential!("gitlab", gitlab_signing_secret)
      enable_connector!("gitlab")

      gitlab_digest = OpenSSL::HMAC.digest("SHA256", gitlab_signing_key, "#{webhook_id}.#{webhook_timestamp}.#{gitlab_body}")
      gitlab_signature = "v1,#{Base64.strict_encode64(gitlab_digest)}"

      expect {
        post api_project_connector_events_path(project), params: gitlab_body, headers: {
          "CONTENT_TYPE" => "application/json",
          "webhook-id" => webhook_id,
          "webhook-timestamp" => webhook_timestamp,
          "webhook-signature" => gitlab_signature
        }
      }.to change(project.external_connector_events, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    it "rejects oauth-only connector credentials for inbound webhook authentication" do
      create(
        :integration_credential,
        :oauth,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        secret: "xoxb-oauth-secret"
      )

      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers
      }.not_to change(project.external_connector_events, :count)

      expect(response).to have_http_status(:unauthorized)
    end

    it "returns conflict for duplicate webhook deliveries caught by validation" do
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: "slack",
        auth_kind: "api_key",
        secret: slack_secret
      )

      post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers

      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers
      }.not_to change(project.external_connector_events, :count)

      expect(response).to have_http_status(:conflict)
    end

    it "rejects connector requests when no active integration credential is configured" do
      expect {
        post api_project_connector_events_path(project), params: connector_event_json, headers: signed_slack_headers
      }.not_to change(project.external_connector_events, :count)

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("errors").first).to include('No active integration credential configured')
    end

    it "accepts ci_systems credentials for CI connector events" do
      ci_secret = "ci-shared-secret"
      create_connector_credential!("ci_systems", ci_secret)
      enable_connector!("ci_systems")
      payload = ci_systems_event_body("ci-event-1")
      signature = ci_systems_signature(payload, ci_secret)

      expect {
        post api_project_connector_events_path(project), params: payload, headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Signature" => signature
        }
      }.to change(project.external_connector_events, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    def create_connector_credential!(service_key, secret)
      create(
        :integration_credential,
        account: account,
        created_by: owner_user,
        service_key: service_key,
        auth_kind: "api_key",
        secret: secret
      )
    end

    def enable_connector!(connector_key)
      project.update!(interop_settings: {
        "adoption_mode" => "advisory",
        "connectors" => { connector_key => true }
      })
    end

    def gitlab_event_body(external_event_id, iid, title)
      {
        connector_event: {
          connector_key: "gitlab",
          event_type: "merge_request_opened",
          external_event_id: external_event_id,
          payload: {
            object_attributes: {
              iid: iid,
              title: title,
              state: "opened"
            }
          }
        }
      }.to_json
    end

    def ci_systems_event_body(external_event_id)
      {
        connector_event: {
          connector_key: "ci_systems",
          event_type: "pipeline_completed",
          external_event_id: external_event_id,
          payload: {
            run: {
              id: 42,
              status: "success"
            }
          }
        }
      }.to_json
    end

    def ci_systems_signature(payload, secret)
      OpenSSL::HMAC.hexdigest("SHA256", secret, payload)
    end

    def gitlab_secret
      "gitlab-secret"
    end

    def gitlab_signing_key
      "gitlab-signing-secret"
    end

    def gitlab_signing_secret
      "whsec_#{Base64.strict_encode64(gitlab_signing_key)}"
    end
  end

  def existing_interop_settings
    {
      "adoption_mode" => "advisory",
      "connectors" => { "slack" => true },
      "imports" => {
        "last_import" => "2026-05-28T10:00:00Z",
        "prompts" => [ existing_prompt_import ]
      }
    }
  end

  def existing_prompt_import
    {
      "source_identifier" => "cursor.prompt-1",
      "target_slug" => "existing-prompt"
    }
  end

  def devin_import_payload
    {
      interoperability_import: {
        source_system: "devin",
        prompts: [
          {
            name: "Devin Prompt",
            content: "Handle {{task}}"
          }
        ],
        workflows: [
          {
            key: "devin.review",
            type: "review",
            name: "Devin Review",
            rules: {
              "layer_order" => %w[lint test review]
            },
            parameters: {
              "approval" => {
                "required" => true
              }
            }
          }
        ]
      }
    }
  end
end
