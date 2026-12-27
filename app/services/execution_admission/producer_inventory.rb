# frozen_string_literal: true

module ExecutionAdmission
  # The strict-activation preflight is deliberately read-only. It reports the
  # current migration boundary; it does not enable the rollout flag or alter a
  # producer's existing authority.
  # @spec EXECUTION-ADMISSION-010
  class ProducerInventory
    Entry = Data.define(:key, :owner, :paths, :implementation, :source_verification,
      :operating_verification, :availability)

    def self.current
      new(entries: ENTRIES)
    end

    attr_reader :entries

    def initialize(entries:, root: Rails.root)
      @entries = entries
      @root = Pathname.new(root)
    end

    def fetch(key)
      @entries.find { it.key == key } || raise(KeyError, "Unknown execution producer: #{key}")
    end

    def unresolved
      @entries.select { it.availability != :registered }
    end

    def registered_paths
      @entries.flat_map(&:paths).uniq
    end

    def source_drift
      registered_paths.reject { |path| @root.join(path).exist? }
    end

    def strict_activation_available?
      source_drift.empty? && @entries.all? do |entry|
        entry.availability == :registered && entry.operating_verification == :operating_verified
      end
    end

    ENTRIES = [
      Entry.new(key: :agent_run_and_native_execution, owner: "#6274", paths: %w[
        app/jobs/process_run_queue_job.rb app/models/agent_run.rb
        app/services/execution_runners/local_docker_runner.rb
        app/services/technical_prerequisites/execution_admission.rb
      ], implementation: :unknown, source_verification: :source_tested, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :review_dependency_images, owner: "#6152", paths: %w[
        app/jobs/build_review_dependency_image_job.rb app/services/execution_admission/admit_image.rb
        app/services/execution_admission/image_permit.rb app/services/review_dependency_images/build.rb
        app/services/review_dependency_images/prepare.rb
      ], implementation: :implemented, source_verification: :source_tested, operating_verification: :not_run, availability: :registered),
      Entry.new(key: :chat_workspace_and_text, owner: "#6274", paths: %w[
        app/jobs/chat_sessions/process_message_job.rb app/jobs/chat_sessions/provision_container_job.rb
        app/services/chat_sessions/provision_workspace.rb app/services/containers/provision_for_chat.rb
        app/services/containers/standalone_text_executor.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :knowledge_and_embedding, owner: "#6274", paths: %w[
        app/services/knowledge/analysis_runner.rb app/services/knowledge/containerized_runner.rb
        app/services/knowledge/embedding_runner.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :preview_browser_and_mcp, owner: "#6274", paths: %w[
        app/services/agent_runs/verification.rb app/services/containers/mcp_provisioner.rb
        app/services/containers/provision.rb app/services/previews/provision.rb
        app/services/screenshots/container_capture.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :shared_services, owner: "#6274", paths: %w[
        app/services/containers/service_provisioner.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :warm_pools, owner: "#6274", paths: %w[
        app/services/containers/pool_manager.rb app/services/containers/provision.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :credential_and_login_helpers, owner: "#6274", paths: %w[
        app/jobs/claude_credential_keep_warm_job.rb app/services/claude_login_sessions/interactive_login.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :host_and_sdk_probes, owner: "#6274", paths: %w[
        app/services/docker_hosts/setup_action_runner.rb app/services/sdk_build_environments/metadata_probe.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :paid_cli_build_publication_and_daemon, owner: "#6274", paths: %w[
        scripts/build-agent-image.sh scripts/test-agent-image.sh scripts/test-agent-provider-contracts.sh
        scripts/test-agent-runner-contracts.sh scripts/test-paid-journey-launch-contract.sh
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :backend_create_and_start, owner: "#6274", paths: %w[
        app/services/containers/backends/base.rb app/services/containers/backends/local_docker.rb
        app/services/containers/backends/remote_docker.rb app/services/containers/backends/swarm.rb
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable),
      Entry.new(key: :bootstrap_control_and_external_providers, owner: "#6274", paths: %w[
        app/jobs/reconcile_image_executions_job.rb bin/setup
      ], implementation: :unknown, source_verification: :not_run, operating_verification: :not_run, availability: :unavailable)
    ].freeze
  end
end
