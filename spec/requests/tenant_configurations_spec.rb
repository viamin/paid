# frozen_string_literal: true

require "rails_helper"

RSpec.describe "TenantConfigurations" do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account: account) }
  let(:test_flag) { :test_feature_flag }
  let(:test_definition) do
    FeatureFlags::Definition.new(
      name: :test_feature_flag,
      owner: "test",
      intent: "Test flag",
      rollout_plan: "None",
      cleanup_criteria: "None"
    )
  end

  before do
    sign_in user
    FeatureFlags.flipper.features.each(&:remove)
    stub_const("#{FeatureFlags}::DEFINITIONS", FeatureFlags::DEFINITIONS.merge(
      test_feature_flag: test_definition
    ).freeze)
  end

  describe "GET /tenant_configuration/edit" do
    it "renders the tenant configuration form" do
      FeatureFlags.enable_percentage_of_actors(:test_feature_flag, 15)

      get edit_tenant_configuration_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Tenant Configuration")
      expect(response.body).to include("Runner Preferences")
      expect(response.body).to include("Percentage of actors")
    end
  end

  describe "PATCH /tenant_configuration" do
    # @spec AUTOMATION-PHASES-014
    it "refuses tenant phase rollback while a project has an active continuation grant" do
      project = create(:project, account:)
      account.tenant_setting!.update!(features: { "automation_phases" => true })
      create(:work_item_continuation_grant, project:)

      patch tenant_configuration_path, params: {
        tenant_setting: { features: { automation_phases: "0" } }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(Nokogiri::HTML(response.body).text).to include(
        "active continuation grants",
        project.full_name,
        "1 active continuation grant",
        "revoke the grants"
      )
      expect(account.tenant_setting.reload.features["automation_phases"]).to be(true)
    end

    it "updates runner, budget, guardrail, quality, agent, and feature settings" do
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")

      patch tenant_configuration_path, params: tenant_configuration_params(api_key)

      expect(response).to redirect_to(edit_tenant_configuration_path)
      setting = account.tenant_setting.reload
      expect(setting.effective_runner_preferences.dig("api_key_ids", "anthropic")).to eq(api_key.id.to_s)
      expect(setting.effective_runner_preferences.dig("model_preferences", "claude")).to eq("claude-sonnet-4-5")
      expect(setting.effective_default_budgets.dig("monthly", "limit_cents")).to eq(2500)
      expect(setting.effective_default_budgets.dig("monthly", "enforcement_mode")).to eq("hard_stop")
      expect(setting.effective_guardrails["max_concurrent_runs"]).to eq(4)
      expect(setting.max_concurrent_runs).to eq(4)
      expect(setting.effective_quality_thresholds["enabled"]).to be(true)
      expect(setting.effective_agent_settings["default_goal"]).to eq("review")
      expect(setting.features["test_feature_flag"]).to be(true)
    end

    # @spec CONTAINER-RUNTIME-089
    it "preserves the account API runner host when replacing runner preferences" do
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")
      setting = account.tenant_setting!
      setting.update_column(:api_runner_docker_host_identifier, "remote")

      patch tenant_configuration_path, params: tenant_configuration_params(api_key)

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(setting.reload.api_runner_docker_host_identifier).to eq("remote")
    end

    it "records account activity when tenant configuration changes" do
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")

      expect do
        patch tenant_configuration_path, params: tenant_configuration_params(api_key)
      end.to change(AccountActivityEvent, :count).by(1)

      expect(account.account_activity_events.recent.first.action).to eq("tenant_configuration.updated")
    end

    it "records every changed field when chat_settings are submitted alongside another change" do
      # The form submits chat_settings on every PATCH; the second save it
      # triggers must not reset saved_changes and drop an unrelated change made
      # by the first save from the activity record.
      account.tenant_setting!.update!(max_concurrent_runs: 5)

      expect do
        patch tenant_configuration_path, params: {
          tenant_setting: {
            guardrails: { max_concurrent_runs: "4" },
            chat_settings: {
              chat_max_tool_iterations: "60",
              chat_session_token_limit: "100000",
              chat_monthly_token_limit: ""
            }
          }
        }
      end.to change(AccountActivityEvent, :count).by(1)

      event = account.account_activity_events.recent.first
      expect(event.action).to eq("tenant_configuration.updated")
      expect(event.metadata["changed_fields"]).to include("max_concurrent_runs")
    end

    it "updates the tenant chat_shell_enabled opt-in via the admin form" do
      patch tenant_configuration_path, params: {
        tenant_setting: {
          chat_settings: {
            chat_max_tool_iterations: "50",
            chat_session_token_limit: "100000",
            chat_monthly_token_limit: "",
            chat_shell_enabled: "1"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.chat_shell_enabled).to be(true)
    end

    it "disables chat_shell_enabled when the checkbox submits its hidden false value" do
      account.tenant_setting!.update!(chat_settings: { "chat_shell_enabled" => true })

      patch tenant_configuration_path, params: {
        tenant_setting: {
          chat_settings: {
            chat_max_tool_iterations: "50",
            chat_session_token_limit: "100000",
            chat_monthly_token_limit: "",
            chat_shell_enabled: "0"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.chat_shell_enabled).to be(false)
    end

    # @spec CHAT-CONTAINER-PROVISIONING-005
    it "updates the tenant chat_eager_provisioning opt-in via the admin form" do
      account.tenant_setting!.update!(chat_settings: { "chat_eager_provisioning" => false })

      patch tenant_configuration_path, params: {
        tenant_setting: {
          chat_settings: {
            chat_max_tool_iterations: "50",
            chat_session_token_limit: "100000",
            chat_monthly_token_limit: "",
            chat_eager_provisioning: "1"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.chat_eager_provisioning).to be(true)
    end

    it "disables chat_eager_provisioning when the checkbox submits its hidden false value" do
      account.tenant_setting!.update!(chat_settings: { "chat_eager_provisioning" => true })

      patch tenant_configuration_path, params: {
        tenant_setting: {
          chat_settings: {
            chat_max_tool_iterations: "50",
            chat_session_token_limit: "100000",
            chat_monthly_token_limit: "",
            chat_eager_provisioning: "0"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.chat_eager_provisioning).to be(false)
    end

    # @spec CHAT-API-017
    it "updates the tenant chat_auto_resume_rate_limited opt-out via the admin form" do
      account.tenant_setting!.update!(chat_settings: { "chat_auto_resume_rate_limited" => true })

      patch tenant_configuration_path, params: {
        tenant_setting: {
          chat_settings: {
            chat_max_tool_iterations: "50",
            chat_session_token_limit: "100000",
            chat_monthly_token_limit: "",
            chat_auto_resume_rate_limited: "0"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.chat_auto_resume_rate_limited).to be(false)
    end

    it "re-enables chat_auto_resume_rate_limited when the checkbox is checked" do
      account.tenant_setting!.update!(chat_settings: { "chat_auto_resume_rate_limited" => false })

      patch tenant_configuration_path, params: {
        tenant_setting: {
          chat_settings: {
            chat_max_tool_iterations: "50",
            chat_session_token_limit: "100000",
            chat_monthly_token_limit: "",
            chat_auto_resume_rate_limited: "1"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.chat_auto_resume_rate_limited).to be(true)
    end

    it "updates the tenant marketplace auto-attach override" do
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")

      patch tenant_configuration_path, params: tenant_configuration_params(api_key)

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.marketplace_auto_attach_required?).to be(true)
    end

    it "updates the queue fairness mode" do
      patch tenant_configuration_path, params: {
        tenant_setting: {
          queue_fairness_mode: "strict_priority"
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.queue_fairness_mode).to eq("strict_priority")
    end

    it "updates feature flag rollout percentages" do
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")

      patch tenant_configuration_path, params: tenant_configuration_params(api_key)

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(FeatureFlags.rollout_status(:test_feature_flag)).to include(
        percentage_of_actors: 25,
        percentage_of_time: 10
      )
    end

    it "updates tenant-level auto-pick skip labels" do
      patch tenant_configuration_path, params: {
        tenant_setting: {
          auto_pick_skip_labels_override: "1",
          auto_pick_skip_labels_csv: "planning, research"
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.auto_pick_skip_labels).to eq(%w[planning research])
    end

    it "allows an empty tenant-level skip-label override" do
      account.tenant_setting!.update!(auto_pick_skip_labels: %w[planning])

      patch tenant_configuration_path, params: {
        tenant_setting: {
          auto_pick_skip_labels_override: "1",
          auto_pick_skip_labels_csv: ""
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.auto_pick_skip_labels).to eq([])
    end

    it "clears the tenant-level override when skip labels are not overridden" do
      account.tenant_setting!.update!(auto_pick_skip_labels: %w[planning])

      patch tenant_configuration_path, params: {
        tenant_setting: {
          auto_pick_skip_labels_override: "0",
          auto_pick_skip_labels_csv: "planning, research"
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.auto_pick_skip_labels).to be_nil
    end

    it "disables auto-continue when the checkbox submits its hidden false value" do
      account.tenant_setting!.update!(agent_settings: { "auto_continue" => true })

      patch tenant_configuration_path, params: {
        tenant_setting: {
          agent_settings: {
            default_goal: "create_pr",
            auto_continue: "0",
            marketplace_auto_attach_required: "0"
          }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.effective_agent_settings["auto_continue"]).to be(false)
    end

    it "rejects unsupported default agent goals" do
      patch tenant_configuration_path, params: {
        tenant_setting: {
          agent_settings: {
            default_goal: "typo",
            auto_continue: "1",
            marketplace_auto_attach_required: "0"
          }
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(account.tenant_setting.reload.default_goal).to eq("create_pr")
    end

    it "rejects invalid rollout percentages" do
      patch tenant_configuration_path, params: rollout_params(percentage_of_actors: "101")

      expect(response).to have_http_status(:unprocessable_content)
      expect(FeatureFlags.rollout_status(:test_feature_flag)[:percentage_of_actors]).to eq(0)
    end

    it "rejects admins from modifying feature flag rollouts" do
      admin = create(:user, :admin, account: account)
      sign_out user
      sign_in admin

      patch tenant_configuration_path, params: {
        tenant_setting: { agent_settings: { default_goal: "review", auto_continue: "1", marketplace_auto_attach_required: "0" } },
        feature_flag_rollouts: {
          test_feature_flag: { percentage_of_actors: "50", percentage_of_time: "0" }
        },
        feature_flag_rollout_originals: {
          test_feature_flag: { percentage_of_actors: "0", percentage_of_time: "0" }
        }
      }

      expect(response).to redirect_to(root_path)
      expect(FeatureFlags.rollout_status(:test_feature_flag)[:percentage_of_actors]).to eq(0)
    end

    it "allows admins to update tenant settings without feature flag rollouts" do
      admin = create(:user, :admin, account: account)
      sign_out user
      sign_in admin

      patch tenant_configuration_path, params: {
        tenant_setting: { guardrails: { max_concurrent_runs: "2" } }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.effective_guardrails["max_concurrent_runs"]).to eq(2)
    end

    it "allows admins to submit the form with unchanged rollout values" do
      admin = create(:user, :admin, account: account)
      sign_out user
      sign_in admin

      patch tenant_configuration_path, params: {
        tenant_setting: { guardrails: { max_concurrent_runs: "3" } },
        feature_flag_rollouts: {
          test_feature_flag: { percentage_of_actors: "0", percentage_of_time: "0" }
        },
        feature_flag_rollout_originals: {
          test_feature_flag: { percentage_of_actors: "0", percentage_of_time: "0" }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(account.tenant_setting.reload.effective_guardrails["max_concurrent_runs"]).to eq(3)
    end

    it "does not overwrite rollout changes made by another user since the page was loaded" do
      FeatureFlags.enable_percentage_of_actors(:test_feature_flag, 25)

      patch tenant_configuration_path, params: {
        tenant_setting: { agent_settings: { default_goal: "review", auto_continue: "1", marketplace_auto_attach_required: "0" } },
        feature_flag_rollouts: {
          test_feature_flag: { percentage_of_actors: "0", percentage_of_time: "0" }
        },
        feature_flag_rollout_originals: {
          test_feature_flag: { percentage_of_actors: "0", percentage_of_time: "0" }
        }
      }

      expect(response).to redirect_to(edit_tenant_configuration_path)
      expect(FeatureFlags.rollout_status(:test_feature_flag)[:percentage_of_actors]).to eq(25)
    end

    context "when the tenant features override would disable the automation-phases rollout" do
      # @spec AUTOMATION-PHASES-014
      it "refuses the save while a project with an active continuation grant is enabled" do
        project = create(:project, account: account)
        FeatureFlags.enable!(:automation_phases, project:)
        issue = create(:issue, project: project, github_state: "open")
        grant = create(:work_item_continuation_grant, project: project, issue: issue,
          start_phase: "coding", endpoint: "merge")

        patch tenant_configuration_path, params: {
          tenant_setting: { features: { automation_phases: "0", test_feature_flag: "1" } }
        }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("active continuation grant")
        expect(account.tenant_setting.reload.features["automation_phases"]).to be_nil
        expect(grant.reload).to be_active
        expect(FeatureFlags.enabled?(:automation_phases, project: project)).to be(true)
      end

      it "applies the override once the grants are inactive" do
        project = create(:project, account: account)
        FeatureFlags.enable!(:automation_phases, project:)
        issue = create(:issue, project: project, github_state: "open")
        grant = create(:work_item_continuation_grant, project: project, issue: issue,
          start_phase: "coding", endpoint: "merge")
        grant.revoke!

        patch tenant_configuration_path, params: {
          tenant_setting: { features: { automation_phases: "0", test_feature_flag: "1" } }
        }

        expect(response).to redirect_to(edit_tenant_configuration_path)
        expect(account.tenant_setting.reload.features["automation_phases"]).to be(false)
        expect(FeatureFlags.enabled?(:automation_phases, project: project)).to be(false)
      end
    end

    it "rejects viewers" do
      viewer = create(:user, :viewer, account: account)
      sign_out user
      sign_in viewer

      patch tenant_configuration_path, params: { tenant_setting: { guardrails: { max_concurrent_runs: "2" } } }

      expect(response).to redirect_to(root_path)
    end
  end

  def tenant_configuration_params(api_key)
    {
      tenant_setting: {
        runner_preferences: runner_preferences(api_key),
        default_budgets: default_budgets,
        guardrails: guardrails,
        quality_thresholds: quality_thresholds,
        agent_settings: agent_settings,
        features: { test_feature_flag: "1" }
      },
      feature_flag_rollouts: {
        test_feature_flag: {
          percentage_of_actors: "25",
          percentage_of_time: "10"
        }
      },
      feature_flag_rollout_originals: {
        test_feature_flag: {
          percentage_of_actors: "0",
          percentage_of_time: "0"
        }
      }
    }
  end

  def runner_preferences(api_key)
    {
      api_key_ids: { anthropic: api_key.id },
      model_preferences: { claude: "claude-sonnet-4-5" }
    }
  end

  def default_budgets
    {
      monthly: {
        enabled: "1",
        limit_cents: "2500",
        alert_threshold_percent: "80",
        enforcement_mode: "hard_stop",
        grace_buffer_percent: "10"
      }
    }
  end

  def guardrails
    {
      max_concurrent_runs: "4",
      max_tokens_per_run: "100000",
      max_monthly_cost_cents: "2500"
    }
  end

  def quality_thresholds
    {
      enabled: "1",
      composite_score_threshold: "0.75",
      min_recent_runs: "3",
      lookback_window_hours: "24"
    }
  end

  def agent_settings
    {
      default_goal: "review",
      auto_continue: "1",
      marketplace_auto_attach_required: "1"
    }
  end

  def rollout_params(percentage_of_actors: "0", percentage_of_time: "0")
    {
      tenant_setting: { agent_settings: { default_goal: "review", auto_continue: "1", marketplace_auto_attach_required: "0" } },
      feature_flag_rollouts: {
        test_feature_flag: {
          percentage_of_actors: percentage_of_actors, percentage_of_time: percentage_of_time
        }
      },
      feature_flag_rollout_originals: {
        test_feature_flag: { percentage_of_actors: "0", percentage_of_time: "0" }
      }
    }
  end
end
