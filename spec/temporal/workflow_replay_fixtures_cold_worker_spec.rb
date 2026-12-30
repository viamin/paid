# frozen_string_literal: true

require "rails_helper"
require "json"
require "open3"
require "tmpdir"

# Cold-worker replay coverage for the evolution workflows. The in-process
# replay coverage in `spec/temporal/workflow_replay_fixtures_spec.rb` runs
# after `Rails.application.eager_load!`, so it cannot surface failures that
# only occur when a fresh worker process lazily resolves autoload-managed
# constants from the workflow thread. This spec boots a separate cold
# development-worker process (historical non-eager boot order) and asserts it replays the checked-in evolution histories cleanly.
RSpec.describe WorkflowReplayFixtures do
  def run_cold_worker_replay
    Dir.mktmpdir("paid-cold-worker-replay") do |directory|
      credentials = Pathname.new(directory).join("credentials.yml.enc")
      key_path = Pathname.new(directory).join("credentials.key")
      key = ActiveSupport::EncryptedFile.generate_key
      key_path.write(key)
      key_path.chmod(0o600)
      ActiveSupport::EncryptedFile.new(content_path: credentials, key_path: key_path,
        env_key: "PAID_COLD_WORKER_SPEC_KEY", raise_if_missing_key: true).write(
          { secret_key_base: SecureRandom.hex(64) }.to_yaml
        )
      preload = Pathname.new(directory).join("credentials.rb")
      preload.write(<<~RUBY)
        require #{Rails.root.join("config/application").to_s.inspect}
        Rails.application.config.credentials.content_path = Pathname.new(#{credentials.to_s.inspect})
        Rails.application.config.credentials.key_path = Pathname.new(#{key_path.to_s.inspect})
      RUBY
      Open3.capture3(
        {
          "CI" => nil,
          "RAILS_ENV" => "development",
          "RAILS_MASTER_KEY" => key,
          "RAILS_LOG_TO_STDOUT" => nil,
          "PAID_DEVELOPMENT_DATABASE" => ActiveRecord::Base.connection_db_config.database,
          "PGOPTIONS" => "-c default_transaction_read_only=on",
          "GOOD_JOB_BOOTSTRAP_ON_START" => "false",
          "GOOD_JOB_EXECUTION_MODE" => "external",
          "GOOD_JOB_ENABLE_CRON" => "false",
          "PAID_SKIP_DATABASE_RUNTIME_ROLE_GUARD" => "true"
        },
        "bundle", "exec", "ruby", "-r", preload.to_s, "scripts/temporal/replay_cold_worker.rb",
        chdir: Rails.root.to_s
      )
    end
  end

  # @spec TEMPORAL-ORCHESTRATION-023, PROMPT-EVOLUTION-006
  it "replays every evolution history from a cold development worker without lazy-load nondeterminism" do
    stdout, stderr, status = run_cold_worker_replay

    expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
    report = JSON.parse(stdout)

    expect(report).to include("environment" => "development", "eager_load" => false)
    expect(report.fetch("cold_before_workflows")).to include(
      "CoordinationPolicyEvolution" => true,
      "PromptEvolution" => true
    )
    expect(report.fetch("replays").keys).to match_array(%w[
      coordination_policy_evolution_workflow
      knowledge_evolution_workflow
      prompt_evolution_workflow
      strategy_evolution_workflow
      style_guide_evolution_workflow
    ])
    expect(report.fetch("replays").values).to all(be_nil)
  end
end
