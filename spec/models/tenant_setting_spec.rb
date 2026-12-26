# frozen_string_literal: true

require "rails_helper"

RSpec.describe TenantSetting do
  describe "label integration defaults" do
    it "does not let a write-enabled tenant default opt a new project into label writes" do # @spec LABEL-INTEGRATION-001
      account = create(:account)
      account.tenant_setting!.update!(default_label_integration_mode: "read_write")

      expect(Project.new(account:).tap(&:valid?).label_integration_mode).to eq("read_only")
    end

    it "preserves an explicit new-project label mode" do # @spec LABEL-INTEGRATION-001
      account = create(:account)

      expect(build(:project, account:, label_integration_mode: "read_write").tap(&:valid?).label_integration_mode)
        .to eq("read_write")
    end
  end

  describe "associations" do
    it { is_expected.to belong_to(:account) }
  end

  describe "legacy provider aliases" do
    it "exposes runner-named settings through legacy provider aliases" do
      setting = create(
        :tenant_setting,
        runner_preferences: { "model_preferences" => { "claude" => "sonnet" } },
        allowed_runner_keys: %w[claude cursor]
      )

      expect(setting.provider_preferences).to eq({ "model_preferences" => { "claude" => "sonnet" } })
      expect(setting.allowed_provider_keys).to eq(%w[claude cursor])
    end

    it "updates runner-named settings when legacy provider setters are used" do
      setting = build(:tenant_setting)

      setting.provider_preferences = { "api_key_ids" => { "anthropic" => "1" } }
      setting.allowed_provider_keys = %w[claude cursor]

      expect(setting.runner_preferences).to eq({ "api_key_ids" => { "anthropic" => "1" } })
      expect(setting.allowed_runner_keys).to eq(%w[claude cursor])
    end
  end

  describe "validations" do
    it { is_expected.to validate_numericality_of(:max_concurrent_runs).only_integer.is_greater_than_or_equal_to(1).is_less_than_or_equal_to(100) }
    it { is_expected.to validate_numericality_of(:max_projects).only_integer.is_greater_than_or_equal_to(1).is_less_than_or_equal_to(2_147_483_647) }
    it { is_expected.to validate_numericality_of(:max_users).only_integer.is_greater_than_or_equal_to(1).is_less_than_or_equal_to(2_147_483_647) }
    it { is_expected.to validate_numericality_of(:max_tokens_per_run).only_integer.is_greater_than_or_equal_to(1).is_less_than_or_equal_to(2_147_483_647) }

    it "allows nil max_monthly_cost_cents" do
      setting = build(:tenant_setting, max_monthly_cost_cents: nil)
      expect(setting).to be_valid
    end

    it "validates max_monthly_cost_cents when present" do
      setting = build(:tenant_setting, max_monthly_cost_cents: -1)
      expect(setting).not_to be_valid
    end

    it "validates features is a hash" do
      setting = build(:tenant_setting)
      setting.features = "not a hash"
      expect(setting).not_to be_valid
      expect(setting.errors[:features]).to include("must be a JSON object")
    end

    it "accepts valid features hash" do
      setting = build(:tenant_setting, features: { "beta_enabled" => true })
      expect(setting).to be_valid
    end

    it "validates queue_fairness_mode is supported" do
      setting = build(:tenant_setting, queue_fairness_mode: "typo")

      expect(setting).not_to be_valid
      expect(setting.errors[:queue_fairness_mode]).to include("is not included in the list")
    end

    it "validates the default agent goal" do
      setting = build(:tenant_setting, agent_settings: { "default_goal" => "typo" })

      expect(setting).not_to be_valid
      expect(setting.errors[:agent_settings]).to include("default_goal is unsupported")
    end

    # @spec LAYERED-VERIFY-012, LAYERED-VERIFY-013
    it "rejects layered verification goals as tenant defaults" do
      AgentRun::LAYERED_VERIFICATION_GOALS.each do |goal|
        setting = build(:tenant_setting, agent_settings: { "default_goal" => goal })

        expect(setting).not_to be_valid
        expect(setting.errors[:agent_settings]).to include("default_goal is unsupported")
      end
    end

    it "rejects a preferred host identifier that is not enabled for the account" do
      account = create(:account)
      create(:docker_host, account: account, identifier: "disabled-host", enabled: false)
      setting = build(:tenant_setting, account: account, preferred_docker_host_identifier: "disabled-host")

      expect(setting).not_to be_valid
      expect(setting.errors[:preferred_docker_host_identifier]).to include("must reference an enabled Docker host")
    end
  end

  describe "defaults" do
    # @spec CONTAINER-RUNTIME-089
    it "normalizes an API host preference without losing other runner settings" do
      account = create(:account)
      create(:docker_host, account: account, identifier: "remote")
      setting = create(:tenant_setting, account: account,
        runner_preferences: { "model_preferences" => { "claude" => "sonnet" } })

      allow(Containers.host_registry).to receive(:host).with("remote").and_return(Object.new)

      setting.update!(api_runner_docker_host_identifier: " remote ")

      expect(setting.reload.api_runner_docker_host_identifier).to eq("remote")
      expect(setting.runner_preferences.dig("model_preferences", "claude")).to eq("sonnet")
    end

    # @spec CONTAINER-RUNTIME-089
    it "rejects disabled and foreign API hosts" do
      account = create(:account)
      create(:docker_host, account: account, identifier: "disabled", enabled: false)
      create(:docker_host, identifier: "foreign")
      setting = build(:tenant_setting, account: account)

      allow(Containers.host_registry).to receive(:host).and_return(Object.new)

      %w[disabled foreign missing].each do |identifier|
        setting.api_runner_docker_host_identifier = identifier

        expect(setting).not_to be_valid
        expect(setting.errors[:api_runner_docker_host_identifier]).to include("must reference an enabled Docker host")
      end
    end

    # @spec CONTAINER-RUNTIME-089
    it "rejects an enabled account host absent from the runtime registry" do
      account = create(:account)
      create(:docker_host, account: account, identifier: "record-only")
      setting = build(:tenant_setting, account: account, api_runner_docker_host_identifier: "record-only")

      allow(Containers.host_registry).to receive(:host).with("record-only").and_return(nil)

      expect(setting).not_to be_valid
      expect(setting.errors[:api_runner_docker_host_identifier]).to include("must reference a configured runtime host")
    end

    it "reports malformed runner preferences as a validation error" do
      setting = build(:tenant_setting, account: create(:account), runner_preferences: "oops")

      expect { setting.valid? }.not_to raise_error
      expect(setting.errors[:runner_preferences]).to include("must be a JSON object")
    end

    # @spec CONTAINER-RUNTIME-089
    it "clears the API preference when its host is disabled without losing other preferences" do
      account = create(:account)
      host = create(:docker_host, account: account, identifier: "remote")

      allow(Containers.host_registry).to receive(:host).with("remote").and_return(Object.new)

      setting = create(:tenant_setting, account: account,
        api_runner_docker_host_identifier: "remote",
        runner_preferences: { "model_preferences" => { "claude" => "sonnet" } })

      host.disable!

      expect(setting.reload.api_runner_docker_host_identifier).to be_nil
      expect(setting.runner_preferences.dig("model_preferences", "claude")).to eq("sonnet")
    end

    it "has sensible defaults" do
      setting = described_class.new(account: create(:account))
      expect(setting.max_concurrent_runs).to eq(10)
      expect(setting.max_projects).to eq(50)
      expect(setting.max_users).to eq(25)
      expect(setting.max_tokens_per_run).to eq(10_000_000)
      expect(setting.max_monthly_cost_cents).to be_nil
      expect(setting.queue_fairness_mode).to eq("fair_share")
      expect(setting.allowed_runner_keys).to eq([])
      expect(setting.features).to eq({})
    end

    it "has empty configuration namespace defaults" do
      setting = described_class.new(account: create(:account))
      expect(setting.runner_preferences).to eq({})
      expect(setting.default_budgets).to eq({})
      expect(setting.guardrails).to eq({})
      expect(setting.quality_thresholds).to eq({})
      expect(setting.agent_settings).to eq({})
      expect(setting.worker_settings).to eq({})
      expect(setting.self_repo_full_name).to be_nil
    end
  end

  describe "#configuration" do
    it "returns effective tenant configuration namespaces" do
      setting = build(:tenant_setting,
        runner_preferences: { "model_preferences" => { "claude" => "sonnet" } },
        guardrails: { "max_concurrent_runs" => 5 },
        features: { "test_feature" => true })

      expect(setting.configuration["runner_preferences"]["model_preferences"]["claude"]).to eq("sonnet")
      expect(setting.configuration["guardrails"]["max_concurrent_runs"]).to eq(5)
      expect(setting.configuration["features"]["test_feature"]).to be(true)
    end
  end

  describe "#default_goal" do
    it "returns valid tenant goals" do
      setting = build(:tenant_setting, agent_settings: { "default_goal" => "review" })

      expect(setting.default_goal).to eq("review")
    end

    it "falls back when persisted tenant data has an unsupported goal" do
      setting = build(:tenant_setting)
      setting.agent_settings = { "default_goal" => "typo" }

      expect(setting.default_goal).to eq("create_pr")
    end

    # @spec LAYERED-VERIFY-012, LAYERED-VERIFY-013
    it "falls back when persisted tenant data has a layered verification goal" do
      setting = build(:tenant_setting)
      setting.agent_settings = { "default_goal" => "layered_verification_audit" }

      expect(setting.default_goal).to eq("create_pr")
    end
  end

  describe "#marketplace_auto_attach_required?" do
    it "reads the tenant-level marketplace auto-attach override from agent settings" do
      setting = build(:tenant_setting, agent_settings: { "marketplace_auto_attach_required" => true })

      expect(setting.marketplace_auto_attach_required?).to be(true)
    end

    it "falls back to false when the tenant does not require marketplace attachments" do
      setting = build(:tenant_setting)

      expect(setting.marketplace_auto_attach_required?).to be(false)
    end
  end

  describe "#chat_auto_resume_rate_limited" do
    # @spec CHAT-API-017
    it "defaults to true" do
      setting = build(:tenant_setting)

      expect(setting.chat_auto_resume_rate_limited).to be(true)
    end

    it "reflects an explicit opt-out via chat_settings" do
      setting = build(:tenant_setting, features: { "chat_settings" => { "chat_auto_resume_rate_limited" => false } })

      expect(setting.chat_auto_resume_rate_limited).to be(false)
    end

    it "normalizes truthy/falsy strings when set through chat_settings=" do
      setting = build(:tenant_setting)

      setting.chat_settings = { "chat_auto_resume_rate_limited" => "0" }

      expect(setting.chat_auto_resume_rate_limited).to be(false)
    end
  end

  describe "queue fairness mode" do
    it "treats fair_share as the default resolved mode" do
      setting = build(:tenant_setting, queue_fairness_mode: nil)

      expect(setting.resolved_queue_fairness_mode).to eq("fair_share")
      expect(setting.fair_share_queue?).to be(true)
      expect(setting.strict_priority_queue?).to be(false)
    end

    it "detects strict_priority mode" do
      setting = build(:tenant_setting, queue_fairness_mode: "strict_priority")

      expect(setting.resolved_queue_fairness_mode).to eq("strict_priority")
      expect(setting.fair_share_queue?).to be(false)
      expect(setting.strict_priority_queue?).to be(true)
    end
  end

  describe "#default_cost_budget_attributes" do
    it "returns enabled tenant budget defaults" do
      setting = build(:tenant_setting, default_budgets: {
        "daily" => {
          "enabled" => true,
          "limit_cents" => 1_000,
          "alert_threshold_percent" => 75,
          "enforcement_mode" => "hard_stop",
          "grace_buffer_percent" => 10
        }
      })

      expect(setting.default_cost_budget_attributes).to contain_exactly(
        hash_including(
          "budget_type" => "daily",
          "limit_cents" => 1_000,
          "alert_threshold_percent" => 75,
          "enforcement_mode" => "hard_stop",
          "grace_buffer_percent" => 10
        )
      )
    end
  end

  describe "#auto_pick_skip_labels_csv" do
    it "returns labels as a comma-separated string" do
      setting = build(:tenant_setting, auto_pick_skip_labels: %w[planning research])

      expect(setting.auto_pick_skip_labels_csv).to eq("planning, research")
    end

    it "returns an empty string when labels are not configured" do
      setting = build(:tenant_setting, auto_pick_skip_labels: nil)

      expect(setting.auto_pick_skip_labels_csv).to eq("")
    end
  end

  describe "#auto_pick_skip_labels_csv=" do
    it "parses comma-separated labels into a deduplicated array" do
      setting = build(:tenant_setting)
      setting.auto_pick_skip_labels_csv = " planning, research, planning "

      expect(setting.auto_pick_skip_labels).to eq(%w[planning research])
    end

    it "normalizes labels to lowercase before deduplicating" do
      setting = build(:tenant_setting)
      setting.auto_pick_skip_labels_csv = " Planning, research, PLANNING "

      expect(setting.auto_pick_skip_labels).to eq(%w[planning research])
    end

    it "allows configuring an empty skip-label list" do
      setting = build(:tenant_setting)
      setting.auto_pick_skip_labels_csv = ""

      expect(setting.auto_pick_skip_labels).to eq([])
    end
  end

  describe "#provider_api_key_for" do
    it "resolves API keys owned by account users" do
      account = create(:account)
      user = create(:user, account: account)
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")
      setting = create(:tenant_setting, account: account,
        runner_preferences: { "api_key_ids" => { "anthropic" => api_key.id } })

      expect(setting.provider_api_key_for("anthropic")).to eq(api_key)
    end
  end

  describe "worker_settings" do
    it "returns defaults when no worker_settings configured" do
      setting = build(:tenant_setting)
      expect(setting.effective_worker_settings).to eq(TenantSetting::DEFAULT_WORKER_SETTINGS)
    end

    it "merges stored values over defaults" do
      setting = build(:tenant_setting, worker_settings: { "temporal_workflow_slots" => 30 })
      expect(setting.effective_worker_settings["temporal_workflow_slots"]).to eq(30)
      expect(setting.effective_worker_settings["temporal_activity_slots"]).to eq(4)
    end

    it "validates integer keys are between 1 and 100" do
      setting = build(:tenant_setting, worker_settings: { "temporal_workflow_slots" => 0 })
      expect(setting).not_to be_valid
      expect(setting.errors[:worker_settings]).to include(include('must be an integer between 1 and 100'))
    end

    it "validates integer keys do not exceed 100" do
      setting = build(:tenant_setting, worker_settings: { "temporal_activity_slots" => 101 })
      expect(setting).not_to be_valid
    end

    it "validates good_job_queues format" do
      setting = build(:tenant_setting, worker_settings: { "good_job_queues" => "invalid" })
      expect(setting).not_to be_valid
      expect(setting.errors[:worker_settings]).to include(include('good_job_queues must match format'))
    end

    it "accepts valid good_job_queues" do
      setting = build(:tenant_setting, worker_settings: { "good_job_queues" => "default:3;maintenance:2" })
      expect(setting).to be_valid
    end

    it "accepts numeric latency queue names" do # @spec RAILS-CONTROL-PLANE-046
      setting = build(:tenant_setting, worker_settings: { "good_job_queues" => "within_5_seconds:1;within_30_seconds:2" })
      expect(setting).to be_valid
    end

    it "serves the platform-required queue for a stored allocation that predates it" do
      setting = build(:tenant_setting, worker_settings: { "good_job_queues" => "default:3;maintenance:2" })

      expect(setting.effective_worker_settings["good_job_queues"])
        .to eq("within_30_seconds:2;within_5_minutes:2;within_5_seconds:1;within_1_hour:1;shadow_evaluation:1")
    end

    it "persists the platform-required queue when a stored allocation predates it" do
      setting = create(:tenant_setting, worker_settings: { "good_job_queues" => "default:3;maintenance:2" })

      expect(setting.reload.worker_settings["good_job_queues"])
        .to eq("within_30_seconds:2;within_5_minutes:2;within_5_seconds:1;within_1_hour:1;shadow_evaluation:1")
    end

    it "normalizes integer values from string input" do
      setting = build(:tenant_setting, worker_settings: { "temporal_workflow_slots" => "25" })
      setting.valid?
      expect(setting.worker_settings["temporal_workflow_slots"]).to eq(25)
    end

    it "provides accessor for individual settings" do
      setting = build(:tenant_setting, worker_settings: { "temporal_workflow_slots" => 30 })
      expect(setting.worker_setting("temporal_workflow_slots")).to eq(30)
    end

    it "returns default for unconfigured individual settings" do
      setting = build(:tenant_setting)
      expect(setting.worker_setting("temporal_workflow_slots")).to eq(20)
    end
  end

  describe "self_repo_full_name" do
    it "accepts valid owner/repo format" do
      setting = build(:tenant_setting, self_repo_full_name: "owner/repo")
      expect(setting).to be_valid
    end

    it "accepts nil" do
      setting = build(:tenant_setting, self_repo_full_name: nil)
      expect(setting).to be_valid
    end

    it "rejects invalid format" do
      setting = build(:tenant_setting, self_repo_full_name: "not-a-repo-format")
      expect(setting).not_to be_valid
      expect(setting.errors[:self_repo_full_name]).to include(include('must be in owner/repo format'))
    end
  end

  describe "deployment assurance" do
    let(:legacy_deployment_assurance) do
      {
        "deployment_model" => "air_gapped",
        "network_boundary" => "offline",
        "reference_architecture" => "offline_promotion",
        "disaster_recovery" => {
          "backup_cadence" => "daily",
          "rpo_hours" => 24,
          "rto_hours" => 8
        },
        "customer_managed_keys" => {
          "rotation_interval_days" => 90
        },
        "secret_rotation" => {
          "interval_days" => 90
        }
      }
    end

    it "merges the Phase 8.1 deployment defaults" do
      setting = build(:tenant_setting)

      expect(setting.deployment_assurance_configuration).to include(
        "deployment_model" => "managed_cloud",
        "tenant_isolation" => "multi_tenant_rls",
        "network_boundary" => "paid_managed",
        "reference_architecture" => "managed_control_plane"
      )
      expect(setting.deployment_assurance_configuration.dig("release_management", "upgrade_channel")).to eq("stable")
      expect(setting.deployment_assurance_configuration.dig("release_management", "support_window_days")).to eq(30)
    end

    it "normalizes nested deployment assurance integers" do
      setting = build(:tenant_setting)

      setting.deployment_assurance_configuration = {
        "release_management" => { "support_window_days" => "60" },
        "disaster_recovery" => { "reference_stack_last_validated_at" => Date.current.iso8601 },
        "customer_managed_keys" => { "enabled" => "1", "rotation_interval_days" => "45" }
      }

      expect(setting.deployment_assurance_configuration.dig("release_management", "support_window_days")).to eq(60)
      expect(setting.deployment_assurance_configuration.dig("customer_managed_keys", "enabled")).to be(true)
      expect(setting.deployment_assurance_configuration.dig("customer_managed_keys", "rotation_interval_days")).to eq(45)
    end

    it "accepts legacy deployment assurance payloads while stored records are upgraded" do
      setting = build(
        :tenant_setting,
        features: {
          "deployment_assurance" => legacy_deployment_assurance
        }
      )

      expect(setting).to be_valid
    end

    it "rejects unsupported deployment model policy values" do
      setting = build(:tenant_setting)
      setting.deployment_assurance_configuration = {
        "deployment_model" => "public_cloud",
        "tenant_isolation" => "shared",
        "release_management" => { "upgrade_channel" => "rapid", "support_window_days" => 0 }
      }

      expect(setting).not_to be_valid
      expect(setting.errors[:features]).to include(include('deployment_assurance.deployment_model'))
      expect(setting.errors[:features]).to include(include('deployment_assurance.tenant_isolation'))
      expect(setting.errors[:features]).to include(include('deployment_assurance.release_management.upgrade_channel'))
      expect(setting.errors[:features]).to include(include('deployment_assurance.release_management.support_window_days'))
    end
  end

  describe ".resolve_worker_setting" do
    # @spec RAILS-CONTROL-PLANE-051
    it "reads shared startup settings under RLS and restores the unscoped caller" do
      account = Account.order(:id).first || create(:account)
      create(:tenant_setting, account: account, worker_settings: { "good_job_max_threads" => 7 })

      TenantContext.with(nil) do
        expect(described_class.resolve_worker_setting("good_job_max_threads",
          env_key: "GOOD_JOB_MAX_THREADS", env: { "GOOD_JOB_MAX_THREADS" => "6" }, default: 7)).to eq(7)
        expect(Current.account).to be_nil
        expect(TenantContext.bypass_enabled?).to be(false)
      end
    end

    # @spec RAILS-CONTROL-PLANE-051
    it "keeps tenant-specific settings instead of selecting the bootstrap account" do
      first = create(:account)
      second = create(:account)
      create(:tenant_setting, account: first, worker_settings: { "good_job_max_threads" => 7 })
      create(:tenant_setting, account: second, worker_settings: { "good_job_max_threads" => 9 })

      TenantContext.with(second) do
        expect(described_class.resolve_worker_setting("good_job_max_threads",
          env_key: "GOOD_JOB_MAX_THREADS", env: {}, default: 7)).to eq(9)
        expect(Current.account).to eq(second)
      end
    end

    it "returns ENV value when no DB setting exists" do
      result = described_class.resolve_worker_setting(
        "temporal_workflow_slots",
        env_key: "TEMPORAL_WORKFLOW_SLOTS",
        env: { "TEMPORAL_WORKFLOW_SLOTS" => "30" },
        default: 20
      )
      expect(result).to eq(30)
    end

    it "returns default when no DB or ENV setting" do
      result = described_class.resolve_worker_setting(
        "temporal_workflow_slots",
        env_key: "TEMPORAL_WORKFLOW_SLOTS",
        env: {},
        default: 20
      )
      expect(result).to eq(20)
    end

    it "returns DB value when present" do
      account = create(:account)
      create(:tenant_setting, account: account, worker_settings: { "temporal_workflow_slots" => 50 })

      result = TenantContext.with(account) do
        described_class.resolve_worker_setting(
          "temporal_workflow_slots",
          env_key: "TEMPORAL_WORKFLOW_SLOTS",
          env: { "TEMPORAL_WORKFLOW_SLOTS" => "30" },
          default: 20
        )
      end
      expect(result).to eq(50)
    end

    it "handles good_job_queues as string" do
      result = described_class.resolve_worker_setting(
        "good_job_queues",
        env_key: "GOOD_JOB_QUEUES",
        env: { "GOOD_JOB_QUEUES" => "default:5;maintenance:3" },
        default: "default:3;maintenance:2"
      )
      expect(result).to eq("within_30_seconds:4;within_5_minutes:3;within_5_seconds:1;within_1_hour:1;shadow_evaluation:1")
    end

    it "serves the platform-required queue when the stored allocation predates it" do
      account = create(:account)
      create(:tenant_setting, account: account,
        worker_settings: { "good_job_queues" => "default:3;maintenance:2" })

      result = TenantContext.with(account) do
        described_class.resolve_worker_setting(
          "good_job_queues",
          env_key: "GOOD_JOB_QUEUES",
          env: { "GOOD_JOB_QUEUES" => "default:5;maintenance:3" },
          default: "default:3;maintenance:2"
        )
      end

      expect(result).to eq("within_30_seconds:2;within_5_minutes:2;within_5_seconds:1;within_1_hour:1;shadow_evaluation:1")
    end
  end
end
