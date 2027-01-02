# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

# @spec PROMPT-EVOLUTION-003, RUNNER-FALLBACK-001, RUNNER-FALLBACK-002, RUNNER-FALLBACK-011, RUNNER-FALLBACK-012
RSpec.describe Activities::RunAgentActivity do
  include_context "with stable agent execution project"

  let(:activity) { described_class.new }
  let(:issue) { create(:issue, project: project) }
  let(:agent_run) { create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project, issue: issue, container_id: "abc123") }
  let(:container_service) { instance_double(Containers::Provision) }
  let(:git_ops) { instance_double(Containers::GitOperations) }
  let(:exec_success) { Containers::Provision::Result.success(stdout: "Done", stderr: "", exit_code: 0) }
  let(:exec_failure) { Containers::Provision::Result.failure(error: "exit 1", stdout: "", stderr: "error", exit_code: 1) }

  before_all do
    TenantContext.with_system_access do
      project.update!(primary_language: "Ruby")
      user.settings.update!(fallback_enabled: false)
    end
  end

  before do
    allow(AgentRuns::VerificationResultRecorder).to receive(:call)
    # The run's admission guard locks and reloads the project, which reloads
    # its token association too. Stub the external boundary rather than the
    # discarded cached association.
    comments_url = %r{\Ahttps://api\.github\.com/repos/.+/issues/\d+/comments(?:\?.*)?\z}
    stub_request(:get, comments_url)
      .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

    allow(container_service).to receive_messages(
      cleanup: nil,
      container_running?: true,
      oom_exit_diagnostics: {},
      container: nil,
      heartbeat_host_path: "/tmp/paid-heartbeat-test/.paid-heartbeat"
    )
    allow(git_ops).to receive_messages(
      write_co_author_trailer: nil,
      clone_and_restore_branch: nil,
      install_artifact_excludes: nil,
      install_git_hooks: nil,
      install_co_author_hook: nil
    )
    allow(git_ops).to receive(:with_preserved_dependency_locks).and_yield

    # Fallback reprovisioning reaches AgentRun#provision_container, which
    # derives and persists execution authority grants (RDR-058) before
    # provisioning. The derivation inspects Docker config mounts via
    # Containers::Provision.networking_policy_for, so it needs a stubbed
    # policy like every other spec exercising provision_container.
    allow(Containers::Provision).to receive(:networking_policy_for)
      .and_return(ExecutionRunners::NetworkingPolicy.proxy_restricted)

    # By default, skip the runner preflight so tests that don't care
    # about preflight behaviour aren't affected by the smoke exec call.
    # Tests that verify preflight paths override this stub.
    allow(activity).to receive(:run_runner_preflight!)

    # Stub rtk init so existing execute-call counts aren't affected.
    allow(Containers::TokenOptimization).to receive(:rtk_init_for_runner)
    # Stub LID coherence check so tests that don't explicitly test it
    # aren't affected by the extra container-service call.
    allow(activity).to receive(:run_lid_coherence_check)
  end

  before(:each, :container_execution) do
    allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)
    allow(Containers::Provision).to receive(:reconnect)
      .with(hash_including(agent_run: agent_run, container_id: "abc123"))
      .and_return(container_service)
    allow(Containers::GitOperations).to receive(:new)
      .with(container_service: container_service, agent_run: agent_run)
      .and_return(git_ops)
  end

  def create_ab_test_assignment(slug:, agent_run:, variant_template:, status: "running")
    prompt = create(:prompt, :for_project, project: project, slug: slug)
    control_version = prompt.create_version!(template: "control {{base_prompt}}")
    variant_version = prompt.create_version!(template: variant_template)
    ab_test = create(:ab_test, prompt: prompt, control_version: control_version,
      status: status, started_at: Time.current)
    create(:ab_test_variant, ab_test: ab_test, prompt_version: control_version, is_control: true)
    variant = create(:ab_test_variant, ab_test: ab_test, prompt_version: variant_version)
    create(:ab_test_assignment, ab_test: ab_test, ab_test_variant: variant, agent_run: agent_run)

    variant_version
  end

  def expected_kilocode_model_config
    {
      "anthropic" => {
        "options" => {
          "apiKey" => "{env:ANTHROPIC_API_KEY}",
          "baseURL" => "https://api.anthropic.com"
        },
        "models" => {
          "claude-sonnet-4-20250514" => {
            "name" => "claude-sonnet-4-20250514",
            "id" => "claude-sonnet-4-20250514",
            "tool_call" => true
          }
        }
      }
    }
  end

  def create_running_ab_test(slug:)
    prompt = create(:prompt, :for_project, project: project, slug: slug)
    control_version = prompt.create_version!(template: "control {{base_prompt}} {{repo}}")
    variant_version = prompt.create_version!(template: "variant {{base_prompt}} {{repo}}")
    ab_test = create(:ab_test, prompt: prompt, control_version: control_version,
      status: "running", started_at: Time.current)
    create(:ab_test_variant, ab_test: ab_test, prompt_version: control_version, is_control: true)
    create(:ab_test_variant, ab_test: ab_test, prompt_version: variant_version)

    ab_test
  end

  def create_opencode_provider_for(user)
    api_key = create(:provider_api_key, user: user, api_service_type: "openrouter")
    create(:provider, :api_key,
      user: user,
      provider_key: "opencode",
      provider_api_key: api_key,
      config: {
        "opencode" => {
          "model" => "moonshotai/kimi-k2",
          "api_provider" => "openrouter"
        }
      })
  end

  def create_kilocode_provider_for(user)
    api_key = create(:provider_api_key, user: user, api_service_type: "openrouter")
    create(:provider, :api_key,
      user: user,
      provider_key: "kilocode",
      provider_api_key: api_key,
      config: {
        "kilocode" => {
          "model" => "moonshotai/kimi-k2",
          "api_provider" => "openrouter"
        }
      })
  end

  def create_runner_backed_agent_run(project:, runner:)
    create(
      :agent_run,
      :with_git_context, base_commit_sha: "pre_agent_sha_abc123",
      project: project,
      issue: create(:issue, project: project),
      runner: runner,
      container_id: "abc123"
    )
  end

  def expect_all_runners_exhausted(activity:, agent_run:, error_type: "AllRunnersExhausted")
    allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)

    expect {
      activity.execute(agent_run_id: agent_run.id)
    }.to raise_error(Temporalio::Error::ApplicationError) { |error|
      expect(error.type).to eq(error_type)
      expect(error.non_retryable).to be(true)
    }
  end

  def expect_heartbeat_setup_diagnosis(attempt)
    expect(attempt.fetch("diagnostics")).to include(
      "startup_diagnosis" => "heartbeat_setup_unreadable",
      "timeout_type" => "startup",
      "output_received" => false
    )
  end

  def expected_session_limit_reset
    reset_at = Time.now.utc.change(hour: 6, min: 10)
    reset_at += 1.day if reset_at <= Time.now.utc
    reset_at
  end

  # @spec TEMPORAL-ORCHESTRATION-019 TEMPORAL-ORCHESTRATION-034
  it "rejects a terminal run before starting agent execution" do
    agent_run.update!(status: "failed", error_message: "newer terminal failure")

    expect(activity).not_to receive(:run_agent_with_runner)

    expect {
      activity.execute(agent_run_id: agent_run.id)
    }.to raise_error(Temporalio::Error::ApplicationError) { |error|
      expect(error.type).to eq("RunAgentAdmissionSuperseded")
      expect(error.non_retryable).to be(true)
    }

    expect(agent_run.reload).to have_attributes(status: "failed", error_message: "newer terminal failure")
  end

  def trip_runner_circuit_with_preflight_timeouts(activity:, project:, runner:, attempts: 3)
    attempts.times do
      timed_out_run = create_runner_backed_agent_run(project: project, runner: runner)
      expect_all_runners_exhausted(activity: activity, agent_run: timed_out_run)
    end
  end

  def create_open_runner_state(user:, runner:, opened_at:, failure_count: 3)
    create(
      :runner_state,
      user: user,
      runner_name: runner.state_key,
      circuit_state: "open",
      failure_count: failure_count,
      circuit_opened_at: opened_at
    )
  end

  def recording_harness_preflight_provider
    Class.new do
      attr_reader :preflight_calls

      def initialize
        @preflight_calls = []
      end

      def preflight_check(env:, timeout:)
        @preflight_calls << { env: env, timeout: timeout }
        { healthy: true }
      end
    end.new
  end

  def allow_successful_agent_execution
    allow(container_service).to receive(:execute).and_return(exec_success)
    allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
    allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
  end

  def failed_execution_with_output(result)
    Containers::Provision::Result.failure(
      error: "exit 1", stdout: result[:stdout], stderr: "execution failed", exit_code: 1
    )
  end

  def stub_minimax_token_plan_preflight(minimax_runner:, reset_at:)
    allow(activity).to receive(:run_harness_preflight!).and_call_original
    allow(activity).to receive(:preflight_provider_instance).and_wrap_original do |original, command_context|
      next original.call(command_context) unless minimax_runner.matches_identifier?(command_context.runner_candidate)

      harness_provider = original.call(command_context)
      expect(harness_provider).to be_a(AgentHarness::Providers::Opencode)
      allow(harness_provider).to receive(:preflight_check).with(
        env: kind_of(Hash),
        timeout: described_class::PREFLIGHT_TIMEOUT_SECONDS,
        provider_runtime: have_attributes(api_provider: "minimax", model: "minimax/MiniMax-M3")
      ).and_return(
        { healthy: false, reason: "MiniMax Token Plan rate limit reached", error_category: :rate_limited, reset_at: reset_at,
          diagnostics: { http_status: 429, retryable: true, retry_after_seconds: 30, code: "rate_limited", stage: "request" } }
      )
      harness_provider
    end
  end

  def expect_minimax_rate_limited_fallback(agent_run:, minimax_runner:, fallback:, reset_at:)
    expect(agent_run.reload.runners_attempted).to include(
      include("runner" => minimax_runner.routing_key, "error_type" => "rate_limited",
        "request_model_id" => "minimax/MiniMax-M3",
        "diagnostics" => {
          "error_category" => "rate_limited", "http_status" => 429, "retryable" => true,
          "retry_after_seconds" => 30, "code" => "rate_limited", "provider_stage" => "request",
          "diagnostics_status" => "available", "limit_kind" => "subscription_usage"
        })
    )
    expect(agent_run.runners_attempted).to include(include("success" => true, "runner" => fallback.runner_key))
    state = user.runner_states.find_by!(runner_name: minimax_runner.state_key)
    expect(state.rate_limited_until).to eq(reset_at)
    expect(state.rate_limit_kind).to eq("subscription_usage")
  end

  def run_smoke_preflight(activity:, agent_run:, container_service:, provider:, user:)
    command_context = Activities::RunAgentActivity::CommandContext.new(
      runner_candidate: provider,
      runner: provider.runner_key,
      user: user
    )

    allow(activity).to receive(:run_runner_preflight!).and_call_original
    allow(activity).to receive_messages(
      preflight_provider_instance: nil,
      build_command: %w[echo ok],
      command_env_for: {},
      command_preparation_for: nil
    )

    activity.send(:run_runner_preflight!,
      agent_run: agent_run,
      execution_environment: container_service,
      command_context: command_context,
      runner: provider.runner_key,
      execution_env: {},
      provider_runtime: nil)
  end

  def sigkill_preflight_failure(stderr: "> build · MiniMax-M3", container_running: true)
    Containers::Provision::Result.failure(
      error: "exit 137",
      stdout: "",
      stderr: stderr,
      exit_code: 137,
      oom_killed: false,
      memory_limit_bytes: 4 * 1024 * 1024 * 1024,
      container_running: container_running
    )
  end

  def oom_preflight_failure(stderr: "> build · MiniMax-M3")
    Containers::Provision::Result.failure(
      error: "exit 137",
      stdout: "",
      stderr: stderr,
      exit_code: 137,
      oom_killed: true,
      memory_limit_bytes: 4 * 1024 * 1024 * 1024,
      container_running: false
    )
  end

  def wal_checkpoint_preflight_failure
    Containers::Provision::Result.failure(
      error: "exit 1",
      stdout: "",
      stderr: "\e[91m\e[1mError: \e[0mUnexpected error\n\nFailed query: PRAGMA wal_checkpoint(PASSIVE)\nparams: ",
      exit_code: 1
    )
  end

  describe "#with_periodic_heartbeat" do
    let(:mock_context) { instance_double(Temporalio::Activity::Context) }
    let(:heartbeat_handle) { instance_double(Temporalio::Client::AsyncActivityHandle, heartbeat: nil) }
    let(:logger) { instance_double(ActiveSupport::Logger, info: nil, warn: nil) }

    def heartbeat_error
      Temporalio::Error::RPCError.new("heartbeat RPC unavailable", code: 14, raw_grpc_status: nil)
    end

    before do
      activity_info = instance_double(Temporalio::Activity::Info, task_token: "activity-task-token")
      temporal_client = instance_double(Temporalio::Client, async_activity_handle: heartbeat_handle)
      allow(mock_context).to receive(:info).and_return(activity_info)
      allow(mock_context).to receive(:heartbeat)
      allow(Paid).to receive(:temporal_worker_client).and_return(temporal_client)
      allow(activity).to receive(:logger).and_return(logger)
    end

    it "yields the block and returns its result" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      result = activity.send(:with_periodic_heartbeat, "test", interval: 0.01) { 42 }

      expect(result).to eq(42)
    end

    it "emits heartbeats while the block is running" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      activity.send(:with_periodic_heartbeat, "test", interval: 0.05) do
        sleep 0.15
        :done
      end

      expect(mock_context).to have_received(:heartbeat).with("test").at_least(:once)
    end

    %w[preflight post_run_bookkeeping].each do |stage|
      # @spec TEMPORAL-ORCHESTRATION-034 RUNNER-FALLBACK-019
      it "retains #{stage} heartbeat evidence without scanning main output" do
        allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
        provider = Queue.new
        allow(heartbeat_handle).to receive(:heartbeat) { provider << :complete }
        expect(activity).not_to receive(:check_infinite_loop!)

        expect(
          activity.send(:with_periodic_heartbeat, stage, interval: 0.01, agent_run: agent_run) { provider.pop }
        ).to eq(:complete)
        expect(heartbeat_handle).to have_received(:heartbeat).with(stage,
          rpc_options: have_attributes(timeout: described_class::HEARTBEAT_RPC_TIMEOUT))
      end
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "records one secret-free stage observation after server-acknowledged heartbeat delivery" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      provider = Queue.new
      allow(heartbeat_handle).to receive(:heartbeat) { provider << :complete }

      expect(
        activity.send(:with_periodic_heartbeat, "executing", interval: 0.01, agent_run: agent_run) { provider.pop }
      ).to eq(:complete)

      expect(logger).to have_received(:info).once.with(
        message: "agent_execution.heartbeat_submission_started",
        agent_run_id: agent_run.id,
        stage: "executing"
      )
      expect(logger).to have_received(:info).once.with(
        message: "agent_execution.heartbeat_delivered",
        agent_run_id: agent_run.id,
        stage: "executing"
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "stops the running execution and surfaces a heartbeat delivery failure" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      allow(heartbeat_handle).to receive(:heartbeat).and_raise(heartbeat_error)
      blocked_provider = Queue.new
      cancellation = instance_double(Proc, call: nil)

      expect {
        activity.send(
          :with_periodic_heartbeat,
          "executing",
          interval: 0.01,
          on_heartbeat_failure: cancellation
        ) { blocked_provider.pop }
      }.to raise_error(Temporalio::Error::RPCError, "heartbeat RPC unavailable")

      expect(cancellation).to have_received(:call)
      expect(logger).to have_received(:warn).with(
        hash_including(
          message: "agent_execution.heartbeat_delivery_failed",
          stage: "executing",
          error_class: "Temporalio::Error::RPCError"
        )
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "emits the activity heartbeat before a deadline-bounded server heartbeat" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      provider = Queue.new
      heartbeat_order = []
      allow(mock_context).to receive(:heartbeat) { heartbeat_order << :context }
      allow(heartbeat_handle).to receive(:heartbeat) do |*, rpc_options:|
        heartbeat_order << :server
        expect(rpc_options.timeout).to eq(described_class::HEARTBEAT_RPC_TIMEOUT)
        provider << :complete
      end

      activity.send(:with_periodic_heartbeat, "executing", interval: 0.01) { provider.pop }

      expect(heartbeat_order).to eq(%i[context server])
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "ignores an infinite-loop check error after a successful heartbeat" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      provider = Queue.new
      allow(heartbeat_handle).to receive(:heartbeat) { provider << :complete }
      allow(activity).to receive(:check_infinite_loop!).and_raise(ActiveRecord::ConnectionNotEstablished)
      heartbeat_run = instance_double(AgentRun, id: 42)

      expect(
        activity.send(:with_periodic_heartbeat, "executing", interval: 0.01, agent_run: heartbeat_run) { provider.pop }
      ).to eq(:complete)

      expect(logger).not_to have_received(:warn).with(
        hash_including(message: "agent_execution.heartbeat_delivery_failed")
      )
    end

    it "propagates exceptions from the block with original backtrace" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      expect {
        activity.send(:with_periodic_heartbeat, "test", interval: 0.01) do
          raise ArgumentError, "boom"
        end
      }.to raise_error(ArgumentError, "boom") { |e|
        # Thread#value preserves the original backtrace from inside the
        # worker thread rather than replacing it with this call site.
        expect(e.backtrace.first).to include("run_agent_activity_spec.rb")
      }
    end

    it "does not report expected worker exceptions to stderr" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      expect {
        expect {
          activity.send(:with_periodic_heartbeat, "test", interval: 0.01) do
            raise ArgumentError, "boom"
          end
        }.to raise_error(ArgumentError, "boom")
      }.not_to output(/terminated with exception/).to_stderr
    end

    it "yields without heartbeating when outside activity context" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(nil)

      result = activity.send(:with_periodic_heartbeat, "test") { 99 }

      expect(result).to eq(99)
    end

    it "re-raises CanceledError from heartbeat" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      allow(mock_context).to receive(:heartbeat).and_raise(Temporalio::Error::CanceledError, "canceled")
      provider = Queue.new
      cancellation = -> { provider << :stopped }
      expect(cancellation).to receive(:call).and_call_original

      expect {
        activity.send(
          :with_periodic_heartbeat,
          "test",
          interval: 0.01,
          on_cancellation: cancellation
        ) { provider.pop }
      }.to raise_error(Temporalio::Error::CanceledError)
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "translates server cancellation from the synchronous heartbeat" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      cancellation_details = Temporalio::Activity::CancellationDetails.new(cancel_requested: true)
      heartbeat_error = Temporalio::Error::AsyncActivityCanceledError.new(cancellation_details)
      provider = Queue.new
      allow(heartbeat_handle).to receive(:heartbeat).and_raise(heartbeat_error)
      cancellation = -> { provider << :stopped }
      expect(cancellation).to receive(:call).and_call_original

      expect {
        activity.send(
          :with_periodic_heartbeat,
          "test",
          interval: 0.01,
          on_cancellation: cancellation
        ) { provider.pop }
      }.to raise_error(Temporalio::Error::CanceledError, "Activity canceled")
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "keeps the execution running when the server pauses the activity" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      details = Temporalio::Activity::CancellationDetails.new(cancel_requested: false, paused: true)
      pause_error = Temporalio::Error::AsyncActivityCanceledError.new(details)
      provider = Queue.new
      heartbeat_calls = 0
      allow(heartbeat_handle).to receive(:heartbeat) do
        heartbeat_calls += 1
        raise pause_error if heartbeat_calls == 1

        provider << :complete
      end
      cancellation = instance_double(Proc, call: nil)

      expect(
        activity.send(
          :with_periodic_heartbeat,
          "test",
          interval: 0.01,
          on_cancellation: cancellation
        ) { provider.pop }
      ).to eq(:complete)

      expect(cancellation).not_to have_received(:call)
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "keeps the execution running when the server resets the activity" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)
      details = Temporalio::Activity::CancellationDetails.new(cancel_requested: false, reset: true)
      reset_error = Temporalio::Error::AsyncActivityCanceledError.new(details)
      provider = Queue.new
      heartbeat_calls = 0
      allow(heartbeat_handle).to receive(:heartbeat) do
        heartbeat_calls += 1
        raise reset_error if heartbeat_calls == 1

        provider << :complete
      end
      cancellation = instance_double(Proc, call: nil)

      expect(
        activity.send(
          :with_periodic_heartbeat,
          "test",
          interval: 0.01,
          on_cancellation: cancellation
        ) { provider.pop }
      ).to eq(:complete)

      expect(cancellation).not_to have_received(:call)
    end

    it "raises InfiniteLoopError when a loop is detected" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      loop_result = AgentRuns::DetectInfiniteLoop::Result.new(detected: true, reason: "test loop")
      allow(AgentRuns::DetectInfiniteLoop).to receive(:call).and_return(loop_result)

      expect {
        activity.send(:with_periodic_heartbeat, "test", interval: 0.01, agent_run: agent_run) do
          sleep 0.2
          :done
        end
      }.to raise_error(described_class::InfiniteLoopError, "test loop")
    end

    it "does not raise when no infinite loop is detected" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      no_loop_result = AgentRuns::DetectInfiniteLoop::Result.new(detected: false)
      allow(AgentRuns::DetectInfiniteLoop).to receive(:call).and_return(no_loop_result)

      result = activity.send(:with_periodic_heartbeat, "test", interval: 0.01, agent_run: agent_run) do
        sleep 0.05
        42
      end

      expect(result).to eq(42)
    end

    it "propagates tenant context into the worker thread" do
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(mock_context)

      TenantContext.with(user.account) do
        result = nil

        expect {
          result = activity.send(:with_periodic_heartbeat, "test", interval: 0.01) do
            agent_run.log!("system", "tenant context propagated")
            [
              Current.account,
              ActiveRecord::Base.connection.select_value("SELECT paid_current_account_id()")
            ]
          end
        }.to change { agent_run.agent_run_logs.count }.by(1)

        expect(result).to eq([ user.account, user.account.id ])
        expect(agent_run.agent_run_logs.order(:id).last.content).to eq("tenant context propagated")
      end
    end
  end

  describe "zero-iteration timeout notifications", :container_execution do
    before do
      allow(Notifications::Rules::ZeroIterationTimeout).to receive(:call)
      allow(activity).to receive(:track_phase).and_yield
      allow(activity).to receive_messages(
        resolve_user_settings: user.settings,
        build_runner_order: [ "claude_code" ],
        load_runner_state_cache: {},
        runner_command_key: "claude",
        runner_attempt_label: "claude",
        state_key_for: "claude",
        runner_unavailable?: false,
        cancelled_by_cleanup?: false
      )
      allow(activity).to receive(:heartbeat)
      allow(activity).to receive(:record_runner_failure)
      allow(activity).to receive(:run_agent_with_runner)
        .and_raise(Activities::RunAgentActivity::RunnerTimeoutError, "wall clock timeout")
      allow(ProcessRunQueueJob).to receive(:perform_later)
    end

    it "checks the zero-iteration timeout rule after timing out a run" do
      agent_run.project.update!(max_execution_seconds: 10_000)
      agent_run.update!(status: "running", started_at: 1.minute.ago, iterations: 0, tokens_input: 0)

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError, "All runners exhausted")

      expect(Notifications::Rules::ZeroIterationTimeout).to have_received(:call).with(scope: agent_run)
    end

    # @spec REVIEW-RESULT-001
    it "retains the selected route and timeout result for a failed review run" do
      agent_run.update!(goal: "review", source_pull_request_number: 10, status: "running",
        started_at: 1.minute.ago, iterations: 0, tokens_input: 0)

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError, "All runners exhausted")

      expect(agent_run.reload.review_execution_diagnostics).to include(
        "selected_execution_route" => "claude",
        "agent_result_category" => "timed_out"
      )
    end

    # @spec REVIEW-RESULT-001
    it "retains the selected route and failure result for an exhausted review run" do
      agent_run.update!(goal: "review", source_pull_request_number: 10, status: "running",
        started_at: 1.minute.ago, iterations: 0, tokens_input: 0)
      allow(activity).to receive(:run_agent_with_runner)
        .and_raise(Activities::RunAgentActivity::RunnerExecutionError, "runner failed")

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError, "All runners exhausted")

      expect(agent_run.reload.review_execution_diagnostics).to include(
        "selected_execution_route" => "claude",
        "agent_result_category" => "failed"
      )
    end
  end

  describe "timeout fallback to next runner", :container_execution do
    before do
      allow(activity).to receive(:track_phase).and_yield
      allow(activity).to receive_messages(
        resolve_user_settings: user.settings,
        build_runner_order: %w[claude_code codex],
        load_runner_state_cache: {},
        runner_command_key: "claude",
        runner_attempt_label: "claude",
        state_key_for: "claude",
        runner_unavailable?: false,
        cancelled_by_cleanup?: false
      )
      allow(activity).to receive(:heartbeat)
      allow(activity).to receive(:record_runner_failure)
      allow(ProcessRunQueueJob).to receive(:perform_later)
    end

    it "falls through to next runner after timeout instead of breaking" do
      agent_run.project.update!(max_execution_seconds: 10_000)
      agent_run.update!(status: "running", started_at: 1.minute.ago, iterations: 0, tokens_input: 0)

      call_count = 0
      allow(activity).to receive(:run_agent_with_runner) do
        call_count += 1
        raise Activities::RunAgentActivity::RunnerTimeoutError, "idle timeout"
      end

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError, "All runners exhausted")

      # Both runners should have been attempted
      expect(call_count).to eq(2)
    end
  end

  # @spec RUNNER-FALLBACK-018
  describe "normalized harness rate limits", :normalized_preflight_limits do
    let(:harness_provider) { AgentHarness::Providers::Opencode.new }
    let(:limit_type) { :subscription }
    let(:preflight_diagnostics) do
      { category: :transient, code: :rate_limited, status: :failed,
        retry_after_seconds: 120, limit_type: limit_type }
    end

    before do
      allow(harness_provider).to receive(:preflight_check).and_return(
        healthy: false, preflight: :performed, error_category: :transient,
        diagnostics: preflight_diagnostics)
    end

    # @spec RUNNER-FALLBACK-013
    it "retains subscription cooldowns from normalized public diagnostic codes" do
      expect {
        activity.send(:run_harness_preflight!, agent_run: agent_run, harness_provider: harness_provider,
          runner: "opencode", execution_env: {}, provider_runtime: nil)
      }.to raise_error(described_class::ProviderRateLimitError) { |error|
        expect(error.limit_kind).to eq(:subscription_usage)
        expect(error.reset_at).to be_within(5.seconds).of(120.seconds.from_now)
        expect(error.diagnostics).to include(code: "rate_limited", limit_type: "subscription")
      }
    end

    context "with unrecognized limit metadata" do
      let(:limit_type) { "untrusted-limit-payload" }

      # @spec RUNNER-FALLBACK-013 RUNNER-FALLBACK-018
      it "omits arbitrary metadata without asserting a subscription usage limit" do
        expect {
          activity.send(:run_harness_preflight!, agent_run: agent_run, harness_provider: harness_provider,
            runner: "opencode", execution_env: {}, provider_runtime: nil)
        }.to raise_error(described_class::ProviderRateLimitError) { |error|
          expect(error.limit_kind).to be_nil
          expect(error.diagnostics.to_s).not_to include("untrusted-limit-payload")
        }
      end
    end

    context "without subscription evidence" do
      let(:limit_type) { nil }

      # @spec RUNNER-FALLBACK-013
      it "retains a generic cooldown without asserting a subscription usage limit" do
        expect {
          activity.send(:run_harness_preflight!, agent_run: agent_run, harness_provider: harness_provider,
            runner: "opencode", execution_env: {}, provider_runtime: nil)
        }.to raise_error(described_class::ProviderRateLimitError) { |error|
          expect(error.limit_kind).to be_nil
          expect(error.reset_at).to be_within(5.seconds).of(120.seconds.from_now)
        }
      end
    end
  end

  it "retains the GLM preflight stage without inventing a successful provider check" do
    diagnostics = activity.send(:safe_preflight_diagnostics,
      healthy: true, preflight: :skipped, diagnostics: {
        status: :skipped, code: :unsupported_runtime, operation: :chat,
        stage: :provider_selection, provider_message: "secret"
      })

    expect(diagnostics).to include(preflight: "skipped", provider_status: "skipped",
      provider_operation: "chat", provider_stage: "provider_selection", code: "unsupported_runtime")
    expect(diagnostics.to_s).not_to include("secret")
  end

  describe "#build_command" do
    let(:opencode_command) do
      %w[env -u OPENAI_HEADER_X_AGENT_RUN_ID -u OPENAI_HEADER_X_PROXY_TOKEN opencode run --format json]
    end

    it "builds a sh -c wrapper for Codex subscription auth" do
      context = described_class::CommandContext.new(
        runner_candidate: "codex",
        runner: "codex",
        user: nil
      )
      command = activity.send(:build_command, context, "say 'hi'")
      script = command[2]

      expect(command[0..1]).to eq(%w[sh -c])
      expect(script).to include('if [ "$PAID_CODEX_SUBSCRIPTION_AUTH" = "1" ]')
      expect(script).to include("-u OPENAI_API_KEY")
      expect(script).to include("codex")
      expect(command[3]).to eq("--")
      expect(command[4]).to eq("-")
      expect(activity.send(:command_stdin_options, context, "say 'hi'")).to eq(stdin_data: "say 'hi'")
    end

    # @spec AGENT-HARNESS-006
    it "keeps large Codex review input out of every shell argument" do
      run = create(:agent_run, :running, project: project, goal: "review", source_pull_request_number: 42)
      context = described_class::CommandContext.new(runner_candidate: "codex", runner: "codex", user: nil)
      prompt = "Unicode 🌱; literal $(no) \"quoted\"\n" * 6_000

      command = activity.send(:build_command, context, prompt, agent_run: run)
      options = activity.send(:command_stdin_options, context, prompt, agent_run: run)

      expect(command.last).to eq("-")
      expect(command.sum(&:bytesize)).to be < 4_096
      expect(options).to eq(stdin_data: prompt)
      expect(command[2]).to include("--disable apps")
    end

    # @spec AGENT-HARNESS-006
    it "keeps large OpenCode coding input out of every shell argument" do
      context = described_class::CommandContext.new(runner_candidate: "opencode", runner: "opencode", user: nil)
      prompt = "Unicode 🌱; literal $(no) \"quoted\"\n" * 6_000

      command = activity.send(:build_command, context, prompt)
      options = activity.send(:command_stdin_options, context, prompt)

      expect(command.sum(&:bytesize)).to be < 4_096
      expect(options).to eq(stdin_data: prompt)
    end

    it "disables Codex app connectors for review-goal runs" do
      review_run = create(:agent_run, :running, project: project, goal: "review", source_pull_request_number: 42)
      context = described_class::CommandContext.new(
        runner_candidate: "codex",
        runner: "codex",
        user: nil
      )

      command = activity.send(:build_command, context, "review prompt", agent_run: review_run)
      script = command[2]

      expect(script).to include("--disable")
      expect(script).to include("apps")
      expect(command.last).to eq("-")
    end

    it "keeps Codex app connectors enabled for non-review runs" do
      context = described_class::CommandContext.new(
        runner_candidate: "codex",
        runner: "codex",
        user: nil
      )

      command = activity.send(:build_command, context, "say 'hi'", agent_run: agent_run)
      script = command[2]

      expect(script).not_to include("--disable")
      expect(script).not_to include("apps")
    end

    # @spec CONTAINER-RUNTIME-088
    it "uses workspace dependency access without a separate Codex sandbox allowance" do
      context = described_class::CommandContext.new(
        runner_candidate: "codex",
        runner: "codex",
        user: nil
      )

      command = activity.send(:build_command, context, "say 'hi'", agent_run: agent_run)
      script = command[2]

      expect(script).to include("codex")
      expect(script).not_to include("--add-dir", "/tmp/bundle")
      expect(command.last).to eq("-")
    end

    it "preserves trailing Codex harness args when disabling review connectors" do
      plan = Runners::HarnessExecutionPlan::Result.new(
        command: [ "codex", "exec", "--json", "review prompt", "--extra-output" ],
        env: {},
        preparation: AgentHarness::ExecutionPreparation.new(file_writes: [])
      )
      review_run = create(:agent_run, :running, project: project, goal: "review", source_pull_request_number: 42)

      allow(Runners::HarnessExecutionPlan).to receive(:for_runner_key).and_return(plan)

      result = activity.send(:harness_execution_plan_for, "codex", "review prompt", agent_run: review_run)

      expect(result.command).to eq(
        [ "codex", "exec", "--disable", "apps", "--json", "review prompt", "--extra-output" ]
      )
    end

    it "preserves explicit harness writable paths and existing review disables" do
      plan = Runners::HarnessExecutionPlan::Result.new(
        command: [ "codex", "exec", "--disable", "apps", "--add-dir", "/extra-cache", "review prompt" ],
        env: {},
        preparation: AgentHarness::ExecutionPreparation.new(file_writes: [])
      )
      review_run = create(:agent_run, :running, project: project, goal: "review", source_pull_request_number: 42)

      allow(Runners::HarnessExecutionPlan).to receive(:for_runner_key).and_return(plan)

      result = activity.send(:harness_execution_plan_for, "codex", "review prompt", agent_run: review_run)

      expect(result.command).to eq(plan.command)
    end

    it "builds a sh -c wrapper for Gemini subscription auth" do
      context = described_class::CommandContext.new(
        runner_candidate: "gemini",
        runner: "gemini",
        user: nil
      )
      command = activity.send(:build_command, context, "say 'hi'")
      script = command[2]

      expect(command[0..1]).to eq(%w[sh -c])
      expect(script).to include('if [ "$PAID_GEMINI_SUBSCRIPTION_AUTH" = "1" ]')
      expect(script).to include("-u GEMINI_API_KEY")
      expect(script).to include("-u GOOGLE_GEMINI_BASE_URL")
      expect(script).to include("gemini")
      expect(command[3]).to eq("--")
      expect(command[4]).to eq("say 'hi'")
    end

    it "preserves multi-line Codex prompts through explicit stdin" do
      multiline_prompt = "First line\nSecond line\n  indented third"
      context = described_class::CommandContext.new(
        runner_candidate: "codex",
        runner: "codex",
        user: nil
      )
      command = activity.send(:build_command, context, multiline_prompt)

      expect(command.last).to eq("-")
      expect(activity.send(:command_stdin_options, context, multiline_prompt)).to eq(stdin_data: multiline_prompt)
      expect(command[2]).not_to include("\n")
    end

    it "wraps Claude in a subscription-auth check now that agent-harness provides subscription_unset_vars" do
      context = described_class::CommandContext.new(
        runner_candidate: "claude",
        runner: "claude",
        user: nil
      )
      command = activity.send(:build_command, context, "ping")

      expect(command.first).to eq("sh")
      script = command[2]
      expect(script).to include('PAID_CLAUDE_SUBSCRIPTION_AUTH')
      expect(script).to include("claude")
      expect(command.last).to eq("ping")
    end

    it "passes the tier-resolved model to agent-harness for Claude commands" do
      llm_model = create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid")
      create(:model_selection, agent_run: agent_run, llm_model: llm_model)
      context = described_class::CommandContext.new(
        runner_candidate: "claude",
        runner: "claude",
        user: nil
      )

      expect(Runners::HarnessExecutionPlan).to receive(:for_runner_key).with(
        runner_key: "claude",
        prompt: "ping",
        options: hash_including(dangerous_mode: true),
        provider_runtime: have_attributes(model: "claude-sonnet-4-6")
      ).and_call_original

      command = activity.send(:build_command, context, "ping", agent_run: agent_run)

      expect(command.first).to eq("sh")
    end

    it "uses the runner's tier resolution even when the selected model is from another provider" do
      create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid", capability_score: 9.0)
      llm_model = create(:llm_model, model_id: "gpt-5.4", provider: "openai", tier: "mid")
      create(:model_selection, agent_run: agent_run, llm_model: llm_model)
      context = described_class::CommandContext.new(
        runner_candidate: "claude",
        runner: "claude",
        user: nil
      )

      expect(Runners::HarnessExecutionPlan).to receive(:for_runner_key).with(
        runner_key: "claude",
        prompt: "ping",
        options: hash_including(dangerous_mode: true),
        provider_runtime: have_attributes(model: "claude-sonnet-4-6")
      ).and_call_original

      command = activity.send(:build_command, context, "ping", agent_run: agent_run)

      expect(command.first).to eq("sh")
    end

    it "builds an API-key wrapper for anthropic-backed fallback entries" do
      api_key = create(:runner_api_key, user: user, api_service_type: "anthropic", api_key: "sk-anthropic-secret")
      runner = create(:runner, :api_key, user: user, runner_key: "claude", provider_api_key: api_key)
      context = described_class::CommandContext.new(
        runner_candidate: runner.routing_key,
        runner: "claude",
        user: user
      )

      command = activity.send(:build_command, context, "ping")
      env = activity.send(:command_env_for, context, "ping")

      expect(command[0..1]).to eq(%w[sh -c])
      expect(command[2]).to include('ANTHROPIC_BASE_URL="$PAID_PROXY_URL/api/proxy/anthropic"')
      expect(command[2]).to include('ANTHROPIC_HEADER_X_AGENT_RUN_ID="$AGENT_RUN_ID"')
      expect(command[2]).to include('ANTHROPIC_HEADER_X_PROXY_TOKEN="$PROXY_TOKEN"')
      expect(command[2]).to include('ANTHROPIC_HEADER_X_PAID_PROVIDER_ID="$PAID_PROVIDER_ID"')
      expect(command[2]).to include('ANTHROPIC_API_KEY="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN"')
      expect(command[2]).not_to include("sk-anthropic-secret")
      expect(command[3]).to eq("--")
      expect(command[4]).to eq("ping")
      expect(env).to eq("PAID_PROVIDER_ID" => runner.id.to_s)
    end

    it "builds an API-key wrapper for OpenAI-backed fallback entries without injecting the runner key" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openai", api_key: "sk-openai-secret")
      runner = create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: api_key)
      context = described_class::CommandContext.new(
        runner_candidate: runner.routing_key,
        runner: "codex",
        user: user
      )

      command = activity.send(:build_command, context, "ping")
      env = activity.send(:command_env_for, context, "ping")

      expect(command[2]).to include('OPENAI_HEADER_X_PAID_PROVIDER_ID="$PAID_PROVIDER_ID"')
      expect(command[2]).to include('OPENAI_API_KEY="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN"')
      expect(command[2]).not_to include("sk-openai-secret")
      expect(env).to eq("PAID_PROVIDER_ID" => runner.id.to_s)
    end

    # @spec RUNNER-FALLBACK-002
    it "pins the specific routing-key runner's tier model, not another runner sharing the same runner_key" do
      # Regression: build_command's api_key/subscription-auth branches passed
      # command_context.runner (the bare app-level key, e.g. "codex") instead
      # of the already-resolved runner_entry into harness_execution_plan_for.
      # selected_runner_runtime then re-derived the runner via
      # Runner.for_identifier(user, "codex"), which is ambiguous whenever a
      # user has more than one runner sharing that runner_key — it silently
      # picked a *different* runner's tier model (or none) instead of the one
      # actually selected for this attempt.
      other_model = create(:llm_model, :openai, model_id: "gpt-other-entry", tier: "mid")
      selected_model = create(:llm_model, :openai, model_id: "gpt-selected-entry", tier: "mid")
      other_api_key = create(:runner_api_key, user: user, api_service_type: "openai", api_key: "sk-openai-secret-1")
      selected_api_key = create(:runner_api_key, user: user, api_service_type: "openai", api_key: "sk-openai-secret-2")
      create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: other_api_key,
        tier_model_ids: { "mid" => other_model.model_id })
      selected_runner = create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: selected_api_key,
        tier_model_ids: { "mid" => selected_model.model_id })
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid"))
      context = described_class::CommandContext.new(
        runner_candidate: selected_runner.routing_key,
        runner: "codex",
        user: user
      )

      command = activity.send(:build_command, context, "ping", agent_run: agent_run)

      expect(command[2]).to include("--model #{selected_model.model_id}")
      expect(command[2]).not_to include(other_model.model_id)
    end

    # @spec RUNNER-FALLBACK-002
    it "does not pin a tier model that has since become incompatible for a bare-key subscription runner" do
      # A configured model can become incompatible after configuration time
      # (e.g. the CLI drops support for it) without Paid revalidating the
      # stored tier_model_ids, so resolution must still reject it rather than
      # pinning a model the CLI will refuse.
      now_incompatible_model = create(:llm_model, :openai, model_id: "gpt-6-retired", tier: "mid")
      create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => now_incompatible_model.model_id })
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid"))
      context = described_class::CommandContext.new(runner_candidate: "codex", runner: "codex", user: user)
      allow(Runners::ModelCompatibility).to receive(:call)
        .with(hash_including(model_id: now_incompatible_model.model_id))
        .and_return(Runners::ModelCompatibility::Result.new(supported: false, reason: "retired", source: "test"))

      resolved = activity.send(:resolve_tier_model_for, "codex", agent_run, user)
      expect(resolved).to be_failure

      expect { activity.send(:build_command, context, "ping", agent_run: agent_run) }
        .to raise_error(described_class::RunnerExecutionError, /not compatible/)
    end

    # @spec RUNNER-FALLBACK-002
    it "rejects unresolved models instead of silently running an unverified CLI default" do
      runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription")
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid"))
      # No codex/openai catalog model exists for tier "mid", so no configured
      # entry, provider tier_models, nor catalog default can resolve.
      context = described_class::CommandContext.new(runner_candidate: runner.routing_key, runner: "codex", user: user)

      resolved = activity.send(:resolve_tier_model_for, runner, agent_run, user)
      expect(resolved).to be_failure
      expect(activity.send(:resolved_model_info_for, resolved)).not_to have_key(:resolved_model_id)

      expect { activity.send(:build_command, context, "ping", agent_run: agent_run) }
        .to raise_error(described_class::RunnerExecutionError, /no model configured/)
    end

    it "builds an API-key wrapper for Google-backed fallback entries without injecting the runner key" do
      api_key = create(:runner_api_key, user: user, api_service_type: "google", api_key: "google-secret")
      runner = create(:runner, :api_key, user: user, runner_key: "gemini", provider_api_key: api_key)
      context = described_class::CommandContext.new(
        runner_candidate: runner.routing_key,
        runner: "gemini",
        user: user
      )

      command = activity.send(:build_command, context, "ping")
      env = activity.send(:command_env_for, context, "ping")

      expect(command[2]).to include('GOOGLE_HEADER_X_PAID_PROVIDER_ID="$PAID_PROVIDER_ID"')
      expect(command[2]).to include("X-Paid-Provider-Id: $PAID_PROVIDER_ID")
      expect(command[2]).to include('GEMINI_API_KEY="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN"')
      expect(command[2]).to include('GOOGLE_API_KEY="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN"')
      expect(command[2]).not_to include("google-secret")
      expect(env).to eq("PAID_PROVIDER_ID" => runner.id.to_s)
    end

    it "uses canonical runner state keys for subscription entries" do
      subscription_runner = user.runners.find_by!(runner_key: "claude")
      state_key = activity.send(:state_key_for, subscription_runner.routing_key, "claude", user)

      expect(state_key).to eq("claude")
    end

    context "with a direct-outbound OpenCode runner" do
      # @spec AGENT-HARNESS-009
      it "builds the command through agent-harness runtime preparation" do
        opencode_context = build_opencode_context(user)
        command = activity.send(:build_command, opencode_context, "ping")
        env = activity.send(:command_env_for, opencode_context, "ping")
        preparation = activity.send(:command_preparation_for, opencode_context, "ping")

        expect(command).to eq(opencode_command)
        expect(activity.send(:command_stdin_options, opencode_context, "ping")).to eq(stdin_data: "ping")
        expect(env).to include("OPENROUTER_API_KEY" => "sk-openrouter-secret", "OPENAI_BASE_URL" => "https://openrouter.ai/api/v1")
        expect(preparation.file_writes.first.path).to eq("~/.config/opencode/opencode.json")
        config = JSON.parse(preparation.file_writes.first.content)
        expect(config["model"]).to eq("openrouter/moonshotai/kimi-k2-0905")
        # Unattended runs inside the container sandbox approve every tool, so a
        # write outside the working directory no longer stalls on an approval
        # request the run cannot answer.
        expect(config).not_to have_key("permission")
        expect(JSON.parse(env.fetch("OPENCODE_PERMISSION"))).to eq("*" => "allow")
        expect(env.fetch("OPENCODE_DISABLE_PROJECT_CONFIG")).to eq("true")
      end

      it "preserves multi-line prompts when wrapping the harness runtime command" do
        opencode_context = build_opencode_context(user)
        prompt = "line 1\nline 2"

        command = activity.send(:build_command, opencode_context, prompt)

        expect(command).to eq(opencode_command)
        expect(activity.send(:command_stdin_options, opencode_context, prompt)).to eq(stdin_data: prompt)
      end
    end

    it "returns nil preparation when no persisted runner exists and the bare runner key is unknown" do
      context = described_class::CommandContext.new(
        runner_candidate: nil,
        runner: "not_a_real_runner",
        user: user
      )

      expect(activity.send(:command_preparation_for, context, "ping")).to be_nil
    end

    context "with a direct-outbound kilocode runner" do
      it "includes PAID_KILOCODE_CONFIG_B64 in command env alongside PAID_PROVIDER_ID" do
        context = build_kilocode_context(user)

        command = activity.send(:build_command, context, "ping")
        env = activity.send(:command_env_for, context, "ping")

        expect(command[0]).to eq("sh")
        expect(command[1]).to eq("-lc")
        expect(command[2]).to include("PAID_KILOCODE_CONFIG_B64")
        expect(command[2]).to include("kilo run --format json")
        expect(command.last).to eq("ping")

        expect(env).to have_key("PAID_KILOCODE_CONFIG_B64")
        expect(env).to include("ANTHROPIC_API_KEY" => "sk-anthropic-secret")
        expect(env).to have_key("PAID_PROVIDER_ID")
        config_json = JSON.parse(Base64.strict_decode64(env["PAID_KILOCODE_CONFIG_B64"]))
        expect(config_json["model"]).to eq("anthropic/claude-sonnet-4-20250514")
        expect(config_json["provider"]).to eq(expected_kilocode_model_config)
      end

      it "writes the direct-outbound kilocode config to the upstream path" do
        context = build_kilocode_context(user)

        command = activity.send(:build_command, context, "ping")

        expect(command[2]).to include("mkdir -p /home/agent/.config/kilocode")
        expect(command[2]).to include("/home/agent/.config/kilocode/kilo.json")
      end

      it "adds the Paid-managed agent-harness gem path to Kilocode permissions" do
        context = build_kilocode_context(user)

        env = activity.send(:command_env_for, context, "ping")
        config_json = JSON.parse(Base64.strict_decode64(env.fetch("PAID_KILOCODE_CONFIG_B64")))

        expect(config_json.dig("permission", "external_directory")).to include(
          "/usr/local/lib/ruby/gems/*/gems/agent-harness-*/**" => "allow"
        )
      end

      it "does not include PAID_KILOCODE_CONFIG_B64 for subscription kilocode runners" do
        subscription_runner = create(:runner, user: user, runner_key: "kilocode", auth_type: "subscription")
        context = described_class::CommandContext.new(
          runner_candidate: subscription_runner.routing_key,
          runner: "kilocode",
          user: user
        )

        env = activity.send(:command_env_for, context, "ping")

        expect(env).not_to have_key("PAID_KILOCODE_CONFIG_B64")
      end
    end

    context "with a persisted copilot runner" do
      it "propagates dangerous-mode approval bypass through the harness runtime path" do
        runner = create(:runner, user: user, runner_key: "copilot", auth_type: "subscription")
        context = described_class::CommandContext.new(
          runner_candidate: runner.routing_key,
          runner: "copilot",
          user: user
        )

        command = activity.send(:build_command, context, "ping")
        env = activity.send(:command_env_for, context, "ping")

        expect(command).to include("copilot", "--autopilot")
        expect(env).to include("COPILOT_ALLOW_ALL" => "true")
      end

      it "unsets host Copilot tokens in the subscription auth wrapper" do
        context = described_class::CommandContext.new(
          runner_candidate: "copilot",
          runner: "copilot",
          user: nil
        )
        command = activity.send(:build_command, context, "ping")

        script = command[2]
        expect(script).to include("PAID_COPILOT_SUBSCRIPTION_AUTH")
        expect(script).to include("-u COPILOT_GITHUB_TOKEN")
        expect(script).to include("-u GH_TOKEN")
      end
    end

    it "keeps the configured runtime when a direct-outbound runner disagrees with the selected model" do
      opencode_context = build_opencode_context(user)
      llm_model = create(:llm_model, model_id: "different-model", provider: "openrouter")
      create(:model_selection, agent_run: agent_run, llm_model: llm_model)

      command = activity.send(:build_command, opencode_context, "ping", agent_run: agent_run)
      preparation = activity.send(:command_preparation_for, opencode_context, "ping")

      expect(command).to eq(opencode_command)
      expect(activity.send(:command_stdin_options, opencode_context, "ping", agent_run: agent_run)).to eq(stdin_data: "ping")
      expect(preparation.file_writes.first.content).to include("\"model\": \"openrouter/moonshotai/kimi-k2-0905\"")
    end
  end

  describe "#selected_runner_runtime" do
    # @spec RUNNER-FALLBACK-002
    it "passes the configured tier model for Codex subscription-auth runs" do
      model = create(:llm_model, :openai, model_id: "gpt-5.4", tier: "mid")
      runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => model.model_id })
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid"))

      runtime = activity.send(:selected_runner_runtime, runner, user, agent_run)

      expect(runtime).to have_attributes(model: "gpt-5.4")
    end

    # @spec MODEL-SELECTION-007
    it "skips a reserved runner tier model for an automatic run" do
      model = create(:llm_model, :openai, model_id: "gpt-6-astra", display_name: "GPT Astra", tier: "mid")
      runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => model.model_id })
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "gpt-5.4", provider: "openai", tier: "mid"))

      runtime = activity.send(:selected_runner_runtime, runner, user, agent_run)

      expect(runtime).to have_attributes(model: "gpt-5.4")
    end

    # @spec RUNNER-FALLBACK-024
    it "does not discover or save a replacement for a rejected explicit request" do
      requested = create(:llm_model, :openai, model_id: "gpt-5.4")
      runner = create(:runner, user:, runner_key: "codex")
      run = create(:agent_run, project:, runner:, requested_model: requested.model_id, requested_model_source: "explicit")
      expect(Runners::ModelRecovery).not_to receive(:new)
      expect(activity.send(:recover_rejected_model, run, runner, user.settings, model_id: requested.model_id)).to be(false)
    end

    # @spec RUNNER-FALLBACK-024
    it "rejects an unavailable explicit request for a direct-outbound runner" do
      requested = create(:llm_model, :openai, model_id: "gpt-6-astra", display_name: "GPT Astra", tier: "mid")
      opencode_context = build_opencode_context(user)
      explicit_run = create(:agent_run, project: project,
        requested_model: requested.model_id, requested_model_source: "explicit")
      project.update!(model_preferences: { "excluded_model_ids" => [ requested.model_id ] })

      expect do
        activity.send(:selected_runner_runtime, opencode_context.runner_candidate, user, explicit_run)
      end.to raise_error(described_class::RunnerExecutionError, /excluded by project policy/)
    end

    # @spec RUNNER-FALLBACK-024
    it "rejects a paid explicit request for a free-model-policy runner" do
      free_model = create(:llm_model, :free, model_id: "openrouter/free-model", tier: "mid")
      paid_model = create(:llm_model, model_id: "openrouter/paid-model", provider: "openrouter", pricing_tier: "paid")
      openrouter_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
      runner = create(:runner, user: user, runner_key: "opencode", auth_type: "api_key",
        provider_api_key: openrouter_key,
        config: { "opencode" => { "api_provider" => "openrouter", "model_policy" => "free" } },
        tier_model_ids: { "mid" => free_model.model_id })
      explicit_run = create(:agent_run, project: project,
        requested_model: paid_model.model_id, requested_model_source: "explicit")

      expect do
        activity.send(:selected_runner_runtime, runner.routing_key, user, explicit_run)
      end.to raise_error(described_class::RunnerExecutionError, /is not a free-pricing model/)
    end

    # @spec MODEL-SELECTION-007
    it "does not fall back to a reserved direct-outbound runtime" do
      context = build_opencode_context(user, model: "openai/gpt-6-astra")
      create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, tier: "mid"))

      expect do
        activity.send(:selected_runner_runtime, context.runner_candidate, user, agent_run)
      end.to raise_error(described_class::RunnerExecutionError, /explicit per-run request/)
    end

    it "keeps the configured runtime for direct-outbound runners with a different selected model" do
      opencode_context = build_opencode_context(user)
      create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, model_id: "different-model", provider: "openrouter"))

      runtime = activity.send(:selected_runner_runtime, opencode_context.runner_candidate, user, agent_run)

      # OpenRouter ids are "<vendor>/<model>" slugs that opencode addresses
      # directly, so they pass through unchanged (matching the execute path and
      # free-policy runtime) rather than gaining a redundant prefix.
      expect(runtime).to have_attributes(model: "openrouter/moonshotai/kimi-k2-0905", api_provider: "openrouter")
    end

    # @spec RUNNER-FALLBACK-013
    it "preserves the MiniMax chat endpoint while provider-qualifying a resolved tier model" do
      # Regression: the bare tier_model_ids value ("MiniMax-M3") overwrote the
      # qualified configured model, so opencode received an unqualified id and
      # raised ProviderModelNotFoundError (providerID="MiniMax-M3", modelID="").
      opencode_context = build_opencode_context(
        user, api_provider: "minimax", model: "MiniMax-M3", service_type: "minimax", api_key: "sk-minimax-secret"
      )
      create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, model_id: "minimax-selected", provider: "minimax"))

      runtime = activity.send(:selected_runner_runtime, opencode_context.runner_candidate, user, agent_run)

      expect(runtime).to have_attributes(
        model: "minimax/MiniMax-M3",
        chat_base_url: "https://api.minimax.io/anthropic",
        chat_model: "MiniMax-M3"
      )
    end

    it "does not double-qualify an already-prefixed tier model" do
      opencode_context = build_opencode_context(
        user, api_provider: "minimax", model: "minimax/MiniMax-M3", service_type: "minimax", api_key: "sk-minimax-secret"
      )
      create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, model_id: "minimax-selected", provider: "minimax"))

      runtime = activity.send(:selected_runner_runtime, opencode_context.runner_candidate, user, agent_run)

      expect(runtime.model).to eq("minimax/MiniMax-M3")
    end

    it "builds OpenRouter provider routing for free-policy runs from project classification" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "deepseek/deepseek-v4-flash:free", provider: "deepseek", tier: "mid", pricing_tier: "free")
      restricted_run = build_openrouter_free_run(project: project, model: free_model, data_classification: "restricted")
      runner = create_openrouter_free_runner(user: user, api_key: api_key, model: free_model.model_id)

      runtime = activity.send(:selected_runner_runtime, runner, user, restricted_run)

      expect(runtime.model).to eq("openrouter/deepseek/deepseek-v4-flash:free")
      expect(runtime.env).to include(
        "OPENROUTER_API_KEY" => "sk-openrouter-secret",
        "OPENAI_BASE_URL" => "https://openrouter.ai/api/v1"
      )
      expect(runtime).to have_attributes(
        api_provider: "openrouter",
        privacy_routing: { data_collection: "deny", zdr: true }
      )
    end

    it "routes opencode free-policy runs through the OpenRouter free-model runtime" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "deepseek/deepseek-v4-flash:free", provider: "deepseek", tier: "mid", pricing_tier: "free")
      run = build_openrouter_free_run(project: project, model: free_model, data_classification: "restricted")
      runner = create_free_policy_opencode_runner(user:, api_key:, model_id: free_model.model_id)

      runtime = activity.send(:selected_runner_runtime, runner.routing_key, user, run)

      expect_openrouter_runtime(runtime,
        model_id: "deepseek/deepseek-v4-flash:free",
        api_key: "sk-openrouter-secret",
        provider_routing: { "openrouter" => { data_collection: "deny", zdr: true } })
    end

    it "adds OpenRouter provider routing to specific OpenRouter opencode runs" do
      opencode_context = build_opencode_context(user)
      create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, model_id: "openrouter/pareto-code", provider: "openrouter"))
      project.update!(data_classification: "confidential")

      runtime = activity.send(:selected_runner_runtime, opencode_context.runner_candidate, user, agent_run)

      expect(runtime.metadata[:config].dig("provider", "openrouter", "options", "extraBody", "provider")).to eq(
        data_collection: "deny"
      )
    end

    # @spec MODEL-POLICY-024
    it "preserves a snapshotted ZDR requirement in a fallback OpenRouter runtime" do
      opencode_context = build_opencode_context(user)
      agent_run.update!(external_metadata: agent_run.external_metadata.merge("zdr_required" => true))
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "openrouter/pareto-code", provider: "openrouter"))

      runtime = activity.send(:selected_runner_runtime, opencode_context.runner_candidate, user, agent_run)

      expect(runtime).to have_attributes(
        api_provider: "openrouter",
        privacy_routing: { data_collection: "deny", zdr: true }
      )
    end

    it "preserves OpenRouter provider routing for migrated pareto runs" do # @spec MODEL-POLICY-009
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      project.update!(data_classification: "restricted")
      runner = create_migrated_pareto_runner(user: user, api_key: api_key)
      restricted_run = create_runner_backed_agent_run(project: project, runner: runner)

      runtime = activity.send(:selected_runner_runtime, runner, user, restricted_run)

      expect(runtime.model).to eq("openrouter/pareto-code")
      expect(runtime.env).to include(
        "OPENROUTER_API_KEY" => "sk-openrouter-secret",
        "OPENAI_BASE_URL" => "https://openrouter.ai/api/v1"
      )
      expect(runtime).to have_attributes(
        api_provider: "openrouter",
        privacy_routing: { data_collection: "deny", zdr: true }
      )
    end

    it "resolves a config-blind KiloCode free-policy runtime instead of passing nil to provider qualification" do # @spec MODEL-POLICY-011
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "deepseek/deepseek-v4-flash:free", provider: "deepseek", tier: "mid", pricing_tier: "free",
        catalog_source: "openrouter_sync")
      runner = create(
        :runner,
        user: user,
        runner_key: "kilocode",
        auth_type: "api_key",
        provider_api_key: api_key,
        enabled_for_agent_runs: true,
        enabled_for_chat: false,
        enabled_for_fallback: false,
        config: { "kilocode" => { "api_provider" => "openrouter", "model_policy" => "free" } },
        tier_model_ids: { "mid" => free_model.model_id }
      )
      run = create_runner_backed_agent_run(project: project, runner: runner)
      create(:model_selection, agent_run: run, llm_model: free_model, tier: "mid")

      runtime = activity.send(:selected_runner_runtime, runner, user, run)

      expect(runtime.model).to eq("openai-compatible/deepseek/deepseek-v4-flash:free")
    end

    it "passes the OpenRouter provider override through Pi free-policy dispatch" do # @spec MODEL-POLICY-011
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "moonshotai/kimi-k2:free", provider: "moonshotai", tier: "mid", pricing_tier: "free",
        catalog_source: "openrouter_sync")
      runner = create(
        :runner,
        user: user,
        runner_key: "pi",
        auth_type: "api_key",
        provider_api_key: api_key,
        enabled_for_agent_runs: true,
        enabled_for_chat: false,
        enabled_for_fallback: false,
        config: { "pi" => { "api_provider" => "openrouter", "model_policy" => "free" } },
        tier_model_ids: { "mid" => free_model.model_id }
      )
      run = create_runner_backed_agent_run(project: project, runner: runner)
      create(:model_selection, agent_run: run, llm_model: free_model, tier: "mid")

      runtime = activity.send(:selected_runner_runtime, runner, user, run)

      expect(runtime).to have_attributes(model: "moonshotai/kimi-k2:free", api_provider: "openrouter")
    end

    it "passes the OpenRouter provider override through OMP free-policy dispatch" do # @spec MODEL-POLICY-011
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "qwen/qwen3-coder:free", provider: "qwen", tier: "mid", pricing_tier: "free",
        catalog_source: "openrouter_sync")
      runner = create(
        :runner,
        user: user,
        runner_key: "omp",
        auth_type: "api_key",
        provider_api_key: api_key,
        enabled_for_agent_runs: true,
        enabled_for_chat: false,
        enabled_for_fallback: false,
        config: { "omp" => { "api_provider" => "openrouter", "model_policy" => "free" } },
        tier_model_ids: { "mid" => free_model.model_id }
      )
      run = create_runner_backed_agent_run(project: project, runner: runner)
      create(:model_selection, agent_run: run, llm_model: free_model, tier: "mid")

      runtime = activity.send(:selected_runner_runtime, runner, user, run)

      expect(runtime).to have_attributes(model: "qwen/qwen3-coder:free", api_provider: "openrouter")
    end

    it "raises instead of falling back to an unpinned runtime when no free model resolves for a free-policy runner" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "deepseek/deepseek-v4-flash:free", provider: "deepseek", tier: "mid", pricing_tier: "free")
      run = build_openrouter_free_run(project: project, model: free_model, data_classification: "internal")
      runner = create_openrouter_free_runner(user: user, api_key: api_key, model: free_model.model_id)

      allow(Runners::ResolveTierModel).to receive(:call).and_return(
        Runners::ResolveTierModel::Result.new(error: "no model configured")
      )

      expect do
        activity.send(:selected_runner_runtime, runner, user, run)
      end.to raise_error(Activities::RunAgentActivity::RunnerExecutionError, /no resolvable free model/)
    end

    it "raises instead of falling back to an unpinned runtime when no free model resolves for opencode free policy" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "deepseek/deepseek-v4-flash:free", provider: "deepseek", tier: "mid", pricing_tier: "free")
      run = build_openrouter_free_run(project: project, model: free_model, data_classification: "internal")
      runner = create(
        :runner,
        user: user,
        runner_key: "opencode",
        auth_type: "api_key",
        provider_api_key: api_key,
        enabled_for_chat: false,
        config: { "opencode" => { "api_provider" => "openrouter", "model_policy" => "free" } },
        tier_model_ids: LlmModel::TIERS.index_with { free_model.model_id }
      )

      allow(Runners::ResolveTierModel).to receive(:call).and_return(
        Runners::ResolveTierModel::Result.new(error: "no model configured")
      )

      expect do
        activity.send(:selected_runner_runtime, runner.routing_key, user, run)
      end.to raise_error(Activities::RunAgentActivity::RunnerExecutionError, /no resolvable free model/)
    end

    # @spec RUNNER-FALLBACK-002
    it "pins the configured mid-tier model without a model-selection record" do
      model = create(:llm_model, :openai, model_id: "gpt-5-mini", tier: "mid")
      runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => model.model_id })
      expect(agent_run.model_selection).to be_nil

      [ "codex", runner.routing_key ].each do |candidate|
        context = described_class::CommandContext.new(runner_candidate: candidate, runner: "codex", user: user)
        command = activity.send(:build_command, context, "Reply with exactly OK.", agent_run: agent_run)

        expect(command[2]).to include("--model gpt-5-mini", "PAID_CODEX_SUBSCRIPTION_AUTH")
        resolved = activity.send(:resolve_tier_model_for, candidate, agent_run, user)
        expect(activity.send(:resolved_model_info_for, resolved)).to include(resolved_model_id: model.model_id)
      end
    end

    # @spec RUNNER-FALLBACK-002
    it "uses the user's configured mid-tier model for a bare runner key when it differs from the catalog default" do
      configured_model = create(:llm_model, :openai, model_id: "gpt-5-mini", tier: "mid", capability_score: 3.0)
      catalog_default_model = create(:llm_model, :openai, model_id: "gpt-5.4", tier: "mid", capability_score: 9.0)
      create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => configured_model.model_id })
      expect(agent_run.model_selection).to be_nil

      resolved = activity.send(:resolve_tier_model_for, "codex", agent_run, user)

      expect(resolved.model_id).to eq(configured_model.model_id)
      expect(resolved.model_id).not_to eq(catalog_default_model.model_id)
    end

    # @spec RUNNER-FALLBACK-002
    context "when recovering a missing model selection" do
      let(:recovery_runner) do
        model = create(:llm_model, :openai, model_id: "gpt-5-mini", tier: "mid")
        create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
          tier_model_ids: { "mid" => model.model_id })
      end

      [
        { "excluded_model_ids" => [ "gpt-5-mini" ] },
        { "required_model_id" => "gpt-5.6-sol" },
        { "llm_providers" => { "blocklist" => [ "openai" ] } },
        { "llm_providers" => { "allowlist" => [ "anthropic" ] } }
      ].each do |preferences|
        it "rejects a configured model forbidden by #{preferences}" do
          project.update!(model_preferences: preferences)

          expect do
            activity.send(:selected_runner_runtime, recovery_runner, user, agent_run)
          end.to raise_error(Temporalio::Error::ApplicationError, /project model policy/)
        end
      end

      it "allows recovery when the configured model satisfies project policy" do
        project.update!(model_preferences: {
          "required_model_id" => "gpt-5-mini",
          "llm_providers" => { "allowlist" => [ "openai" ] }
        })

        runtime = activity.send(:selected_runner_runtime, recovery_runner, user, agent_run)

        expect(runtime.model).to eq("gpt-5-mini")
      end

      it "does not revive an inactive catalog model" do
        recovery_runner
        LlmModel.find_by!(model_id: "gpt-5-mini").update!(active: false)

        expect do
          activity.send(:selected_runner_runtime, recovery_runner, user, agent_run)
        end.to raise_error(Temporalio::Error::ApplicationError, /inactive/)
      end
    end

    # @spec RUNNER-FALLBACK-002
    it "pins the resolved subscription model in fallback and preflight commands for a bare key" do
      model = create(:llm_model, :openai, model_id: "gpt-5.4", tier: "mid")
      create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => model.model_id })
      create(:model_selection, agent_run: agent_run,
        llm_model: create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid"))
      context = described_class::CommandContext.new(runner_candidate: "codex", runner: "codex", user: user)

      [ "Reply with exactly OK.", "Implement the requested change." ].each do |prompt|
        command = activity.send(:build_command, context, prompt, agent_run: agent_run)

        expect(command[2]).to include("--model gpt-5.4", "PAID_CODEX_SUBSCRIPTION_AUTH", "env -u OPENAI_API_KEY")
        expect(command.last).to eq("-")
        expect(activity.send(:command_stdin_options, context, prompt, agent_run: agent_run)).to eq(stdin_data: prompt)
      end
    end
  end

  describe "#attempt_request_identity" do
    # @spec RUNNER-FALLBACK-023
    it "captures the runtime model the attempt requests when it diverges from the selection" do
      opencode_context = build_opencode_context(user)
      create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, model_id: "different-model", provider: "openrouter"))

      identity = activity.send(:attempt_request_identity, agent_run, opencode_context.runner_candidate, user)

      expect(identity).to eq(request_model_id: "openrouter/moonshotai/kimi-k2-0905")
    end

    # @spec RUNNER-FALLBACK-023
    it "captures the free-policy model a Pi OpenRouter attempt requests instead of the paid selection" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
      free_model = create(:llm_model, model_id: "moonshotai/kimi-k2:free", provider: "moonshotai", tier: "mid", pricing_tier: "free",
        catalog_source: "openrouter_sync")
      runner = create(
        :runner,
        user: user,
        runner_key: "pi",
        auth_type: "api_key",
        provider_api_key: api_key,
        enabled_for_agent_runs: true,
        enabled_for_chat: false,
        enabled_for_fallback: false,
        config: { "pi" => { "api_provider" => "openrouter", "model_policy" => "free" } },
        tier_model_ids: { "mid" => free_model.model_id }
      )
      run = create_runner_backed_agent_run(project: project, runner: runner)
      create(:model_selection, agent_run: run, llm_model: create(:llm_model, model_id: "selected-paid-model", provider: "anthropic", tier: "mid"))

      identity = activity.send(:attempt_request_identity, run, runner.routing_key, user)

      expect(identity).to include(request_model_id: "moonshotai/kimi-k2:free")
    end

    it "retains a reasoning effort carried in the runtime metadata" do
      allow(activity).to receive(:selected_runner_runtime).and_return(
        AgentHarness::ProviderRuntime.new(model: "model-x", metadata: { "reasoning_effort" => "high" })
      )

      identity = activity.send(:attempt_request_identity, agent_run, "codex", user)

      expect(identity).to include(request_model_id: "model-x", request_reasoning_effort: "high")
    end

    it "records no request identity when no runtime pins a model" do
      expect(activity.send(:attempt_request_identity, agent_run, "codex", user)).to eq({})
    end

    it "records no request identity when the runtime cannot be resolved" do
      allow(activity).to receive(:selected_runner_runtime).and_raise(described_class::RunnerExecutionError, "no resolvable free model")

      expect(activity.send(:attempt_request_identity, agent_run, "codex", user)).to eq({})
    end
  end

  describe "#direct_outbound_execution_plan" do
    # @spec MODEL-POLICY-022
    it "does not reuse a cached plan when OpenRouter privacy routing changes" do
      runner = instance_double(Runner, id: 123)
      open_runtime = AgentHarness::ProviderRuntime.new(
        model: "openrouter/example/model", api_provider: "openrouter",
        privacy_routing: { data_collection: "allow" }
      )
      restricted_runtime = AgentHarness::ProviderRuntime.new(
        model: "openrouter/example/model", api_provider: "openrouter",
        privacy_routing: { data_collection: "deny", zdr: true }
      )
      plans = [
        Runners::HarnessExecutionPlan::Result.new(command: [ "open" ], env: {}, preparation: nil),
        Runners::HarnessExecutionPlan::Result.new(command: [ "restricted" ], env: {}, preparation: nil)
      ]
      allow(activity).to receive(:selected_runner_runtime).and_return(open_runtime, restricted_runtime)
      allow(Runners::HarnessExecutionPlan).to receive(:call).and_return(*plans)

      first = activity.send(:direct_outbound_execution_plan, runner, "prompt")
      second = activity.send(:direct_outbound_execution_plan, runner, "prompt")

      expect(second).not_to equal(first)
      expect(Runners::HarnessExecutionPlan).to have_received(:call).twice
    end
  end

  describe "#runner_entry_for" do
    it "memoizes routing-key lookups per user and identifier" do
      runner = create(:runner, user: user, runner_key: "opencode")

      expect(Runner).to receive(:for_identifier).once.with(user, runner.routing_key).and_call_original

      2.times do
        expect(activity.send(:runner_entry_for, runner.routing_key, user)).to eq(runner)
      end
    end
  end

  describe "#resolved_runner_for" do
    # @spec RUNNER-FALLBACK-002
    it "resolves the persisted runner record, with its tier_model_ids, for a bare non-routing-key candidate" do
      # Regression: runner_entry_for(runner_candidate, user) only resolves Runner
      # instances and routing keys (e.g. "codex:42") — it returns nil for a bare
      # runner_key like "codex". Model-selection recovery falls back to that bare
      # key, so resolution must look the persisted runner up by runner_key
      # instead of building a blank in-memory Runner.new placeholder, or a
      # user's configured tier_model_ids are silently dropped.
      model = create(:llm_model, :openai, model_id: "gpt-5-mini", tier: "mid")
      runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription",
        tier_model_ids: { "mid" => model.model_id })

      resolved = activity.send(:resolved_runner_for, "codex", user)

      expect(resolved).to eq(runner)
      expect(resolved.tier_model_ids["mid"]).to eq(model.model_id)
    end

    it "falls back to an in-memory placeholder when the user has no matching runner" do
      resolved = activity.send(:resolved_runner_for, "codex", user)

      expect(resolved).not_to be_persisted
      expect(resolved.runner_key).to eq("codex")
    end
  end

  describe "#augment_prompt_for_enhance_issue_goal" do
    before do
      allow(Prompt).to receive(:resolve).and_return(nil)
    end

    it "includes knowledge context when artifacts are available", :aggregate_failures do # @spec ISSUE-ENHANCEMENT-001, ISSUE-ENHANCEMENT-008
      base_prompt = "Enhance this issue with implementation context."
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: agent_run, agent_run_id: agent_run.id)
        .and_return(content: "## Codebase Context\n\n- Hunt#last_active uses prey.updated_at")

      prompt = activity.send(:augment_prompt_for_enhance_issue_goal, agent_run, base_prompt)

      expect(prompt).to include(base_prompt)
      expect(prompt).to include("## Codebase Context")
      expect(prompt).to include("Hunt#last_active uses prey.updated_at")
      expect(prompt).to include("Read issue ##{issue.github_number} in #{project.full_name}")
      # Pin the read-only / no-write safety instructions (RDR-052 Phase 1):
      # the prompt must explicitly forbid code/PR/commit/issue writes and
      # declare the run read-only so an accidental edit to the
      # FALLBACK_ENHANCE_ISSUE_GOAL_PROMPT template is caught by the spec.
      expect(prompt).to include("Do NOT write code, create PRs, create new issues, push commits, or post GitHub comments")
      expect(prompt).to include("This run is read-only")
      expect(prompt).to include("do NOT modify files in /workspace")
      expect(prompt).to include("Trusted collaborator comments are already included")
      expect(prompt).not_to include("/issues/#{issue.github_number}/comments")
      # Pin the codebase-grounded question-generation instruction (RDR-052
      # Phase 2 / ISSUE-ENHANCEMENT-008): the agent must self-answer
      # codebase-determinable questions from the repo before asking the
      # human, and ask only about genuine product/scope/intent ambiguities.
      expect(prompt).to include("Explore the repository")
      expect(prompt).to include("self-answer codebase-determinable questions")
      expect(prompt).to include("before asking the human")
      # Pin the simplified-technical-English style rules (#3840): the agent
      # must write comments and clarifying questions with short sentences
      # and plain technical words so a human can read them once.
      expect(prompt).to include("Write the comment in simplified technical English.")
      expect(prompt).to include("Use short sentences.")
      expect(prompt).to include("Do not stack jargon.")
    end

    it "requires concise standalone questions with supporting context stored separately", :aggregate_failures do # @spec ISSUE-ENHANCEMENT-014 @spec ISSUE-ENHANCEMENT-020
      base_prompt = "Enhance this issue with implementation context."
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: agent_run, agent_run_id: agent_run.id)
        .and_return(content: "")

      prompt = activity.send(:augment_prompt_for_enhance_issue_goal, agent_run, base_prompt)

      # Pin the structured standalone-question contract (#4865): the question
      # label stays concise and answerable without project context, while
      # background, rationale, examples, and evidence move into their own
      # payload fields instead of the question label.
      expect(prompt).to include("concise and standalone")
      expect(prompt).to include("Keep background, reasons")
      expect(prompt).to include("`rationale`, `examples`, and `evidence_references`")
      expect(prompt).to include("recommendation is an aid")
      # Choices below two options are dropped by
      # ClarifyingQuestions::QuestionPayload#structured_choices, so the prompt
      # must only request choices for enumerable sets of at least two options.
      expect(prompt).to include("at least two options")
    end

    it "instructs the agent to mark enumerable choice questions with strict option markers", :aggregate_failures do # @spec ISSUE-ENHANCEMENT-018
      base_prompt = "Enhance this issue with implementation context."
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: agent_run, agent_run_id: agent_run.id)
        .and_return(content: "")

      prompt = activity.send(:augment_prompt_for_enhance_issue_goal, agent_run, base_prompt)

      # Pin the author-side choice-marker opt-in (#3893): the agent must only
      # emit `- ( ) Label) description` (single) / `- [ ] Label) description`
      # (multi) sub-lists for genuinely enumerable questions, so the platform
      # parser (ClarifyingQuestions::Choices) never has to guess which
      # sub-lines are options.
      expect(prompt).to include("Choice questions")
      expect(prompt).to include("- ( ) SQLite) local file, zero setup")
      expect(prompt).to include("`- ( ) Label) description` lines when exactly one answer applies")
      expect(prompt).to include("`- [ ] Label) description` lines when several answers may apply")
      expect(prompt).to match(/Provide at least two\s+option lines/)
      expect(prompt).to include("Never use these markers for context bullets")
    end

    it "renders without knowledge context when no artifacts are available" do
      base_prompt = "Enhance this issue with implementation context."
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: agent_run, agent_run_id: agent_run.id)
        .and_return(content: "")

      prompt = activity.send(:augment_prompt_for_enhance_issue_goal, agent_run, base_prompt)

      expect(prompt).to include(base_prompt)
      expect(prompt).not_to include("## Codebase Context")
      expect(prompt).to include("Read issue ##{issue.github_number}")
      # Pin the read-only / no-write safety instructions regardless of
      # whether the knowledge base produced context for this run.
      expect(prompt).to include("Do NOT write code, create PRs, create new issues, push commits, or post GitHub comments")
      expect(prompt).to include("This run is read-only")
      expect(prompt).to include("do NOT modify files in /workspace")
      expect(prompt).not_to include("/issues/#{issue.github_number}/comments")
    end

    # @spec ISSUE-ENHANCEMENT-017
    context "when the issue body appears truncated or corrupted" do
      let(:issue) do
        create(:issue, project: project,
          body: "Dot notation is central to ergonomics, but it should not force Rubys " \
            "naming convention on every consumer without a documented way to opt out")
      end

      it "tells the agent the body appears truncated" do
        allow(Knowledge::ContextBundle::Build).to receive(:call)
          .with(issue: issue, project: project, agent_run: agent_run, agent_run_id: agent_run.id)
          .and_return(content: "")

        prompt = activity.send(:augment_prompt_for_enhance_issue_goal, agent_run, "Enhance this issue")

        expect(prompt).to include("the issue body appears truncated or corrupted")
      end
    end

    context "when the issue body is well-formed" do
      it "does not add a body integrity note" do
        allow(Knowledge::ContextBundle::Build).to receive(:call)
          .with(issue: issue, project: project, agent_run: agent_run, agent_run_id: agent_run.id)
          .and_return(content: "")

        prompt = activity.send(:augment_prompt_for_enhance_issue_goal, agent_run, "Enhance this issue")

        expect(prompt).not_to include("appears truncated or corrupted")
      end
    end
  end

  describe "goal prompt version persistence" do
    it "persists prompt_version_id for review-goal runs" do
      prompt = create(:prompt, :for_project, project: project, slug: described_class::REVIEW_GOAL_PROMPT_SLUG)
      version = prompt.create_version!(template: "review {{base_prompt}} {{repo}} {{pr_number}}")
      run = create(:agent_run, :review_goal, project: project)

      activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(run.reload.prompt_version).to eq(version)
    end

    it "persists prompt_version_id for issue-goal runs without an existing version" do
      prompt = create(:prompt, :for_project, project: project, slug: described_class::ISSUE_GOAL_PROMPT_SLUG)
      version = prompt.create_version!(template: "issue {{base_prompt}} {{repo}}")
      run = create(:agent_run, :create_issue_goal, project: project)

      rendered = activity.send(:augment_prompt_for_issue_goal, run, "Create the issue")

      expect(run.reload.prompt_version).to eq(version)
      expect(rendered).to include("issue Create the issue #{project.full_name}")
      expect(rendered).to include("Do NOT reply by asking the user to provide the issue type, title, description,")
    end

    it "persists prompt_version_id for enhance-issue-goal runs" do
      prompt = create(:prompt, :for_project, project: project, slug: described_class::ENHANCE_ISSUE_GOAL_PROMPT_SLUG)
      version = prompt.create_version!(template: "enhance {{base_prompt}} {{repo}} {{issue_number}}")
      run = create(:agent_run, :enhance_issue_goal, project: project, issue: issue)
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: run, agent_run_id: run.id)
        .and_return(content: "")

      activity.send(:augment_prompt_for_enhance_issue_goal, run, "Enhance this issue")

      expect(run.reload.prompt_version).to eq(version)
    end

    it "does not overwrite an existing prompt_version_id" do
      existing_version = create(:prompt_version)
      prompt = create(:prompt, :for_project, project: project, slug: described_class::ISSUE_GOAL_PROMPT_SLUG)
      prompt.create_version!(template: "goal {{base_prompt}} {{repo}}")
      run = create(:agent_run, :create_issue_goal, project: project, prompt_version: existing_version)

      activity.send(:augment_prompt_for_issue_goal, run, "Create the issue")

      expect(run.reload.prompt_version).to eq(existing_version)
    end

    it "falls back to inline template when no prompt version exists" do
      allow(Prompt).to receive(:resolve).and_return(nil)
      run = create(:agent_run, :review_goal, project: project)

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(run.reload.prompt_version_id).to be_nil
      expect(prompt).to include("Review the branch")
    end
  end

  describe "review_depth preset in review-goal prompt" do # @spec REVIEW-DEPTH-007
    before do
      allow(Prompt).to receive(:resolve).and_return(nil)
    end

    it "names focused limitations to correctness and security findings only" do
      run = create(:agent_run, :review_goal, project: project,
        source_pull_request_number: 101, review_depth_snapshot: "focused")

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(prompt).to include("Review Depth: Focused")
      expect(prompt).to include("actionable correctness and security")
      expect(prompt).not_to include("Review Depth: Thorough")
    end

    it "names the balanced preset and includes the additional categories" do
      run = create(:agent_run, :review_goal, project: project,
        source_pull_request_number: 102, review_depth_snapshot: "balanced")

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(prompt).to include("Review Depth: Balanced")
      expect(prompt).to include("Performance")
      expect(prompt).to include("Maintainability")
    end

    it "names the thorough preset and includes the deeper investigation categories" do
      run = create(:agent_run, :review_goal, project: project,
        source_pull_request_number: 103, review_depth_snapshot: "thorough")

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(prompt).to include("Review Depth: Thorough")
      expect(prompt).to include("caller compatibility")
      expect(prompt).to include("removed safeguards")
    end

    it "falls back to the balanced section when the snapshot is blank" do
      run = create(:agent_run, :review_goal, project: project,
        source_pull_request_number: 104)

      blank_section = activity.send(:review_depth_scope_section, nil)
      garbage_section = activity.send(:review_depth_scope_section, "nonsense")

      expect(blank_section).to include("Review Depth: Balanced")
      expect(garbage_section).to include("Review Depth: Balanced")

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")
      expect(prompt).to include("Review Depth: Balanced")
    end

    it "appends the depth scope after A/B variant resolution so variant runs keep their preset" do
      run = create(:agent_run, :review_goal, project: project,
        source_pull_request_number: 105, review_depth_snapshot: "thorough")
      create_ab_test_assignment(
        slug: described_class::REVIEW_GOAL_PROMPT_SLUG,
        agent_run: run,
        variant_template: "variant {{base_prompt}} {{repo}} {{pr_number}}"
      )

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(prompt).to include("variant Review the branch #{project.full_name} 105")
      expect(prompt).to include("Review Depth: Thorough")
      expect(prompt).not_to include("Review Depth: Balanced")
    end

    it "uses the same evidence bar and JSON / payload rules across every preset" do
      %w[focused balanced thorough].each_with_index do |preset, i|
        run = create(:agent_run, :review_goal, project: project,
          source_pull_request_number: 110 + i, review_depth_snapshot: preset)
        prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

        expect(prompt).to include("Inline comments are reserved")
        expect(prompt).to include("data-binary @file")
        expect(prompt).to include("\"event\": \"COMMENT\"")
      end
    end
  end

  describe "fixing-forward guidance in the review-goal prompt" do # @spec FIXING-FORWARD-002
    before do
      allow(Prompt).to receive(:resolve).and_return(nil)
    end

    it "carries one reviewer-scoped instruction" do
      run = create(:agent_run, :review_goal, project: project, source_pull_request_number: 120)

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(prompt.scan(/^# Fixing Forward$/).length).to eq(1)
      expect(prompt).to include("You do not change code in this run")
      expect(prompt.gsub(/\s+/, " ")).to include("Identify the smallest repair that resolves the finding")
    end

    it "keeps one instruction when the rendered template already carries it" do
      run = create(:agent_run, :review_goal, project: project, source_pull_request_number: 121)
      guidance = PromptAssembly::Sections::FixingForward.guidance_for(run)
      allow(Prompt).to receive(:resolve).and_return(nil)

      prompt = activity.send(:augment_prompt_for_review_goal, run, guidance)

      expect(prompt.scan(/^# Fixing Forward$/).length).to eq(1)
    end
  end

  describe "#augment_prompt_for_issue_goal knowledge injection" do
    before do
      allow(Prompt).to receive(:resolve).and_return(nil)
    end

    it "injects knowledge context for issue-goal runs with custom_prompt" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue, custom_prompt: "Custom coding prompt")
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: run, agent_run_id: run.id)
        .and_return(content: "## Codebase Context\n\n- important context")

      prompt = activity.send(:augment_prompt_for_issue_goal, run, "Custom coding prompt")

      expect(prompt).to include("## Codebase Context")
      expect(prompt).to include("important context")
    end

    it "skips knowledge injection when no custom_prompt is set (BuildForIssue already injected)" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue, custom_prompt: nil)

      expect(Knowledge::ContextBundle::Build).not_to receive(:call)

      activity.send(:augment_prompt_for_issue_goal, run, "BuildForIssue-generated prompt with knowledge")
    end

    it "tells the agent to synthesize the issue instead of asking for drafting fields" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)

      prompt = activity.send(:augment_prompt_for_issue_goal, run, "Create the issue")

      expect(prompt).to match(/Synthesize the issue title, body,\s+and any appropriate labels/)
      expect(prompt).to include("Do NOT reply by asking the user to provide the issue type, title, description,")
      expect(prompt).to match(/When no labels are\s+clearly requested, omit them\./)
    end
  end

  describe "#decomposition_instructions_for" do
    before do
      allow(Prompt).to receive(:resolve).and_return(nil)
    end

    it "returns decomposition instructions when scope analysis triggers decomposition" do
      large_body = <<~TEXT
        ## Feature: User Notification System

        Redesign the notification system to support multiple channels.

        ### Requirements
        1. Create database migrations for notification preferences
        2. Build service layer for dispatching notifications
        3. Add API endpoints for managing preferences
        4. Build dashboard UI for notification history
        5. Add background jobs for async delivery
        6. Implement caching for notification templates
      TEXT
      decompose_issue = create(:issue, project: project, body: large_body)
      run = create(:agent_run, :create_issue_goal, project: project, issue: decompose_issue)

      result = activity.send(:decomposition_instructions_for, run)

      expect(result).to include("Feature Decomposition")
      expect(result).to include("multi-issue-plan-start")
      expect(result).to include("do NOT create any GitHub issue directly")
      expect(result).to include("paid:dependencies:start")
    end

    it "returns empty string when scope analysis does not trigger decomposition" do
      small_issue = create(:issue, project: project, body: "Fix the login button color")
      run = create(:agent_run, :create_issue_goal, project: project, issue: small_issue)

      result = activity.send(:decomposition_instructions_for, run)

      expect(result).to eq("")
    end

    it "returns empty string when issue has no-decompose label" do
      large_body = <<~TEXT
        Redesign the notification system with models, services, controllers,
        views, background jobs, caching, and authentication. Step 1: create
        migrations. Step 2: build services. Step 3: add API endpoints.
      TEXT
      no_decompose_issue = create(:issue, project: project, body: large_body, labels: [ "no-decompose" ])
      run = create(:agent_run, :create_issue_goal, project: project, issue: no_decompose_issue)

      result = activity.send(:decomposition_instructions_for, run)

      expect(result).to eq("")
    end

    it "returns empty string when issue has no body" do
      no_body_issue = create(:issue, project: project, body: nil)
      run = create(:agent_run, :create_issue_goal, project: project, issue: no_body_issue)

      result = activity.send(:decomposition_instructions_for, run)

      expect(result).to eq("")
    end

    it "returns empty string when agent run has no issue" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: nil)

      result = activity.send(:decomposition_instructions_for, run)

      expect(result).to eq("")
    end
  end

  describe "A/B test goal prompt assignment" do
    let(:large_decomposition_body) do
      <<~TEXT
        ## Feature: User Notification System

        Redesign the notification system to support multiple channels.

        ### Requirements
        1. Create database migrations for notification preferences
        2. Build service layer for dispatching notifications
        3. Add API endpoints for managing preferences
        4. Build dashboard UI for notification history
        5. Add background jobs for async delivery
        6. Implement caching for notification templates
      TEXT
    end

    it "assigns a running test before rendering the issue-goal prompt" do # @spec PROMPT-EVOLUTION-003
      run = create(:agent_run, :create_issue_goal, project: project)
      ab_test = create_running_ab_test(slug: described_class::ISSUE_GOAL_PROMPT_SLUG)

      prompt = activity.send(:augment_prompt_for_issue_goal, run, "Create a roadmap issue")

      assignment = AbTestAssignment.find_by!(ab_test: ab_test, agent_run: run)
      assigned_version = assignment.ab_test_variant.prompt_version

      expect(prompt).to include(assigned_version.render(base_prompt: "Create a roadmap issue", repo: project.full_name))
      expect(prompt).to include("Do NOT reply by asking the user to provide the issue type, title, description,")
      expect(run.reload.prompt_version).to eq(assigned_version)
    end

    it "uses an assigned issue-goal variant prompt version" do # @spec PROMPT-EVOLUTION-003
      run = create(:agent_run, :create_issue_goal, project: project)
      variant_version = create_ab_test_assignment(
        slug: described_class::ISSUE_GOAL_PROMPT_SLUG,
        agent_run: run,
        variant_template: "variant {{base_prompt}} {{repo}}"
      )

      prompt = activity.send(:augment_prompt_for_issue_goal, run, "Create a roadmap issue")

      expect(prompt).to include("variant Create a roadmap issue #{project.full_name}")
      expect(prompt).to include("Do NOT reply by asking the user to provide the issue type, title, description,")
      expect(run.reload.prompt_version).to eq(variant_version)
    end

    it "appends drafting and decomposition instructions for assigned issue-goal variants that predate them" do
      decompose_issue = create(:issue, project: project, body: large_decomposition_body)
      run = create(:agent_run, :create_issue_goal, project: project, issue: decompose_issue)
      create_ab_test_assignment(
        slug: described_class::ISSUE_GOAL_PROMPT_SLUG,
        agent_run: run,
        variant_template: "variant {{base_prompt}} {{repo}}"
      )

      prompt = activity.send(:augment_prompt_for_issue_goal, run, "Create a roadmap issue")

      expect(prompt).to include("variant Create a roadmap issue #{project.full_name}")
      expect(prompt).to include("Do NOT reply by asking the user to provide the issue type, title, description,")
      expect(prompt).to include("Feature Decomposition")
      expect(prompt).to include("do NOT create any GitHub issue directly")
    end

    it "uses an assigned review-goal variant prompt version" do
      run = create(:agent_run, :review_goal, project: project)
      variant_version = create_ab_test_assignment(
        slug: described_class::REVIEW_GOAL_PROMPT_SLUG,
        agent_run: run,
        variant_template: "review {{base_prompt}} {{repo}} {{pr_number}}"
      )

      prompt = activity.send(:augment_prompt_for_review_goal, run, "Review the branch")

      expect(prompt).to start_with("review Review the branch #{project.full_name} #{run.source_pull_request_number}")
      expect(prompt).to include("Review Depth: Balanced")
      expect(run.reload.prompt_version).to eq(variant_version)
    end

    it "uses an assigned enhance-issue variant prompt version" do
      run = create(:agent_run, :enhance_issue_goal, project: project, issue: issue)
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: run, agent_run_id: run.id)
        .and_return(content: "")
      variant_version = create_ab_test_assignment(
        slug: described_class::ENHANCE_ISSUE_GOAL_PROMPT_SLUG,
        agent_run: run,
        variant_template: "enhance {{base_prompt}} {{repo}} {{issue_number}}"
      )

      prompt = activity.send(:augment_prompt_for_enhance_issue_goal, run, "Improve the issue")

      expect(prompt).to eq("enhance Improve the issue #{project.full_name} #{issue.github_number}")
      expect(run.reload.prompt_version).to eq(variant_version)
    end

    it "keeps using an existing assignment after the test stops running" do
      run = create(:agent_run, :create_issue_goal, project: project)
      variant_version = create_ab_test_assignment(
        slug: described_class::ISSUE_GOAL_PROMPT_SLUG,
        agent_run: run,
        variant_template: "assigned {{base_prompt}} {{repo}}",
        status: "completed"
      )
      variant_version.prompt.update!(active: false)

      prompt = activity.send(:augment_prompt_for_issue_goal, run, "Create a roadmap issue")

      expect(prompt).to include("assigned Create a roadmap issue #{project.full_name}")
      expect(prompt).to include("Do NOT reply by asking the user to provide the issue type, title, description,")
      expect(run.reload.prompt_version).to eq(variant_version)
    end
  end

  # @spec PROMPT-ASSEMBLY-008, PROMPT-ASSEMBLY-009, PROMPT-ASSEMBLY-010, PROMPT-ASSEMBLY-016
  describe "#augment_prompt_for_goal assembly routing" do
    before do
      FeatureFlags.flipper.features.each(&:remove)
      allow(Prompt).to receive(:resolve).and_return(nil)
    end

    it "uses legacy goal augmentation by default" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Create the issue")

      expect(fallback).to be_nil
      expect(prompt).to include("CREATE A GITHUB ISSUE")
      expect(run.reload.prompt_builder).to eq("legacy_prompt_builder")
      expect(run.prompt_assembly_provenance).to be_nil
    end

    it "preserves a prepared legacy cohort when the flag is enabled before execution" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)
      run.record_prompt_builder!("legacy_prompt_builder")

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Create the issue")

      expect(fallback).to be_nil
      expect(prompt).to include("CREATE A GITHUB ISSUE")
      expect(run.reload.prompt_builder).to eq("legacy_prompt_builder")
      expect(run.prompt_assembly_provenance).to be_nil
    end

    it "preserves a prepared PromptAssembly cohort when the flag is disabled before execution" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)
      run.record_prompt_builder!("prompt_assembly")

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Create the issue")

      expect(fallback).to be_nil
      expect(prompt).to include("CREATE A GITHUB ISSUE")
      expect(run.reload.prompt_builder).to eq("prompt_assembly")
      expect(run.prompt_assembly_provenance["sections"].map { |s| s["key"] }).to include("goal.create_issue")
    end

    it "routes create-issue through PromptAssembly and records provenance with a digest when enabled" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Create the issue")

      expect(fallback).to be_nil
      expect(prompt).to include("CREATE A GITHUB ISSUE")
      expect(run.reload.prompt_builder).to eq("prompt_assembly")
      provenance = run.reload.prompt_assembly_provenance
      expect(provenance["digest"]).to match(/\A[0-9a-f]{64}\z/)
      expect(provenance["sections"].map { |s| s["key"] }).to include("goal.create_issue")
      goal_section = provenance["sections"].find { |s| s["key"] == "goal.create_issue" }
      expect(goal_section["required"]).to be true
    end

    it "does not fail legacy augmentation when prompt-builder metadata recording fails" do
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)
      allow(run).to receive(:record_prompt_builder!)
        .and_raise(ActiveRecord::ActiveRecordError, "write failed")

      expect {
        prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Create the issue")
        expect(fallback).to be_nil
        expect(prompt).to include("CREATE A GITHUB ISSUE")
      }.not_to raise_error
    end

    it "does not fail PromptAssembly augmentation when prompt-builder metadata recording fails" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)
      allow(run).to receive(:record_prompt_builder!)
        .and_raise(ActiveRecord::ActiveRecordError, "write failed")

      expect {
        prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Create the issue")
        expect(fallback).to be_nil
        expect(prompt).to include("CREATE A GITHUB ISSUE")
      }.not_to raise_error
    end

    it "routes review through PromptAssembly and records provenance" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :review_goal, project: project)

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Review the branch")

      expect(fallback).to be_nil
      expect(prompt).to include("REVIEW A PULL REQUEST")
      provenance = run.reload.prompt_assembly_provenance
      expect(provenance["sections"].map { |s| s["key"] }).to include("goal.review")
    end

    it "routes enhance-issue through PromptAssembly and records provenance" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :enhance_issue_goal, project: project, issue: issue)
      allow(Knowledge::ContextBundle::Build).to receive(:call)
        .with(issue: issue, project: project, agent_run: run, agent_run_id: run.id)
        .and_return(content: "")

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Enhance this issue")

      expect(fallback).to be_nil
      expect(prompt).to include("ENHANCE AN EXISTING ISSUE")
      provenance = run.reload.prompt_assembly_provenance
      expect(provenance["sections"].map { |s| s["key"] }).to include("goal.enhance_issue")
    end

    it "routes interactive verification through PromptAssembly as a separate section" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project)
      allow(AgentRuns::VerificationPrompt).to receive(:call).and_return(
        AgentRuns::VerificationPrompt::Section.new(
          content: "# Interactive Verification\nself-check", fallback_result: nil
        )
      )

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Implement the feature")

      expect(fallback).to be_nil
      expect(prompt).to include("# Interactive Verification")
      provenance = run.reload.prompt_assembly_provenance
      keys = provenance["sections"].map { |s| s["key"] }
      expect(keys).to include("task.base", "verification.interactive")
      verification = provenance["sections"].find { |s| s["key"] == "verification.interactive" }
      expect(verification["required"]).to be true
    end

    it "records provenance for goals without a migrated wrapper" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :create_feature_goal, project: project)

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, "Build the feature")

      expect(fallback).to be_nil
      expect(prompt).to eq("Build the feature")
      provenance = run.reload.prompt_assembly_provenance
      expect(provenance["sections"].map { |s| s["key"] }).to eq([ "task.base" ])
    end

    it "does not leak section bodies into recorded provenance" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      run = create(:agent_run, :create_issue_goal, project: project, issue: issue)

      activity.send(:augment_prompt_for_goal, run, "Create the issue")

      expect(run.reload.prompt_assembly_provenance.to_s).not_to include("CREATE A GITHUB ISSUE")
    end

    it "preserves issue prompt provenance when goal-level assembly is recorded later" do
      FeatureFlags.enable!(:prompt_assembly, project: project)
      goal_issue = create(
        :issue,
        project: project,
        title: "Preserve prompt provenance",
        github_number: issue.github_number + 1,
        github_creator_login: issue.github_creator_login,
        body: issue.body
      )
      run = create(:agent_run, project: project, issue: goal_issue, goal: "create_pr")
      github_client = instance_double(GithubClient, issue_comments: [])
      allow(GithubClient).to receive(:new).and_return(github_client)

      run.effective_prompt
      issue_provenance = run.reload.issue_prompt_assembly_provenance

      prompt, fallback = activity.send(:augment_prompt_for_goal, run, run.effective_prompt)

      expect(fallback).to be_nil
      expect(prompt).to be_present
      expect(run.reload.issue_prompt_assembly_provenance).to eq(issue_provenance)
      expect(run.prompt_assembly_provenance["sections"].map { |s| s["key"] }).to eq([ "task.base" ])
    end
  end

  describe "#build_runner_order" do
    # @spec RUNNER-FALLBACK-016
    it "does not replace a missing selected-only runner with a default" do
      primary = user.runners.find_by!(runner_key: "claude")
      agent_run.update!(runner: primary, external_metadata: { "runner_selection_mode" => "selected_only" })
      agent_run.update_column(:runner_id, nil)
      agent_run.reload
      user.settings.update!(fallback_enabled: true)

      expect(activity.send(:build_runner_order, agent_run, user.settings)).to be_empty
    end

    # @spec RUNNER-FALLBACK-016
    it "keeps a selected-only run on its saved runner despite enabled fallbacks" do
      primary = user.runners.find_by!(runner_key: "claude")
      alternate = create(:runner, user: user, runner_key: "codex")
      agent_run.update!(runner: primary, external_metadata: { "runner_selection_mode" => "selected_only" })
      user.settings.update!(fallback_enabled: true, fallback_runners: [ alternate.routing_key ])

      expect(activity.send(:build_runner_order, agent_run, user.settings)).to eq([ primary.routing_key ])
      expect(activity.instance_variable_get(:@rate_limit_fallbacks)).to eq({})
      expect(activity.send(:fallback_to_default_runner?, agent_run)).to be(false)
    end

    # @spec DIRECT-OUTBOUND-CATALOG-014
    it "excludes a rate-limit fallback runner whose provider retired its direct API" do
      primary = user.runners.find_by!(runner_key: "claude")
      retired_runner = RetiredApiProviders.create_runner(user: user)
      retired_runner.update_column(:fallback_role, "rate_limit_fallback")
      agent_run.update!(runner: primary)
      user.settings.update!(fallback_enabled: false)

      activity.send(:build_runner_order, agent_run, user.settings)

      expect(activity.instance_variable_get(:@rate_limit_fallbacks).values.flatten)
        .not_to include(retired_runner.routing_key)
    end

    def record_runner_quota!(runner_name:, remaining:, checked_at:)
      user.runner_states.find_or_create_by!(runner_name: runner_name).record_quota_status!(
        remaining: remaining,
        limit: 1000,
        reset_at: 1.hour.from_now,
        unit: "tokens",
        available: true,
        source: "provider",
        checked_at: checked_at
      )
    end

    it "preserves routing-key fallback entries for agent-type runs" do
      api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
      opencode_runner = create_opencode_runner_entry(
        user: user,
        api_key: api_key,
        name: "Kimi K2.5",
        model: "moonshotai/kimi-k2-0905"
      )
      user.settings.update!(fallback_enabled: true, fallback_runners: [ opencode_runner.routing_key ])

      runners = activity.send(:build_runner_order, agent_run, user.settings)

      expect(runners).to eq([ "claude_code", opencode_runner.routing_key ])
    end

    it "wraps saved fallback order after the active primary runner entry" do
      claude = user.runners.find_by!(runner_key: "claude")
      cursor = create(:runner, user: user, runner_key: "cursor")
      gemini = create(:runner, user: user, runner_key: "gemini")
      provider_run = create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project,
        issue: create(:issue, project: project), runner: cursor, agent_type: "cursor", container_id: "abc123")
      user.settings.update!(fallback_enabled: true,
        fallback_runners: [ claude.routing_key, cursor.routing_key, gemini.routing_key ])

      runners = activity.send(:build_runner_order, provider_run, user.settings)

      expect(runners).to eq([ cursor.routing_key, gemini.routing_key, claude.routing_key ])
    end

    it "filters an explicitly selected runner that is no longer container executable" do
      copilot_provider = create(:runner, user: user, runner_key: "copilot")
      codex_provider = create(:runner, user: user, runner_key: "codex")
      agent_run.update!(runner: copilot_provider, agent_type: "copilot")
      user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_provider.routing_key ])
      allow(RunnerSupport).to receive(:container_executable_runner_key?).and_call_original
      allow(RunnerSupport).to receive(:container_executable_runner_key?).with("copilot").and_return(false)

      runners = activity.send(:build_runner_order, agent_run, user.settings)

      expect(runners).to eq([ codex_provider.routing_key, user.runners.find_by!(runner_key: "claude").routing_key ])
      expect(runners).not_to include(copilot_provider.routing_key)
    end

    it "falls back to a runnable default when a saved runner is no longer container executable" do
      copilot_provider = create(:runner, user: user, runner_key: "copilot")
      agent_run.update!(runner: copilot_provider, agent_type: "copilot")
      user.settings.update!(fallback_enabled: false)
      allow(RunnerSupport).to receive(:container_executable_runner_key?).and_call_original
      allow(RunnerSupport).to receive(:container_executable_runner_key?).with("copilot").and_return(false)

      runners = activity.send(:build_runner_order, agent_run, user.settings)

      expect(runners).to eq([ user.runners.find_by!(runner_key: "claude").routing_key ])
      expect(runners).not_to include(copilot_provider.routing_key)
    end

    it "keeps a runnable non-default agent type when no runner is saved" do
      allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude codex])
      agent_run.update!(runner: nil, agent_type: "codex")
      user.settings.update!(fallback_enabled: false)

      runners = activity.send(:build_runner_order, agent_run, user.settings)

      expect(runners).to eq([ "codex" ])
    end

    it "drops stale default-runner entries and keeps the first runnable fallback" do
      allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[codex])
      agent_run.update!(runner: nil, agent_type: "claude_code")
      # Persist a stale saved default plus fallback flag exactly as they could
      # exist from older settings before runner availability changed.
      user.settings.assign_attributes(fallback_enabled: false, default_agent_runner: "claude")
      user.settings.save!(validate: false)

      runners = activity.send(:build_runner_order, agent_run, user.settings)

      expect(runners).to eq([ "codex" ])
    end

    context "with tier-based pre-filtering" do
      it "keeps only runners that support the selected tier" do
        llm_model = create(:llm_model, model_id: "glm-5.1", provider: "zai_coding", tier: "mid")
        create(:model_selection, agent_run: agent_run, llm_model: llm_model, tier: "mid")

        api_key = create(:runner_api_key, user: user, api_service_type: "zai_coding")
        kilocode_runner = create_kilocode_runner_entry(
          user: user,
          api_key: api_key,
          name: "Kilocode GLM 5.1",
          model: "glm-5.1",
          api_provider: "zai_coding"
        )
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ kilocode_runner.routing_key, codex_runner.routing_key ]
        )

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners).to include(kilocode_runner.routing_key)
        expect(runners).not_to include(codex_runner.routing_key)
      end

      it "includes direct-outbound runners that support the requested tier with their native model" do
        llm_model = create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid")
        create(:model_selection, agent_run: agent_run, llm_model: llm_model, tier: "mid")

        api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
        mismatched_runner = create_opencode_runner_entry(
          user: user, api_key: api_key,
          name: "Kimi K2", model: "moonshotai/kimi-k2-0905"
        )
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ mismatched_runner.routing_key, codex_runner.routing_key ]
        )

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners).to include(mismatched_runner.routing_key)
        expect(runners).not_to include(codex_runner.routing_key)
      end

      it "preserves all runners when no model is selected" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ codex_runner.routing_key ]
        )

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners).to include("claude_code")
        expect(runners).to include(codex_runner.routing_key)
      end

      it "returns no runners when none support the selected tier" do
        llm_model = create(:llm_model, model_id: "exotic-model-99", provider: "exotic_provider", tier: "high")
        create(:model_selection, agent_run: agent_run, llm_model: llm_model, tier: "high")

        user.settings.update!(fallback_enabled: false)

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners).to eq([])
      end

      # @spec RUNNER-FALLBACK-024 — an explicit per-run model request is
      # revalidated per candidate against the exact pinned model, so the generic
      # catalog-tier filter must not drop a runner that lacks the model's tier
      # configuration; otherwise the run fails with NoTierCapableRunner instead
      # of reaching the exact-model revalidation.
      it "keeps runners for an explicit per-run model request lacking the model's tier config" do
        requested = create(:llm_model, model_id: "glm-5.1", provider: "zai_coding", tier: "high")
        explicit_run = create(:agent_run, :with_git_context, project: project, issue: issue,
          container_id: "explicit123", requested_model: requested.model_id, requested_model_source: "explicit")
        create(:model_selection, agent_run: explicit_run, llm_model: requested, tier: "high")
        allow(AgentRun).to receive(:find).with(explicit_run.id).and_return(explicit_run)

        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_runner.routing_key ])

        runners = activity.send(:build_runner_order, explicit_run, user.settings)

        expect(runners).to include("claude_code")
        expect(runners).to include(codex_runner.routing_key)
      end
    end

    context "with issue-aware provider switching" do
      it "promotes untried runners ahead of previously failed runners" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_runner.routing_key ])

        # Simulate a prior run for the same issue where claude_code failed
        create(:agent_run, :failed, project: project, issue: issue, goal: "create_pr",
          runners_attempted: [
            { "runner" => "claude_code", "success" => false, "error_type" => "error" }
          ])

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        # codex (0 failures) should be promoted ahead of claude_code (1 failure)
        expect(runners.first).to eq(codex_runner.routing_key)
        expect(runners).to include("claude_code")
      end

      it "preserves original order when no prior failures exist" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_runner.routing_key ])

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        # claude_code is the primary; no failures so original order is preserved
        expect(runners.first).to eq("claude_code")
        expect(runners.second).to eq(codex_runner.routing_key)
      end

      it "does not reorder when there is only one runner" do
        user.settings.update!(fallback_enabled: false)

        create(:agent_run, :failed, project: project, issue: issue, goal: "create_pr",
          runners_attempted: [
            { "runner" => "claude_code", "success" => false, "error_type" => "error" }
          ])

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners.size).to eq(1)
      end

      it "does not reorder for runs without an issue" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_runner.routing_key ])

        issueless_run = create(:agent_run, :with_custom_prompt, project: project, issue: nil,
          container_id: "xyz789")
        allow(AgentRun).to receive(:find).with(issueless_run.id).and_return(issueless_run)

        create(:agent_run, :failed, project: project, issue: nil, goal: "create_pr",
          custom_prompt: "some prompt",
          runners_attempted: [
            { "runner" => "claude_code", "success" => false, "error_type" => "error" }
          ])

        runners = activity.send(:build_runner_order, issueless_run, user.settings)

        # No issue_id means no reordering — claude_code stays first
        expect(runners.first).to eq("claude_code")
      end

      it "uses stable sort: runners with equal failure counts keep original order" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        gemini_runner = create(:runner, user: user, runner_key: "gemini")
        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ codex_runner.routing_key, gemini_runner.routing_key ]
        )

        # Both claude_code and codex have failed once; gemini is untried
        create(:agent_run, :failed, project: project, issue: issue, goal: "create_pr",
          runners_attempted: [
            { "runner" => "claude_code", "success" => false, "error_type" => "error" },
            { "runner" => "codex", "success" => false, "error_type" => "error" }
          ])

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        # gemini (0 failures) should come first
        expect(runners.first).to eq(gemini_runner.routing_key)
        # claude_code and codex (1 failure each) follow in their original order
        expect(runners[1]).to eq("claude_code")
        expect(runners[2]).to eq(codex_runner.routing_key)
      end
    end

    context "with quota-aware runner ordering" do
      # @spec RUNNER-QUOTA-003
      it "promotes a fallback runner with more fresh quota headroom when the primary is near exhaustion" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_runner.routing_key ])

        record_runner_quota!(runner_name: "claude", remaining: 100, checked_at: 5.minutes.ago)
        record_runner_quota!(runner_name: "codex", remaining: 800, checked_at: 5.minutes.ago)

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners.first).to eq(codex_runner.routing_key)
        expect(runners.second).to eq("claude_code")
      end

      # @spec RUNNER-QUOTA-004
      it "ignores stale proactive quota data and preserves the reactive order" do
        codex_runner = create(:runner, user: user, runner_key: "codex")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ codex_runner.routing_key ])

        record_runner_quota!(runner_name: "claude", remaining: 100, checked_at: 2.hours.ago)
        record_runner_quota!(runner_name: "codex", remaining: 800, checked_at: 5.minutes.ago)

        runners = activity.send(:build_runner_order, agent_run, user.settings)

        expect(runners.first).to eq("claude_code")
        expect(runners.second).to eq(codex_runner.routing_key)
      end
    end
  end

  def build_opencode_context(user, api_provider: "openrouter", model: "moonshotai/kimi-k2-0905", service_type: "openrouter", api_key: "sk-openrouter-secret")
    provider_api_key = create(:runner_api_key, user: user, api_service_type: service_type, api_key: api_key)
    runner = create_opencode_provider_entry(user: user, api_key: provider_api_key, name: nil, model: model, api_provider: api_provider)

    described_class::CommandContext.new(
      runner_candidate: runner.routing_key,
      runner: "opencode",
      user: user
    )
  end

  def build_kilocode_context(user)
    api_key = create(:runner_api_key, user: user, api_service_type: "anthropic", api_key: "sk-anthropic-secret")
    runner = create(
      :runner,
      user: user,
      auth_type: "api_key",
      provider_api_key: api_key,
      runner_key: "kilocode",
      name: "Kilocode Claude",
      config: { "kilocode" => { "api_provider" => "anthropic", "model" => "claude-sonnet-4-20250514" } }
    )

    described_class::CommandContext.new(
      runner_candidate: runner.routing_key,
      runner: "kilocode",
      user: user
    )
  end

  def expect_opencode_fallback_execution(opencode_runner)
    allow(activity).to receive(:run_lid_coherence_check)
    call_count = 0
    expect(container_service).to receive(:execute).twice do |command, **opts|
      call_count += 1
      if call_count == 1
        rate_limit_failure
      else
        expect(command[0..5]).to eq([ "env", "-u", "OPENAI_HEADER_X_AGENT_RUN_ID", "-u", "OPENAI_HEADER_X_PROXY_TOKEN", "opencode" ])
        expect(command[6]).to eq("run")
        expect(opts[:env]).to include("OPENAI_BASE_URL" => "https://openrouter.ai/api/v1")
        expect(opts[:preparation].file_writes.first.path).to eq("~/.config/opencode/opencode.json")
        exec_success
      end
    end

    result = activity.execute(agent_run_id: agent_run.id)

    expect(result[:success]).to be true
    expect(result[:final_runner]).to eq(opencode_runner.routing_key)
    expect(agent_run.reload.final_runner).to eq(opencode_runner.routing_key)
  end

  def expect_opencode_runtime_execute_calls(execute_calls)
    # The primary runner preflight retries once on timeout before the fallback
    # kicks in: call 1 + call 2 are both primary-runner preflight attempts.
    # Calls 3 and 4 are the opencode preflight and main execution respectively.
    expect(execute_calls.length).to eq(4)
    expect(execute_calls.third.first[0..6]).to eq([ "env", "-u", "OPENAI_HEADER_X_AGENT_RUN_ID", "-u", "OPENAI_HEADER_X_PROXY_TOKEN", "opencode", "run" ])
    expect(execute_calls.fourth.first[0..6]).to eq([ "env", "-u", "OPENAI_HEADER_X_AGENT_RUN_ID", "-u", "OPENAI_HEADER_X_PROXY_TOKEN", "opencode", "run" ])
    expect(execute_calls.third.second[:env]).to include("OPENAI_BASE_URL" => "https://openrouter.ai/api/v1")
    expect(execute_calls.fourth.second[:env]).to include("OPENAI_BASE_URL" => "https://openrouter.ai/api/v1")
    third_config = JSON.parse(execute_calls.third.second[:preparation].file_writes.first.content)
    fourth_config = JSON.parse(execute_calls.fourth.second[:preparation].file_writes.first.content)

    expect(third_config).to include("model" => "openrouter/moonshotai/kimi-k2-0905")
    expect(third_config.dig("provider", "openrouter", "options", "extraBody", "provider")).to eq(
      "data_collection" => "allow"
    )
    expect(fourth_config).to include("model" => "openrouter/moonshotai/kimi-k2-0905")
    expect(fourth_config.dig("provider", "openrouter", "options", "extraBody", "provider")).to eq(
      "data_collection" => "allow"
    )
  end

  def expect_resolved_model_attempts(agent_run, opencode_runner)
    expect(agent_run.runners_attempted).to contain_exactly(
      hash_including(
        "runner" => "claude_code",
        "success" => false,
        "error_type" => "preflight_timeout",
        "resolved_model_id" => "claude-sonnet-4-6",
        "resolution_source" => "default"
      ),
      hash_including(
        "runner" => opencode_runner.routing_key,
        "success" => true,
        "resolved_model_id" => "moonshotai/kimi-k2-0905",
        "resolved_provider_id" => opencode_runner.id,
        "resolution_source" => "runner"
      )
    )
  end

  def expect_timeout_fallback_recovery(agent_run)
    expect(agent_run.runners_attempted).to contain_exactly(
      hash_including(
        "runner" => "claude_code",
        "success" => false,
        "error_type" => "timeout",
        "diagnostics" => hash_including(
          "timeout_type" => "wall_clock",
          "elapsed_seconds" => 901.2,
          "effective_timeout_seconds" => AGENT_TIMEOUT_DEFAULT
        )
      ),
      hash_including("runner" => "cursor", "success" => true)
    )
    expect(agent_run.runner_switches).to eq(1)
    expect(agent_run.container_id).to eq("reprovisioned-123")
    expect(git_ops).to have_received(:clone_and_restore_branch).with(
      branch_name: agent_run.branch_name,
      base_commit_sha: agent_run.base_commit_sha,
      pull_request_number: agent_run.source_pull_request_number
    )
    expect(git_ops).to have_received(:install_artifact_excludes)
    expect(git_ops).to have_received(:install_git_hooks)
    expect(git_ops).to have_received(:install_co_author_hook)
  end

  def expect_same_provider_rate_limit_fallback_execution(fallback_provider)
    allow(activity).to receive(:run_lid_coherence_check)
    logger = instance_double(ActiveSupport::Logger, info: nil, warn: nil, error: nil)
    allow(activity).to receive(:logger).and_return(logger)

    allow(container_service).to receive(:execute).twice do |command, **opts|
      if command[2].include?("PAID_CLAUDE_SUBSCRIPTION_AUTH")
        expect(command[0..1]).to eq(%w[sh -c])
        expect(Shellwords.split(command[2])).to include("claude")
        rate_limit_failure
      else
        expect(command[0..1]).to eq(%w[sh -c])
        expect(command[2]).to include('ANTHROPIC_BASE_URL="$PAID_PROXY_URL/api/proxy/anthropic"')
        expect(command[2]).to include('ANTHROPIC_HEADER_X_AGENT_RUN_ID="$AGENT_RUN_ID"')
        expect(command[2]).to include('ANTHROPIC_HEADER_X_PROXY_TOKEN="$PROXY_TOKEN"')
        expect(command[2]).to include('ANTHROPIC_API_KEY="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN"')
        expect(command[2]).not_to include("sk-fallback-secret")
        expect(opts[:env]).to include("PAID_PROVIDER_ID" => fallback_provider.id.to_s)
        exec_success
      end
    end
    allow(git_ops).to receive(:has_changes_since?).and_return(false)

    result = activity.execute(agent_run_id: agent_run.id)

    expect(result[:success]).to be true
    expect(result[:final_runner]).to eq(fallback_provider.routing_key)
    expect(agent_run.reload.final_runner).to eq(fallback_provider.routing_key)
    expect(agent_run.runners_attempted.map { |attempt| attempt["runner"] }).to eq([ "claude_code", fallback_provider.routing_key ])
    expect(agent_run.runner_switches).to eq(1)
    expect(logger).to have_received(:info).with(
      hash_including(
        message: "agent_execution.rate_limit_fallback_available",
        runner: "claude",
        agent_run_id: agent_run.id,
        fallback_runners: [ fallback_provider.routing_key ]
      )
    )
  end

  def create_claude_rate_limit_fallback_provider(api_key: "sk-fallback-secret")
    create(
      :runner,
      :rate_limit_fallback,
      user: user,
      runner_key: "claude",
      provider_api_key: create(:runner_api_key, user: user, api_service_type: "anthropic", api_key: api_key),
      enabled_for_agent_runs: true,
      enabled_for_fallback: true,
      name: "Claude API Key"
    )
  end

  def create_opencode_runner_entry(user:, api_key:, name:, model:, api_provider: "openrouter")
    create(
      :runner,
      user: user,
      runner_key: "opencode",
      auth_type: "api_key",
      provider_api_key: api_key,
      name: name || "",
      enabled_for_agent_runs: true,
      config: { "opencode" => { "api_provider" => api_provider, "model" => model } }
    ).tap do |runner|
      runner.update!(tier_models: LlmModel::TIERS.to_h do |tier|
        [ tier, { "model_id" => model, "provider_id" => runner.id } ]
      end)
    end
  end

  alias_method :create_opencode_provider_entry, :create_opencode_runner_entry

  def create_openrouter_free_runner(user:, api_key:, model:)
    create(
      :runner,
      user: user,
      runner_key: "opencode",
      auth_type: "api_key",
      provider_api_key: api_key,
      config: { "opencode" => { "api_provider" => "openrouter", "model_policy" => "free" } },
      tier_model_ids: LlmModel::TIERS.index_with { model }
    ).tap do |runner|
      runner.update!(tier_models: LlmModel::TIERS.index_with { { "model_id" => model, "provider_id" => runner.id } })
    end
  end

  def create_free_policy_opencode_runner(user:, api_key:, model_id:)
    create(
      :runner,
      user: user,
      runner_key: "opencode",
      auth_type: "api_key",
      provider_api_key: api_key,
      enabled_for_chat: false,
      config: { "opencode" => { "api_provider" => "openrouter", "model_policy" => "free" } },
      tier_model_ids: LlmModel::TIERS.index_with { model_id }
    )
  end

  def expect_openrouter_runtime(runtime, model_id:, api_key:, provider_routing:)
    aggregate_failures do
      expect(runtime.model).to eq("openrouter/#{model_id}")
      expect(runtime.api_provider).to eq("openrouter")
      expect(runtime.env).to include(
        "OPENROUTER_API_KEY" => api_key,
        "OPENAI_BASE_URL" => "https://openrouter.ai/api/v1"
      )
      expect(runtime.privacy_routing).to eq(provider_routing.fetch("openrouter"))
      expect(runtime.metadata[:config]).not_to have_key("provider")
    end
  end

  def create_low_only_openrouter_free_runner(user:)
    api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
    free_model = create(
      :llm_model,
      :free,
      model_id: "openrouter/sonoma-sky-alpha",
      provider: Runner::OPENROUTER_FREE_MODEL_PROVIDER,
      tier: "low"
    )

    create_openrouter_free_runner(user: user, api_key: api_key, model: free_model.model_id).tap do |runner|
      runner.update!(tier_models: { "low" => runner.tier_models.fetch("low") })
    end
  end

  def build_openrouter_free_run(project:, model:, data_classification:)
    run = create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project, issue: create(:issue, project: project))
    project_stub = Struct.new(:data_classification).new(data_classification)
    selection_stub = Struct.new(:tier, :llm_model).new("mid", model)
    allow(run).to receive_messages(project: project_stub, model_selection: selection_stub)
    run
  end

  def create_kilocode_runner_entry(user:, api_key:, name:, model:, api_provider:)
    create(
      :runner,
      user: user,
      auth_type: "api_key",
      provider_api_key: api_key,
      runner_key: "kilocode",
      name: name,
      config: { "kilocode" => { "api_provider" => api_provider, "model" => model } },
      tier_models: {
        "mid" => { "model_id" => model, "provider_id" => 17 }
      }
    )
  end

  def create_migrated_pareto_runner(user:, api_key:)
    create(
      :runner,
      user: user,
      runner_key: "opencode",
      auth_type: "api_key",
      provider_api_key: api_key,
      enabled_for_agent_runs: true,
      enabled_for_chat: false,
      enabled_for_fallback: false,
      config: { "opencode" => { "model_policy" => "specific", "model" => "openrouter/pareto-code" } }
    )
  end

  def create_low_only_opencode_runner(user:, name:)
    api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
    create_opencode_runner_entry(
      user: user,
      api_key: api_key,
      name: name,
      model: "moonshotai/kimi-k2-0905"
    ).tap do |runner|
      runner.update!(tier_models: {
        "low" => { "model_id" => "moonshotai/kimi-k2-0905", "provider_id" => runner.id }
      })
    end
  end

  def configure_single_compatible_opencode_runner(agent_run:, user:)
    llm_model = create(:llm_model, model_id: "moonshotai/kimi-k2-0905", provider: "openrouter")
    create(:model_selection, agent_run: agent_run, llm_model: llm_model)

    allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude codex opencode])

    api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
    kimi_runner = create_opencode_runner_entry(
      user: user,
      api_key: api_key,
      name: "Kimi K2",
      model: "moonshotai/kimi-k2-0905"
    )
    codex_runner = create(:runner, user: user, runner_key: "codex")

    user.settings.update!(
      fallback_enabled: true,
      fallback_runners: [ kimi_runner.routing_key, codex_runner.routing_key ]
    )

    kimi_runner
  end

  def expect_change_detection_retry_logs(logger, operation:)
    expect(logger).to have_received(:warn).with(hash_including(
      message: "agent_execution.change_detection_retry",
      operation: operation,
      attempt: 1
    ))
    expect(logger).to have_received(:warn).with(hash_including(
      message: "agent_execution.change_detection_retry",
      operation: operation,
      attempt: 2
    ))
    expect(logger).to have_received(:error).with(hash_including(
      message: "agent_execution.change_detection_failed",
      operation: operation,
      attempt: 3,
      transient: true
    ))
  end

  def expect_non_retryable_post_run_error(error, operation:)
    expect(error).to be_a(Temporalio::Error::ApplicationError)
    expect(error.type).to eq(Activities::RunAgentActivity::POST_RUN_BOOKKEEPING_ERROR_TYPE)
    expect(error.non_retryable).to be(true)
    expect(error.message).to include("Post-run #{operation} failed after 3 attempts")
  end

  def codex_auth_expired_output
    Containers::Provision::Result.failure(
      error: "exit 1",
      stdout: "",
      stderr: <<~STDERR,
        ERROR codex_core::auth: Failed to refresh token: 401 Unauthorized
        "message": "Your refresh token has already been used to generate a new access token. Please try signing in again."
        "code": "refresh_token_reused"
        ERROR codex_core::auth: Failed to refresh token: Your access token could not be refreshed because your refresh token was already used. Please log out and sign in again.
      STDERR
      exit_code: 1
    )
  end

  def codex_mcp_tool_output(
    content:,
    arguments: { query: "authentication_error" },
    structured_content: nil,
    error: nil,
    status: "completed"
  )
    JSON.generate(
      type: "item.completed",
      item: {
        type: "mcp_tool_call",
        server: "private-fixture",
        tool: "inspect_source",
        arguments: arguments,
        result: {
          content: [ { type: "text", text: content } ],
          structured_content: structured_content
        },
        error: error,
        status: status
      }
    )
  end

  def codex_command_output(content:)
    JSON.generate(
      type: "item.completed",
      item: {
        type: "command_execution",
        command: "rg authentication_error",
        aggregated_output: content
      }
    )
  end

  def codex_provider_auth_error
    JSON.generate(type: "error", message: "authentication_error")
  end

  def prepare_verification_fixture(repo_path)
    allow(AgentRuns::VerificationResultRecorder).to receive(:call).and_call_original
    allow(container_service).to receive(:execute).with(
      [ "/usr/bin/python3", "-I", "-c", AgentRuns::VerificationWorkspace::SCRIPT, anything, anything, anything, anything, anything ],
      timeout: 15, stream: false
    ) do |command, **_options|
      stdout, stderr, status = Open3.capture3(*command)
      Containers::Provision::Result.new(success: status.success?, data: { stdout: stdout, stderr: stderr, exit_code: status.exitstatus })
    end
    FileUtils.mkdir_p(File.join(repo_path, ".paid"))
    FileUtils.mkdir_p(File.join(repo_path, "bin"))
    FileUtils.mkdir_p(File.join(repo_path, "tmp"))
    File.write(File.join(repo_path, ".paid/screenshots.yml"), <<~YAML)
      base_url: http://localhost:3000
      routes:
        - path: /
          name: home
    YAML
    File.write(File.join(repo_path, "bin/rails"), "#!/bin/sh\n")
    File.write(
      File.join(repo_path, AgentRuns::VerificationPrompt::RESULT_PATH),
      JSON.generate(
        status: "passed",
        summary: "Verified the updated issue flow.",
        used_browser_tools: true,
        browser_steps: [ "Opened the page", "Submitted the form" ]
      )
    )
    File.write(
      File.join(repo_path, AgentRuns::VerificationPrompt::APP_LOG_PATH),
      "booted successfully\n"
    )
  end

  def enable_binding_apple_pr_gate(project:)
    FeatureFlags.enable!(:apple_verification_workers, project:)
    project.update!(apple_verification_mode: "on_demand")
    create(
      :apple_verification_workflow_revision,
      :approved,
      project: project,
      lifecycle_gate: "pull_request_verification",
      required_checks: %w[ios-app.tests],
      advisory_checks: []
    )
    # The :approved trait grants project_admin via Rolify, which reloads the
    # project and drops the github_token client stub installed in the shared
    # before block; re-establish it for the prompt build below.
    allow(project.github_token).to receive(:client)
      .and_return(instance_double(GithubClient, issue_comments: []))
  end

  def expect_preflight_failure_log(activity, agent_run_id, runner:, reason:)
    expect(activity.send(:logger)).to have_received(:warn).with(
      hash_including(
        message: "agent_execution.preflight_failed",
        runner: runner,
        agent_run_id: agent_run_id,
        reason: include(reason)
      )
    )
  end

  def wrap_error(inner_error, message = "wrapped failure")
    begin
      raise inner_error
    rescue => e
      raise StandardError, "#{message}: #{e.class}: #{e.message}"
    end
  rescue => wrapped
    wrapped
  end

  def stub_reconnect_not_found_on_second_attempt
    attempts = 0
    allow(Containers::Provision).to receive(:reconnect) do
      attempts += 1
      if attempts == 2
        raise wrap_error(
          Containers::Provision::ProvisionError.new("Container #{agent_run.container_id} not found")
        )
      end
      container_service
    end
  end

  def stub_failed_heartbeat_then_successful_execution
    context = instance_double(Temporalio::Activity::Context)
    activity_info = instance_double(Temporalio::Activity::Info, task_token: "activity-task-token")
    heartbeat_handle = instance_double(Temporalio::Client::AsyncActivityHandle)
    temporal_client = instance_double(Temporalio::Client, async_activity_handle: heartbeat_handle)
    provider = Queue.new
    attempts = 0
    failed_heartbeat = false
    activity_thread = Thread.current

    allow(context).to receive_messages(info: activity_info, heartbeat: nil)
    allow(Temporalio::Activity::Context).to receive(:current_or_nil) do
      Thread.current == activity_thread ? context : nil
    end
    allow(Paid).to receive(:temporal_worker_client).and_return(temporal_client)
    allow(heartbeat_handle).to receive(:heartbeat) do
      next unless attempts.positive? && !failed_heartbeat

      failed_heartbeat = true
      raise heartbeat_rpc_error
    end
    allow(container_service).to receive(:execute) do
      attempts += 1
      attempts == 1 ? provider.pop : exec_success
    end
  end

  def heartbeat_rpc_error
    Temporalio::Error::RPCError.new("heartbeat RPC unavailable", code: 14, raw_grpc_status: nil)
  end

  describe "#execute", :container_execution do
    # @spec RUNNER-FALLBACK-025, REVIEW-RESULT-001, REVIEW-RESULT-005
    it "retains a pre-start exit 137 as infrastructure without claiming its cause" do
      agent_run.update!(goal: "review", source_pull_request_number: 6208)
      docker_container = instance_double(Docker::Container, id: "abc123", refresh!: nil,
        info: { "State" => { "Running" => false, "ExitCode" => 137, "OOMKilled" => false, "FinishedAt" => "2026-12-07T15:19:57Z" } })
      allow(Containers::Provision).to receive(:reconnect).and_call_original
      allow(Docker::Container).to receive(:get).with("abc123").and_return(docker_container)
      expect(docker_container).not_to receive(:exec)

      expect_all_runners_exhausted(activity: activity, agent_run: agent_run, error_type: "PreStartInfrastructureFailed")

      agent_run.reload
      expect(agent_run.started_at).to be_nil
      expect(agent_run.status).to eq("failed")
      expect(agent_run.error_message).to include("exit code 137", "finished at 2026-12-07T15:19:57Z")
      expect(agent_run.error_message).not_to match(/OOM|SIGKILL|All runners exhausted/)
      expect(agent_run.runners_attempted.last).to include("error_type" => "infrastructure",
        "diagnostics" => include("stage" => "pre_start", "container_id" => "abc123",
          "container_exit_code" => 137, "oom_killed" => false, "inspection_status" => "available",
          "release_condition" => /repair.*normal admission/i))
      expect(agent_run.review_execution_diagnostics).to include(
        "agent_result_category" => "infrastructure_pre_start",
        "release_condition" => "Verify container repair before normal admission"
      )
    end

    # @spec RUNNER-FALLBACK-025
    it "retains missing-container provenance before provider execution" do
      allow(Containers::Provision).to receive(:reconnect).and_call_original
      allow(Docker::Container).to receive(:get).with("abc123").and_raise(Docker::Error::NotFoundError)
      expect(container_service).not_to receive(:execute)

      expect_all_runners_exhausted(activity: activity, agent_run: agent_run, error_type: "PreStartInfrastructureFailed")
      expect(agent_run.reload.runners_attempted.last).to include("error_type" => "infrastructure",
        "error_message" => /Container abc123 not found/)
    end

    # @spec RUNNER-FALLBACK-025
    it "preserves cleanup cancellation when the container disappears before start" do
      allow(container_service).to receive(:container_running?) do
        agent_run.update!(status: "timeout", completed_at: Time.current,
          error_message: "#{AgentRun::STALE_CLEANUP_ERROR_PREFIX} stopped")
        false
      end
      expect(container_service).not_to receive(:execute)

      expect { activity.execute(agent_run_id: agent_run.id) }.to raise_error(Temporalio::Error::ApplicationError)

      expect(agent_run.reload.status).to eq("timeout")
      expect(agent_run.runners_attempted.last).to include("error_type" => "cancelled_by_cleanup")
      expect(agent_run.started_at).to be_nil
    end

    it "preserves the interrupted workspace and prevents replay even after a zero exit" do # @spec CONTAINER-RUNTIME-096
      agent_run.update!(status: "running", started_at: 1.minute.ago, worktree_path: nil)
      allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
      failure = Containers::DockerExecWithStdin::InterruptedExec.new(exec_id: "exec-1", running: false, exit_code: 0,
        operation: "read_output", attempts: 3, reader_exit_code: 1)
      allow(container_service).to receive(:execute).and_raise(failure)

      2.times do
        expect { activity.execute(agent_run_id: agent_run.id) }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.non_retryable).to be(true)
          expect(error.type).to eq("DockerExecInterrupted")
        }
      end
      expect(container_service).to have_received(:execute).once
      expect(agent_run.reload).to be_failed_workspace_retained
      expect(agent_run.external_metadata.fetch("interrupted_docker_exec")).to include("operation" => "read_output", "attempts" => 3)
      notification = Notification.active.blocking.where(subject: agent_run).sole
      expect(notification.title).to include("output")
      expect(agent_run).to be_implementation_work_produced
      agent_run.retry!
      expect(notification.reload.resolved_at).to be_present
    end

    # @spec TEMPORAL-ORCHESTRATION-034
    it "retries against the running container after heartbeat delivery fails" do
      stub_const("Activities::RunAgentActivity::HEARTBEAT_INTERVAL", 0.01)
      stub_failed_heartbeat_then_successful_execution
      allow(git_ops).to receive_messages(
        head_sha: "pre_agent_sha_abc123",
        commit_uncommitted_changes: false,
        has_changes_since?: false
      )
      expect(container_service).not_to receive(:stop_container)
      expect(container_service).to receive(:cancel_current_execution).once

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::RPCError, "heartbeat RPC unavailable")

      expect(container_service).to be_container_running
      expect(activity.execute(agent_run_id: agent_run.id)).to include(success: true)
    end

    # @spec CONTAINER-RUNTIME-077
    it "records launch sizes when Docker rejects runner startup" do
      diagnostics = { argv_count: 3, argv_bytes: 150_440, max_argument_bytes: 150_000,
                      exec_env_count: 2, exec_env_bytes: 80, max_exec_env_entry_bytes: 50 }
      allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
      allow(container_service).to receive(:execute).and_raise(
        Containers::Provision::ExecutionError.new(
          "Docker exec error: argument list too long",
          diagnostics: diagnostics
        )
      )

      expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

      expect(agent_run.reload.runners_attempted).to contain_exactly(
        include("success" => false, "error_type" => "error", "diagnostics" => diagnostics.stringify_keys)
      )
    end

    # @spec RUNNER-FALLBACK-017
    context "when a managed credential is busy" do
      let(:codex_runner) { create(:runner, user: user, runner_key: "codex") }
      let(:credential_busy) { Containers::Provision::ManagedCredentialBusyError.new("codex") }

      before do
        agent_run.update!(runner: codex_runner, agent_type: "codex", status: "running", started_at: 1.minute.ago)
        allow(git_ops).to receive_messages(head_sha: "pre_agent_sha_abc123", commit_uncommitted_changes: false, has_changes_since?: false)
        allow(activity).to receive(:record_runner_failure).and_call_original
        allow(activity).to receive(:persist_rate_limit).and_call_original
        allow(container_service).to receive(:execute).and_raise(credential_busy)
      end

      it "parks the existing run without a credential, quota, or runner failure" do
        freeze_time do
          expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

          expect(agent_run.reload).to be_recoverable_rate_limited
          expect(agent_run.rate_limited_until).to eq(30.seconds.from_now)
          expect(agent_run.error_message).to include("credential", "in use")
          expect(agent_run.runners_attempted).to include(include("error_type" => "credential_busy"))
          expect(activity).not_to have_received(:record_runner_failure)
          expect(activity).not_to have_received(:persist_rate_limit)
        end
      end

      it "uses the next eligible runner without executing the busy credential" do
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude_code" ])
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(activity).to receive(:run_agent_with_runner).and_wrap_original do |original, run, candidate, *args|
          raise credential_busy if candidate == codex_runner.routing_key

          original.call(run, candidate, *args)
        end

        expect(activity.execute(agent_run_id: agent_run.id)[:success]).to be(true)
        expect(agent_run.reload.runners_attempted).to include(
          include("error_type" => "credential_busy"), include("success" => true)
        )
        expect(agent_run).not_to be_rate_limited
        expect(activity).not_to have_received(:record_runner_failure)
        expect(activity).not_to have_received(:persist_rate_limit)
      end

      it "keeps a selected-only run waiting on its selected runner" do
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude_code" ])
        agent_run.update!(external_metadata: { "runner_selection_mode" => "selected_only" })
        allow(activity).to receive(:run_agent_with_runner).and_call_original

        expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

        expect(agent_run.reload).to be_recoverable_rate_limited
        expect(activity).to have_received(:run_agent_with_runner)
          .with(agent_run, codex_runner.routing_key, anything, anything).once
        expect(agent_run.runners_attempted).to contain_exactly(include("error_type" => "credential_busy"))
      end

      it "preserves a later substantive fallback failure" do
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude_code" ])
        allow(activity).to receive(:run_agent_with_runner) do |_run, candidate, *_args|
          raise credential_busy if candidate == codex_runner.routing_key

          raise described_class::RunnerExecutionError, "substantive execution failure"
        end

        expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

        expect(agent_run.reload.status).to eq("failed")
        expect(agent_run.rate_limited_until).to be_nil
        expect(agent_run.runners_attempted.last).to include("error_type" => "error")
      end

      it "does not try a fallback after cancellation during credential contention" do
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude_code" ])
        allow(container_service).to receive(:execute) do
          agent_run.cancel!(error: "Cancelled while waiting for a credential")
          raise credential_busy
        end
        allow(activity).to receive(:run_agent_with_runner).and_call_original

        expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

        expect(agent_run.reload.status).to eq("cancelled")
        expect(agent_run.rate_limited_until).to be_nil
        expect(activity).to have_received(:run_agent_with_runner).once
        expect(agent_run.runners_attempted).to contain_exactly(include("error_type" => "credential_busy"))
        expect(activity).not_to have_received(:record_runner_failure)
      end

      it "does not try a fallback after a guardrail pauses the waiting run" do
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude_code" ])
        allow(container_service).to receive(:execute) do
          agent_run.pause!(violation_type: "cost_limit")
          raise credential_busy
        end
        allow(activity).to receive(:run_agent_with_runner).and_call_original

        expect(activity.execute(agent_run_id: agent_run.id)).to include(paused: true)

        expect(agent_run.reload).to be_paused
        expect(agent_run.rate_limited_until).to be_nil
        expect(activity).to have_received(:run_agent_with_runner)
          .with(agent_run, codex_runner.routing_key, anything, anything).once
      end

      it "preserves an execution timeout before a later busy credential" do
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude_code" ])
        allow(activity).to receive(:run_agent_with_runner) do |_run, candidate, *_args|
          raise described_class::RunnerTimeoutError, "wall clock timeout" if candidate == codex_runner.routing_key

          raise credential_busy
        end
        allow(ProcessRunQueueJob).to receive(:perform_later)

        expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

        expect(agent_run.reload.status).to eq("timeout")
        expect(agent_run.rate_limited_until).to be_nil
      end
    end

    # @spec RUNNER-FALLBACK-007, RUNNER-FALLBACK-008, RUNNER-FALLBACK-009
    context "when Codex needs durable model recovery" do
      let(:recovery_fixture) do
        old = create(:llm_model, :openai, model_id: "retired-subscription-model", tier: "mid")
        replacement = create(:llm_model, :openai, model_id: "verified-subscription-model", tier: "high")
        runner = create(:runner, user: user, runner_key: "codex", tier_model_ids: { "mid" => old.model_id })
        { old: old, replacement: replacement, runner: runner, commands: [] }
      end

      before do
        old, replacement, runner, commands = recovery_fixture.values_at(:old, :replacement, :runner, :commands)
        agent_run.update!(runner: runner, agent_type: "codex")
        create(:model_selection, agent_run: agent_run, llm_model: old, tier: "mid")
        allow(activity).to receive(:run_runner_preflight!).and_call_original
        allow(git_ops).to receive_messages(head_sha: "pre_agent_sha_abc123", commit_uncommitted_changes: false, has_changes_since?: false)
        allow(container_service).to receive(:execute) do |command, **|
          commands << command.join(" ")
          if command.include?("node")
            Containers::Provision::Result.success(stdout: { id: 2, result: { data: [ { id: replacement.model_id, isDefault: true } ] } }.to_json,
              stderr: "", exit_code: 0)
          elsif command.join(" ").include?(old.model_id)
            error = "The '#{old.model_id}' model is not supported when using Codex with a ChatGPT account."
            Containers::Provision::Result.failure(stdout: { type: "error", message: error }.to_json,
              stderr: "", error: error, exit_code: 1)
          else
            Containers::Provision::Result.success(stdout: [
              { type: "item.completed", item: { type: "agent_message", text: "OK" } },
              { type: "turn.completed", usage: { input_tokens: 1, output_tokens: 1 } }
            ].map(&:to_json).join("\n"), stderr: "", exit_code: 0)
          end
        end
      end

      it "retries the current run and records the verified model" do
        old, replacement, runner, commands = recovery_fixture.values_at(:old, :replacement, :runner, :commands)
        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be(true)
        attempts = agent_run.reload.runners_attempted
        expect(attempts.first).to include("error_type" => "configuration_error", "resolved_model_id" => old.model_id)
        expect(attempts.last).to include("success" => true, "resolved_model_id" => replacement.model_id, "resolution_source" => "verified_recovery")
        expect(commands.count { |cmd| cmd.include?(old.model_id) }).to eq(1)
        expect(Runners::VerifiedModels.new(runner.reload).model_for("mid", project: project)).to eq(replacement.model_id)
      end
    end

    context "when agent succeeds in container" do
      before do
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "pre_agent_sha_abc123", commit_uncommitted_changes: false)
      end

      # @spec TEMPORAL-ORCHESTRATION-005, NO-OUTPUT-ISSUE-008, TEST-SUITE-051
      it "executes a successful run and persists its result and attribution" do
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
        expect(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
        expect(container_service).to receive(:execute).with(
          satisfy { |command| command.is_a?(Array) }, hash_including(timeout: anything)
        ).and_return(exec_success)
        expect(Containers::TokenOptimization).to receive(:rtk_init_for_runner)
          .with(container_service: container_service, runner_key: anything)

        activity.execute(agent_run_id: agent_run.id)
      end

      context "when runner preflight waits", :preflight_heartbeat do
        let(:preflight_context) { instance_double(Temporalio::Activity::Context) }

        before do
          preflight_info = instance_double(Temporalio::Activity::Info, task_token: "preflight-task-token")
          preflight_heartbeat_handle = instance_double(Temporalio::Client::AsyncActivityHandle, heartbeat: nil)
          preflight_client = instance_double(Temporalio::Client, async_activity_handle: preflight_heartbeat_handle)
          allow(git_ops).to receive(:has_changes_since?).and_return(false)
          allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(preflight_context)
          allow(preflight_context).to receive(:info).and_return(preflight_info)
          allow(Paid).to receive(:temporal_worker_client).and_return(preflight_client)
          allow(preflight_context).to receive(:heartbeat)
          allow(activity).to receive(:with_periodic_heartbeat).and_wrap_original do |original, *details, **options, &block|
            if details.first == "preflight"
              original.call(*details, **options, interval: 0.01, &block)
            else
              block.call
            end
          end
        end

        # @spec RUNNER-FALLBACK-019
        it "heartbeats before a blocked preflight finishes" do
          heartbeats = Queue.new
          received_heartbeat = false
          allow(preflight_context).to receive(:heartbeat) do |*details|
            heartbeats << details if details.first == "preflight"
          end
          allow(activity).to receive(:run_runner_preflight!) do
            received_heartbeat = Timeout.timeout(1) { heartbeats.pop.first == "preflight" }
          rescue Timeout::Error
            received_heartbeat = false
          end

          expect(activity).not_to receive(:check_infinite_loop!)
          result = activity.execute(agent_run_id: agent_run.id)

          expect(result[:success]).to be(true)
          expect(received_heartbeat).to be(true)
          expect(preflight_context).to have_received(:heartbeat).with("preflight", anything).at_least(:once)
        end

        # @spec RUNNER-FALLBACK-019
        it "propagates cancellation during preflight without executing the agent" do
          allow(preflight_context).to receive(:heartbeat) do |*details|
            raise Temporalio::Error::CanceledError, "cancelled preflight" if details.first == "preflight"
          end
          allow(activity).to receive(:run_runner_preflight!) { sleep 0.05 }
          expect(container_service).not_to receive(:execute)

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::CanceledError, "cancelled preflight")
        end
      end

      it "marks the run running before runner setup and preflight" do # @spec TEMPORAL-ORCHESTRATION-005
        allow(git_ops).to receive(:has_changes_since?).and_return(false)
        allow(Containers::TokenOptimization).to receive(:rtk_init_for_runner) do
          expect(agent_run.reload.status).to eq("running")
        end
        allow(activity).to receive(:run_runner_preflight!) do
          expect(agent_run.reload.status).to eq("running")
        end

        result = activity.execute(agent_run_id: agent_run.id)

        aggregate_failures do
          expect(result).to include(success: true, has_changes: false, final_runner: "claude_code")
          expect(agent_run.reload).to have_attributes(status: "running", final_runner: "claude_code")
          expect(agent_run.runners_attempted).to include(
            include("success" => true, "execution_kind" => "main_agent")
          )
        end
      end

      it "stamps started_at when an admitted run begins execution" do
        allow(git_ops).to receive(:has_changes_since?).and_return(false)
        agent_run.update!(status: "running", started_at: nil)

        allow(Containers::TokenOptimization).to receive(:rtk_init_for_runner) do
          expect(agent_run.reload.started_at).to be_present
        end
        allow(activity).to receive(:run_runner_preflight!) do
          expect(agent_run.reload.started_at).to be_present
        end

        activity.execute(agent_run_id: agent_run.id)
      end

      it "persists the pre-run head SHA for existing PR runs" do
        agent_run.update!(source_pull_request_number: 42)
        allow(git_ops).to receive(:has_changes_since?).and_return(false)

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.external_metadata).to include("pre_run_head_sha" => "pre_agent_sha_abc123")
      end

      it "preserves the first pre-run head SHA for existing PR retries" do
        agent_run.update!(
          source_pull_request_number: 42,
          external_metadata: { "pre_run_head_sha" => "original_pre_run_sha_123" }
        )
        allow(git_ops).to receive_messages(
          has_changes_since?: false,
          head_sha: "later_retry_sha_456"
        )

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.external_metadata).to include("pre_run_head_sha" => "original_pre_run_sha_123")
      end

      it "detects work inherited from an earlier runner against the original run base" do # @spec NO-OUTPUT-ISSUE-014
        agent_run.update!(base_commit_sha: "a" * 40)
        allow(git_ops).to receive(:has_changes_since?).with("a" * 40).and_return(true)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be(true)
        expect(result[:success]).to be(true)
      end

      it "returns has_changes: true when agent made new commits" do
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(result[:success]).to be true
      end

      it "does not commit or report file changes for enhance_issue runs" do
        agent_run.update!(goal: "enhance_issue")
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be false
        expect(git_ops).not_to have_received(:commit_uncommitted_changes)
        expect(git_ops).not_to have_received(:has_changes_since?)
      end

      context "when the run is a review" do
        [ false, true ].each do |changed|
          # @spec QUALITY-LOOPS-011
          it "retains change detection without coding checks or commits when changes are #{changed}" do
            agent_run.update!(goal: "review", source_pull_request_number: 42)
            allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(changed)
            expect(PreCommitRequirements::Evaluate).not_to receive(:call)
            expect(git_ops).not_to receive(:commit_uncommitted_changes)

            result = activity.execute(agent_run_id: agent_run.id)

            expect(result).to include(success: true, has_changes: changed, output_present: true)
            expect(git_ops).to have_received(:has_changes_since?).with("pre_agent_sha_abc123")
          end
        end
      end

      # @spec QUALITY-LOOPS-011
      it "retains coding pre-commit checks before automatic commits" do
        allow(PreCommitRequirement).to receive(:resolve).and_return([
          instance_double(PreCommitRequirement, run_before_commit?: true, check_type: "test")
        ])
        allow(git_ops).to receive(:has_changes_since?).and_return(false)
        expect(PreCommitRequirements::Evaluate).to receive(:call).with(agent_run: agent_run)
          .ordered.and_return({ passed: true, results: [], blocking: false })
        expect(git_ops).to receive(:commit_uncommitted_changes).ordered.and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result).to include(success: true, has_changes: false)
      end

      context "with a native dependency lockfile" do
        let(:git_ops) { Containers::GitOperations.new(container_service: container_service, agent_run: agent_run) }
        let(:directory) { Dir.mktmpdir("paid-verification-lock") }
        let(:lockfile) { File.join(directory, "Gemfile.lock") }
        let(:original) { "GEM\n  remote: https://rubygems.org/\n  specs:\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n\nBUNDLED WITH\n   4.0.14\n" }

        before do
          allow(PreCommitRequirement).to receive(:resolve).and_return([
            instance_double(PreCommitRequirement, run_before_commit?: true, check_type: "test")
          ])
          File.write(lockfile, original)
          allow(git_ops).to receive(:with_preserved_dependency_locks).and_call_original
          system("git", "init", "--quiet", directory, exception: true)
          system("git", "-C", directory, "add", "--", "Gemfile.lock", exception: true)
          allow(git_ops).to receive(:has_changes_since?).and_return(true)
          allow(container_service).to receive(:execute) do |command, **|
            if command.is_a?(Array) && command.first.in?(%w[git bash])
              stdout, stderr, status = Open3.capture3(*command, chdir: directory)
              stdout = Containers::Provision.allocate.send(:normalize_output_chunk, stdout)
              Containers::Provision::Result.new(success: status.success?,
                data: { stdout: stdout, stderr: stderr, exit_code: status.exitstatus },
                error: status.success? ? nil : "native command failed")
            else
              exec_success
            end
          end
        end

        after { FileUtils.remove_entry(directory) }

        # @spec CONTAINER-RUNTIME-085
        it "refuses incidental lockfile changes without publishing or discarding the work" do
          changed = original.sub("4.0.14", "4.0.15")
          allow(PreCommitRequirements::Evaluate).to receive(:call) do
            File.write(lockfile, changed)
            { passed: true, results: [], blocking: false }
          end
          expect(git_ops).not_to receive(:commit_uncommitted_changes)

          expect { activity.execute(agent_run_id: agent_run.id) }.to raise_error(Temporalio::Error::ApplicationError) do |error|
            expect(error.type).to eq("PostRunBookkeepingFailed")
            expect(error.message).to include("Gemfile.lock", "Bundler", "retry")
          end
          expect(File.read(lockfile)).to eq(changed)
        end

        # @spec CONTAINER-RUNTIME-085
        it "retains intentional dependency edits already present before verification" do
          changed = original.sub("4.0.14", "4.0.15")
          File.write(lockfile, changed)
          allow(PreCommitRequirements::Evaluate).to receive(:call)
            .and_return({ passed: true, results: [], blocking: false })
          expect(git_ops).to receive(:commit_uncommitted_changes).and_return(true)

          result = activity.execute(agent_run_id: agent_run.id)

          expect(result).to include(success: true, has_changes: true)
          expect(File.read(lockfile)).to eq(changed)
        end

        # @spec CONTAINER-RUNTIME-085
        it "retains an intentional lockfile deletion already present before verification" do
          File.unlink(lockfile)
          allow(PreCommitRequirements::Evaluate).to receive(:call)
            .and_return({ passed: true, results: [], blocking: false })
          expect(git_ops).to receive(:commit_uncommitted_changes).and_return(true)

          expect(activity.execute(agent_run_id: agent_run.id)).to include(success: true, has_changes: true)
          expect(File).not_to exist(lockfile)
        end

        # @spec CONTAINER-RUNTIME-085
        it "refuses unavailable lockfile inspection before running verification or committing" do
          allow(container_service).to receive(:execute)
            .with(array_including("paid-git-paths", "ls-files"), anything)
            .and_return(Containers::Provision::Result.failure(error: "inspection unavailable"))
          expect(PreCommitRequirements::Evaluate).not_to receive(:call)
          expect(git_ops).not_to receive(:commit_uncommitted_changes)

          expect { activity.execute(agent_run_id: agent_run.id) }.to raise_error(Temporalio::Error::ApplicationError) do |error|
            expect(error.type).to eq("PostRunBookkeepingFailed")
            expect(error.message).to include("restore Git validation and retry")
          end
          expect(File.read(lockfile)).to eq(original)
        end

        # @spec CONTAINER-RUNTIME-085
        it "retains ordinary fail-closed handling when the verification service itself fails" do
          allow(PreCommitRequirements::Evaluate).to receive(:call).and_raise("verification service unavailable")
          expect(git_ops).not_to receive(:commit_uncommitted_changes)

          expect(activity.execute(agent_run_id: agent_run.id)).to include(success: false, error: "pre_commit_requirements_failed")
          expect(File.read(lockfile)).to eq(original)
        end

        # @spec CONTAINER-RUNTIME-085
        it "propagates cancellation during lockfile inspection without committing" do
          cancellation = Temporalio::Error::CanceledError.new("cancelled lock inspection")
          allow(container_service).to receive(:execute).with(array_including("paid-git-paths", "ls-files"), anything).and_raise(cancellation)
          expect(PreCommitRequirements::Evaluate).not_to receive(:call)
          expect(git_ops).not_to receive(:commit_uncommitted_changes)

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::CanceledError) { |error| expect(error).to equal(cancellation) }
          expect(File.read(lockfile)).to eq(original)
        end

        # @spec CONTAINER-RUNTIME-085
        it "propagates post-run reconnect cancellation without retrying or committing" do
          cancellation = Temporalio::Error::CanceledError.new("cancelled reconnect")
          attempts = 0
          allow(Containers::Provision).to receive(:reconnect) do
            attempts += 1
            raise cancellation if attempts == 2

            container_service
          end
          expect(git_ops).not_to receive(:commit_uncommitted_changes)

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::CanceledError) { |error| expect(error).to equal(cancellation) }
          expect(attempts).to eq(2)
        end
      end

      context "when the run is a layered-verification audit" do
        # @spec LAYERED-VERIFY-010 LAYERED-VERIFY-024
        it "returns the assessment without coding pre-commit requirements or automatic commits" do
          obligation = create(:layered_verification_obligation, project:)
          agent_run.update!(goal: "layered_verification_audit", issue: nil, external_metadata: {
            "layered_verification" => { "obligation_ids" => [ obligation.id ], "target_revision" => "a" * 40,
              "budget" => { "max_minutes" => 5 }, "plan" => {} }
          })
          allow(git_ops).to receive(:has_changes_since?).and_return(false)
          expect(activity).not_to receive(:evaluate_pre_commit_requirements)
          expect(git_ops).not_to receive(:commit_uncommitted_changes)

          result = activity.execute(agent_run_id: agent_run.id)

          expect(result).to include(success: true, has_changes: false)
        end
      end

    context "when the run is for maintenance" do
        let(:agent_run) do
          create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project, issue: nil,
            goal: "maintenance", container_id: "abc123", custom_prompt: "Audit workflow A",
            maintenance_guidance: "Audit workflow A", maintenance_scope_kind: "named",
            maintenance_scope: "app/workflows/a.rb")
        end

        # @spec MAINT-020
        it "detects workspace changes without auto-committing them" do
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

          result = activity.execute(agent_run_id: agent_run.id)

          expect(result).to include(success: true, has_changes: true)
          expect(git_ops).not_to have_received(:commit_uncommitted_changes)
        end
      end

      it "returns review_threads_already_addressed when the agent emits the marker" do
        marker_success = Containers::Provision::Result.success(
          stdout: "Reviewed the branch.\n#{Prompts::BuildForPr::ALREADY_ADDRESSED_MARKER}\n",
          stderr: "",
          exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(marker_success)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:review_threads_already_addressed]).to be(true)
        expect(result[:has_changes]).to be(false)
      end

      it "succeeds and logs an informational message when runner has no output and no changes" do
        no_output_success = Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: 0)
        allow(container_service).to receive(:execute).and_return(no_output_success)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:has_changes]).to be false
        expect(agent_run.reload.agent_run_logs.where(
          log_type: "system",
          content: "Runner completed with no output and no changes"
        )).to exist
      end

      it "succeeds when runner output is binary encoded" do
        binary_success = Containers::Provision::Result.success(
          stdout: "Done \xFF".b,
          stderr: "",
          exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(binary_success)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("claude_code")
        expect(agent_run.reload.final_runner).to eq("claude_code")
        expect(agent_run.runners_attempted.map { |attempt| attempt["runner"] }).to eq([ "claude_code" ])
      end

      context "when agent-harness can parse token usage from CLI output" do
        let(:agent_run) { create(:agent_run, :kilocode, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project, issue: issue, container_id: "abc123") }
        let(:exec_success) do
          Containers::Provision::Result.success(
            stdout: [
              { type: "text", text: "Done" }.to_json,
              { type: "usage", usage: { input_tokens: 1200, output_tokens: 300, total_tokens: 1500 } }.to_json
            ].join("\n"),
            stderr: "",
            exit_code: 0
          )
        end

        it "records run summary usage and updates billable run aggregates" do
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

          activity.execute(agent_run_id: agent_run.id)

          usages = agent_run.token_usages.order(:request_type)
          expect(usages.pluck(:request_type, :input_tokens, :output_tokens)).to eq([
            [ "run_delta", 1200, 300 ],
            [ "run_summary", 1200, 300 ]
          ])
          expect(agent_run.reload.tokens_input).to eq(1200)
          expect(agent_run.tokens_output).to eq(300)
        end

        # @spec RUNNER-FALLBACK-023
        it "accounts for a parseable nonzero response once and retains its unconfirmed harness identity" do
          allow(container_service).to receive(:execute).and_return(failed_execution_with_output(exec_success))
          allow(activity).to receive(:selected_runner_runtime).and_return(
            AgentHarness::ProviderRuntime.new(model: "requested-model")
          )

          expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

          usages = agent_run.token_usages.order(:request_type)
          expect(usages.pluck(:request_type, :input_tokens, :output_tokens)).to eq([
            [ "run_delta", 1200, 300 ],
            [ "run_summary", 1200, 300 ]
          ])
          expect(usages.map(&:llm_model).uniq).to eq([ agent_run.reload.runners_attempted.first.fetch("request_model_id") ])
          expect(agent_run.runners_attempted.first).to include(
            "success" => false,
            "error_type" => "error",
            "request_model_id" => "requested-model",
            "harness_model_status" => "unconfirmed"
          )
        end

        # @spec RUNNER-FALLBACK-023
        it "records the requested model instead of the configured model the harness echoes back" do
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
          allow(activity).to receive(:selected_runner_runtime).and_return(
            AgentHarness::ProviderRuntime.new(model: "requested-model")
          )

          activity.execute(agent_run_id: agent_run.id)

          attempt = agent_run.reload.runners_attempted.first
          expect(attempt).to include(
            "request_model_id" => "requested-model",
            "harness_model_status" => "unconfirmed"
          )
          expect(attempt).not_to have_key("harness_model_id")
          expect(agent_run.token_usages.map(&:llm_model).uniq).to eq([ "requested-model" ])
        end

        # @spec RUNNER-FALLBACK-023
        it "confirms the harness-reported model the CLI output supplies" do
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
          allow(activity).to receive(:parse_harness_response).and_return(
            AgentHarness::Response.new(
              output: "Done", exit_code: 0, duration: 0.0, provider: :kilocode,
              model: "configured-model", tokens: { input: 1200, output: 300, total: 1500 },
              metadata: { model: "reported-model", reasoning_effort: "high" }
            )
          )

          activity.execute(agent_run_id: agent_run.id)

          expect(agent_run.reload.runners_attempted.first).to include(
            "harness_model_id" => "reported-model",
            "harness_model_status" => "confirmed",
            "harness_reasoning_effort" => "high",
            "harness_reasoning_effort_status" => "confirmed"
          )
        end

        it "logs and skips token tracking when harness parsing fails" do
          logger = instance_double(ActiveSupport::Logger, warn: nil, error: nil, info: nil)

          allow(activity).to receive(:logger).and_return(logger)
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
          allow(activity).to receive(:parse_harness_response).and_raise(JSON::ParserError, "bad output")

          result = activity.execute(agent_run_id: agent_run.id)

          expect(result[:success]).to be true
          expect(agent_run.token_usages).to be_empty
          expect(logger).to have_received(:warn).with(
            hash_including(
              message: "agent_execution.token_usage_parse_failed",
              agent_run_id: agent_run.id,
              runner: "kilocode",
              error_class: "JSON::ParserError",
              error: "bad output"
            )
          )
        end

        it "raises when token usage persistence fails after parsing succeeds" do
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
          allow(AgentRuns::TrackHarnessTokens).to receive(:call).and_raise(ActiveRecord::RecordInvalid.new(agent_run))

          expect {
            activity.execute(agent_run_id: agent_run.id)
          }.to raise_error(ActiveRecord::RecordInvalid)
        end

        it "does not subtract proxy usage from previous failed runner attempts" do
          TokenUsage.create!(
            agent_run: agent_run,
            request_type: "agent",
            input_tokens: 700,
            output_tokens: 100,
            cost_cents: 1,
            llm_model: "claude-sonnet-4",
            created_at: 2.hours.ago,
            updated_at: 2.hours.ago
          )
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

          activity.execute(agent_run_id: agent_run.id)

          expect(agent_run.token_usages.find_by!(request_type: "run_delta")).to have_attributes(
            input_tokens: 1200,
            output_tokens: 300
          )
          expect(agent_run.reload.tokens_input).to eq(1200)
          expect(agent_run.tokens_output).to eq(300)
        end
      end

      it "retries transient commit failures before checking for changes" do
        commit_attempts = 0

        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:commit_uncommitted_changes) do
          commit_attempts += 1
          raise Docker::Error::DockerError, "docker unavailable" if commit_attempts == 1

          true
        end
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).to have_received(:commit_uncommitted_changes).twice
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "retries wrapped container exec failures before checking for changes" do
        commit_attempts = 0

        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:commit_uncommitted_changes) do
          commit_attempts += 1
          if commit_attempts == 1
            raise wrap_error(
              Containers::Provision::ExecutionError.new("Docker exec error: Connection reset")
            )
          end

          true
        end
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).to have_received(:commit_uncommitted_changes).twice
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "auto-commits uncommitted changes after agent runs" do
        allow(git_ops).to receive(:has_changes_since?).and_return(true)

        expect(git_ops).to receive(:commit_uncommitted_changes).and_return(true)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "falls back to has_changes? when head capture fails and no base is recorded" do
        agent_run.update!(base_commit_sha: nil)
        allow(git_ops).to receive(:head_sha).and_raise(StandardError, "container not ready")
        allow(git_ops).to receive_messages(commit_uncommitted_changes: false, has_changes?: true)
        allow(git_ops).to receive(:has_changes_since?)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).not_to have_received(:has_changes_since?)
      end

      it "retries transient change-detection failures before succeeding" do
        change_attempts = 0

        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123") do
          change_attempts += 1
          raise Docker::Error::DockerError, "docker unavailable" if change_attempts == 1

          true
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).to have_received(:has_changes_since?).twice
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "retries socket-level container reconnect failures before succeeding" do
        change_attempts = 0

        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123") do
          change_attempts += 1
          raise Errno::ECONNREFUSED, "Connection refused" if change_attempts == 1

          true
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).to have_received(:has_changes_since?).twice
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "retries wrapped socket-level container reconnect failures before succeeding" do
        change_attempts = 0

        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123") do
          change_attempts += 1
          raise wrap_error(Errno::ECONNREFUSED.new("Connection refused")) if change_attempts == 1

          true
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).to have_received(:has_changes_since?).twice
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "retries transient fallback change-detection failures before succeeding" do
        agent_run.update!(base_commit_sha: nil)
        change_attempts = 0

        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:head_sha).and_raise(StandardError, "container not ready")
        allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
        allow(git_ops).to receive(:has_changes?) do
          change_attempts += 1
          raise Docker::Error::DockerError, "docker unavailable" if change_attempts == 1

          true
        end
        allow(git_ops).to receive(:has_changes_since?)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(git_ops).to have_received(:has_changes?).twice
        expect(git_ops).not_to have_received(:has_changes_since?)
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "retries wrapped container reconnect failures before succeeding" do
        attempts = 0

        allow(activity).to receive(:sleep)
        allow(Containers::Provision).to receive(:reconnect) do
          attempts += 1
          if attempts == 2
            raise wrap_error(
              Containers::Provision::ProvisionError.new("Failed to reconnect to container: connection reset")
            )
          end

          container_service
        end
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:has_changes]).to be true
        expect(Containers::Provision).to have_received(:reconnect).at_least(:twice)
        expect(activity).to have_received(:sleep).with(0.25)
      end

      it "does not retry permanent container-not-found reconnect failures" do
        allow(PreCommitRequirement).to receive(:resolve).and_return([
          instance_double(PreCommitRequirement, run_before_commit?: true, check_type: "test")
        ])
        allow(activity).to receive(:sleep)
        stub_reconnect_not_found_on_second_attempt

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          aggregate_failures do
            expect(error.type).to eq("PostRunBookkeepingFailed")
            expect(error.non_retryable).to be(true)
            expect(error.message).to include("Post-run dependency_lockfile_inspection failed after 1 attempts")
            expect(error.message).to include("Containers::Provision::ProvisionError")
            expect(error.message).to include("not found")
          end
        }
        expect(activity).not_to have_received(:sleep)
        expect(Containers::Provision).to have_received(:reconnect).twice
      end

      it "raises a non-retryable ApplicationError when change detection keeps failing after transient retries" do
        logger = instance_double(ActiveSupport::Logger, warn: nil, error: nil, info: nil)
        change_attempts = 0

        allow(activity).to receive(:logger).and_return(logger)
        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123") do
          change_attempts += 1
          raise Docker::Error::DockerError, "docker unavailable"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect_non_retryable_post_run_error(error, operation: "check_for_changes")
          expect(error.message).to include("Docker::Error::DockerError: docker unavailable")
        }

        expect(change_attempts).to eq(3)
        expect_change_detection_retry_logs(logger, operation: "check_for_changes")
      end

      it "raises a non-retryable ApplicationError when auto-commit keeps failing after transient retries" do
        logger = instance_double(ActiveSupport::Logger, warn: nil, error: nil, info: nil)
        commit_attempts = 0

        allow(activity).to receive(:logger).and_return(logger)
        allow(activity).to receive(:sleep)
        allow(git_ops).to receive(:commit_uncommitted_changes) do
          commit_attempts += 1
          raise Errno::ECONNREFUSED, "Connection refused"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect_non_retryable_post_run_error(error, operation: "commit_uncommitted_changes")
          expect(error.message).to include("Errno::ECONNREFUSED")
        }

        expect(commit_attempts).to eq(3)
        expect_change_detection_retry_logs(logger, operation: "commit_uncommitted_changes")
      end

      # @spec TEMPORAL-ORCHESTRATION-005
      it "heartbeats during post-run bookkeeping after runner execution" do
        allow(git_ops).to receive(:has_changes_since?).and_return(false)

        allow(activity).to receive(:with_periodic_heartbeat).and_call_original

        activity.execute(agent_run_id: agent_run.id)

        expect(activity).to have_received(:with_periodic_heartbeat)
          .with("post_run_bookkeeping", "claude_code",
            hash_including(agent_run: agent_run, on_cancellation: an_instance_of(Proc)))
      end

      it "persists the agent-recorded verification result before auto-commit" do
        # @spec LIVE-PREVIEW-010
        repo_path = Dir.mktmpdir("run-agent-verification-spec")
        project.update!(screenshot_settings: { "verification_enabled" => true })
        agent_run.update!(worktree_path: repo_path)
        prepare_verification_fixture(repo_path)
        allow(git_ops).to receive(:has_changes_since?).and_return(false)
        expect(AgentRuns::VerificationResultRecorder).to receive(:call)
          .with(hash_including(agent_run: agent_run, execution_environment: container_service)).and_call_original

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.verification_result).to include(
          "status" => "passed",
          "summary" => "Verified the updated issue flow.",
          "used_browser_tools" => true,
          "browser_steps" => [ "Opened the page", "Submitted the form" ],
          "app_log_tail" => "booted successfully\n"
        )
        expect(File).not_to exist(File.join(repo_path, AgentRuns::VerificationPrompt::RESULT_PATH))
      ensure
        FileUtils.rm_rf(repo_path) if repo_path
      end

      it "records a binding Apple gate decision even when interactive verification is disabled" do
        # @spec APPLE-ATTEMPT-011
        allow(AgentRuns::VerificationResultRecorder).to receive(:call).and_call_original
        repo_path = Dir.mktmpdir("run-agent-verification-apple-spec")
        enable_binding_apple_pr_gate(project:)
        agent_run.update!(worktree_path: repo_path)
        allow(git_ops).to receive(:has_changes_since?).and_return(false)

        activity.execute(agent_run_id: agent_run.id)

        expect(project.verification_enabled?).to be(false)
        expect(agent_run.reload.verification_result).to include(
          "status" => "not_run",
          "reason" => "apple_verification_pending",
          "apple_verification" => hash_including("state" => "pending", "gate" => "pull_request_verification")
        )
      ensure
        FileUtils.rm_rf(repo_path) if repo_path
      end

      it "persists the agent-recorded verification result when the runner exits non-zero" do
        repo_path = Dir.mktmpdir("run-agent-verification-failure-spec")
        project.update!(screenshot_settings: { "verification_enabled" => true })
        agent_run.update!(worktree_path: repo_path)
        prepare_verification_fixture(repo_path)
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Agent exited with code 1: verification failed"
        )

        expect_all_runners_exhausted(activity: activity, agent_run: agent_run)

        expect(agent_run.reload.verification_result).to include(
          "status" => "passed",
          "summary" => "Verified the updated issue flow.",
          "used_browser_tools" => true,
          "browser_steps" => [ "Opened the page", "Submitted the form" ],
          "app_log_tail" => "booted successfully\n"
        )
        expect(File).not_to exist(File.join(repo_path, AgentRuns::VerificationPrompt::RESULT_PATH))
      ensure
        FileUtils.rm_rf(repo_path) if repo_path
      end

      it "passes verification fallback state through the current execution" do
        repo_path = Dir.mktmpdir("run-agent-verification-fallback-spec")
        project.update!(screenshot_settings: { "verification_enabled" => true })
        agent_run.update!(worktree_path: repo_path)
        allow(git_ops).to receive(:has_changes_since?).and_return(false)

        fallback_result = { "status" => "skipped", "reason" => "app_start_command_unavailable" }
        allow(AgentRuns::VerificationPrompt).to receive(:call).and_return(
          AgentRuns::VerificationPrompt::Section.new(content: "Verification instructions", fallback_result:)
        )
        allow(AgentRuns::VerificationResultRecorder).to receive(:call).and_return({})

        activity.execute(agent_run_id: agent_run.id)

        expect(AgentRuns::VerificationResultRecorder).to have_received(:call).with(
          agent_run:,
          repo_path:,
          fallback_result:,
          record_missing: true,
          execution_environment: container_service
        )
      ensure
        FileUtils.rm_rf(repo_path) if repo_path
      end

      it "returns the selected runner when pre-commit requirements block completion" do
        allow(activity).to receive(:evaluate_pre_commit_requirements).and_return(
          { blocking: true, results: [ { name: "rubocop", status: "failed" } ] }
        )
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(true)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result).to include(
          success: false,
          has_changes: true,
          output_present: true,
          final_runner: "claude_code",
          error: "pre_commit_requirements_failed"
        )
        expect(agent_run.reload.final_runner).to eq("claude_code")
      end
    end

    context "when agent fails in container" do
      before do
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false
        )
        allow(container_service).to receive(:execute).and_return(exec_failure)
      end

      it "persists execution failure and raises exhaustion" do
        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        expect(agent_run.reload.status).to eq("failed")
      end
    end

    shared_examples "externally cancelled run" do |params|
      before do
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false
        )
        allow(container_service).to receive(:execute) do
          AgentRun.where(id: agent_run.id).update_all(
            status: "timeout",
            error_message: params.fetch(:error_message),
            completed_at: Time.current
          )
          exec_failure
        end
      end

      it "does not increment the runner circuit-breaker failure_count" do
        state = user.runner_states.create!(runner_name: "claude", failure_count: 0, circuit_state: "closed")

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError)

        expect(state.reload.failure_count).to eq(0)
        expect(state.circuit_state).to eq("closed")
      end

      it "preserves cleanup state, records cancellation and does not queue processing" do
        expect(ProcessRunQueueJob).not_to receive(:perform_later)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError)

        agent_run.reload
        aggregate_failures do
          expect(agent_run.runners_attempted.last).to include("error_type" => "cancelled_by_cleanup", "success" => false)
          expect(agent_run.status).to eq("timeout")
          expect(agent_run.error_message).to start_with(params.fetch(:prefix))
        end
      end

      # @spec REVIEW-RESULT-001
      it "retains the selected route and cleanup cancellation for a review run" do
        agent_run.update!(goal: "review", source_pull_request_number: 10)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError)

        expect(agent_run.reload.review_execution_diagnostics).to include(
          "selected_execution_route" => "claude_code",
          "agent_result_category" => "cancelled_by_cleanup"
        )
      end

      it "stops iterating runners instead of attempting fallbacks" do
        user.settings.update!(fallback_enabled: true)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError)

        expect(agent_run.reload.runners_attempted.size).to eq(1)
      end
    end

    context "when the run is cancelled by dev:cleanup mid-execution" do
      it_behaves_like "externally cancelled run",
        prefix: AgentRun::STALE_CLEANUP_ERROR_PREFIX,
        error_message: "#{AgentRun::STALE_CLEANUP_ERROR_PREFIX}: process was restarted"
    end

    context "when the run is cancelled by StaleRunDetectorJob mid-execution" do
      it_behaves_like "externally cancelled run",
        prefix: AgentRun::STALE_DETECTOR_ERROR_PREFIX,
        error_message: "#{AgentRun::STALE_DETECTOR_ERROR_PREFIX}: stuck in 'running' beyond timeout threshold"
    end

    context "when agent hits rate limit (single runner)" do
      let(:rate_limit_output) do
        Containers::Provision::Result.failure(
          error: "rate limit", stdout: "",
          stderr: "You're out of extra usage \u00b7 resets 5am (UTC)", exit_code: 1
        )
      end

      def expect_prompt_echo_to_fail_without_rate_limit!(prompt:, output:)
        allow(agent_run).to receive(:effective_prompt).and_return(prompt)
        allow(container_service).to receive(:execute).and_return(output)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload

        expect(agent_run.status).to eq("failed")
        expect(agent_run.error_message).to include("All runners exhausted")
        expect(agent_run.error_message).not_to include("rate limited")

        provider_state = user.runner_states.find_by(runner_name: "claude")
        expect(provider_state&.rate_limited_until).to be_nil
      end

      before do
        allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
        allow(container_service).to receive(:execute).and_return(rate_limit_output)
      end

      it "marks the agent run as rate_limited" do
        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.rate_limited_until).to be_present
        expect(agent_run.error_message).to include("rate limited")
      end

      # @spec RUNNER-FALLBACK-006
      it "uses the Claude error envelope when a nonzero preflight reports a session limit" do
        envelope = JSON.generate(
          "type" => "result",
          "subtype" => "success",
          "is_error" => true,
          "terminal_reason" => "api_error",
          "api_error_status" => 429,
          "result" => "You've hit your session limit · resets 6:10am (UTC)",
          "usage" => { "input_tokens" => 10, "output_tokens" => 5 }
        )
        noisy_stderr = "diagnostic\n" * 100
        allow(container_service).to receive(:execute).and_return(
          Containers::Provision::Result.failure(error: "exit 1", stdout: envelope, stderr: noisy_stderr, exit_code: 1)
        )

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_message"]).to include("Rate limited by claude")
        expect(agent_run.rate_limited_until).to be_within(2.minutes).of(expected_session_limit_reset)
      end

      it "marks the agent run as rate_limited when runner output is binary encoded" do
        binary_rate_limit_output = Containers::Provision::Result.failure(
          error: "rate limit",
          stdout: "",
          stderr: "You're out of extra usage \xB7 resets 5am (UTC)".b,
          exit_code: 1
        )
        allow(container_service).to receive(:execute).and_return(binary_rate_limit_output)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.rate_limited_until).to be_present
        expect(agent_run.error_message).to include("rate limited")
      end

      it "does not classify echoed prompt text as a rate limit" do
        echoed_prompt = <<~PROMPT
          Investigate why the secrets proxy returns 429 for token usage limits.
          Confirm whether the runner itself is actually rate limited.
        PROMPT
        prompt_echo_output = Containers::Provision::Result.failure(
          error: "killed", stdout: "", stderr: echoed_prompt, exit_code: 137
        )

        expect_prompt_echo_to_fail_without_rate_limit!(prompt: echoed_prompt, output: prompt_echo_output)
      end

      it "ignores prompt echoes wrapped in common prefixes" do
        echoed_prompt = <<~PROMPT
          Investigate why the secrets proxy returns 429 for token usage limits.
          Confirm whether the runner itself is actually rate limited.
        PROMPT
        prefixed_prompt_echo_output = Containers::Provision::Result.failure(
          error: "killed",
          stdout: "",
          stderr: <<~OUTPUT,
            user
            > Investigate why the secrets proxy returns 429 for token usage limits.
            > Confirm whether the runner itself is actually rate limited.
          OUTPUT
          exit_code: 137
        )

        expect_prompt_echo_to_fail_without_rate_limit!(prompt: echoed_prompt, output: prefixed_prompt_echo_output)
      end
    end

    context "when Claude preflight authentication expires" do
      let(:auth_failure) do
        envelope = { type: "result", is_error: true, result: "OAuth session expired" }.to_json
        Containers::Provision::Result.failure(error: "exit 1", stdout: envelope, stderr: "", exit_code: 1)
      end

      before do
        agent_run.update!(agent_type: "claude_code")
        allow(activity).to receive(:run_runner_preflight!).and_call_original
        allow(activity).to receive(:run_harness_preflight!)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
        allow(container_service).to receive(:container_running?).and_return(true)
      end

      # @spec RUNNER-FALLBACK-006
      it "records the expired attempt and runs the eligible fallback" do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(container_service).to receive(:execute).and_return(auth_failure, exec_success, exec_success)

        expect(activity.execute(agent_run_id: agent_run.id)).to include(success: true, final_runner: "cursor")
        expect(agent_run.reload.runners_attempted.first).to include("error_type" => "auth_expired")
        expect(agent_run).not_to be_auth_expired
      end

      # @spec RUNNER-FALLBACK-026
      it "classifies the missing Claude login guard as expired authentication" do
        command = activity.send(:subscription_auth_command, "claude", [ "claude", "-p" ], "hello")
        stdout, stderr, status = Open3.capture3({ "PAID_CLAUDE_SUBSCRIPTION_AUTH" => "0" }, *command)
        expect(status.exitstatus).to eq(78)
        allow(container_service).to receive(:execute).and_return(
          Containers::Provision::Result.failure(error: "exit 78", stdout:, stderr:, exit_code: status.exitstatus)
        )

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
        expect(agent_run.reload).to be_auth_expired
        expect(agent_run.runners_attempted.first).to include("error_type" => "auth_expired")
      end

      # @spec RUNNER-FALLBACK-006
      it "ends the run when there is no eligible fallback" do
        allow(container_service).to receive(:execute).and_return(auth_failure)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
        expect(agent_run.reload).to be_auth_expired
        expect(agent_run.error_message).to eq("OAuth session expired")
      end
    end

    context "when codex auth has expired" do
      let(:agent_run) do
        create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123",
          project: project,
          issue: issue,
          agent_type: "codex",
          container_id: "abc123")
      end

      # @spec TEST-SUITE-051
      before_all do
        TenantContext.with_system_access do
          fixture_user = User.find(user.id)
          fixture_user.runners.find_or_create_by!(runner_key: "cursor")
          fixture_user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        end
      end

      before do
        allow(activity).to receive(:logger).and_return(instance_double(ActiveSupport::Logger, info: nil, warn: nil, error: nil))
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false
        )
        # Re-enable the real preflight method; the shared before stubs it away.
        allow(activity).to receive(:run_runner_preflight!).and_call_original
        # By default harness preflight passes (no-op); individual tests override.
        allow(activity).to receive(:run_harness_preflight!)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)
      end

      it "falls back when harness preflight detects expired auth" do
        codex_harness = instance_double(AgentHarness::Providers::Codex)
        # Only codex has a harness runner; cursor returns nil (no harness preflight).
        preflight_calls = 0
        allow(activity).to receive(:preflight_provider_instance) { (preflight_calls += 1) == 1 ? codex_harness : nil }
        allow(activity).to receive(:logger).and_return(instance_double(ActiveSupport::Logger, info: nil, warn: nil, error: nil))
        allow(activity).to receive(:run_harness_preflight!).and_raise(
          Activities::RunAgentActivity::RunnerExecutionError, "Preflight check failed: Auth token expired: refresh_token_reused"
        )
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "codex", "success" => false, "error_type" => "error"),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(agent_run.runner_switches).to eq(1)
        # Cursor smoke exec + cursor main exec (codex smoke skipped: harness preflight raised first).
        expect(container_service).to have_received(:execute).twice
      end

      it "falls back when smoke exec detects expired auth after harness preflight passes" do
        # codex smoke exec → auth expired, cursor smoke exec → success, cursor main exec → success
        allow(container_service).to receive(:execute).and_return(codex_auth_expired_output, exec_success, exec_success)
        allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.status).to eq("running")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "codex", "success" => false, "error_type" => "error"),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(agent_run.runner_switches).to eq(1)
        expect(container_service).to have_received(:execute).exactly(3).times
        expect_preflight_failure_log(activity, agent_run.id, runner: "codex", reason: "refresh_token_reused")
      end

      it "marks the run as auth_expired when the main execution fails after preflight succeeds" do
        allow(container_service).to receive(:execute).and_return(exec_success, codex_auth_expired_output)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("auth_expired")
        expect(agent_run.auth_provider).to eq("codex")
        expect(agent_run.error_message).to include("refresh_token_reused")
        attempt = agent_run.runners_attempted.find { |entry| entry["error_type"] == "auth_expired" }
        expect(attempt.dig("diagnostics", "classification_provenance", "terminal_diagnostic")).to include("refresh_token_reused")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "codex", "success" => false, "error_type" => "auth_expired")
        )
        expect(agent_run.runner_switches).to eq(0)
        expect(container_service).to have_received(:execute).twice
      end

      it "marks the run as auth_expired when the main execution exits 0 with auth error output" do
        auth_expired_exit0 = Containers::Provision::Result.success(
          stdout: "",
          stderr: <<~STDERR,
            ERROR codex_core::auth: Failed to refresh token: 401 Unauthorized
            "message": "Your refresh token has already been used to generate a new access token. Please try signing in again."
            "code": "refresh_token_reused"
          STDERR
          exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(exec_success, auth_expired_exit0)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("auth_expired")
        expect(agent_run.auth_provider).to eq("codex")
        expect(agent_run.error_message).to include("refresh_token_reused")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "codex", "success" => false, "error_type" => "auth_expired")
        )
      end

      it "records the late stderr refresh-token diagnostic without startup or trailing noise" do # @spec RUNNER-FALLBACK-015
        stderr = ([ "Codex startup diagnostic" ] * 100 + [ "refresh_token_reused", "private-terminal-noise" ]).join("\n")
        result = Containers::Provision::Result.failure(error: "exit 1", stdout: "", stderr: stderr, exit_code: 1)
        allow(container_service).to receive(:execute).and_return(exec_success, result)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        diagnostic = agent_run.reload.runners_attempted
          .find { |entry| entry["error_type"] == "auth_expired" }
          .dig("diagnostics", "classification_provenance", "terminal_diagnostic")
        expect(diagnostic).to include("refresh_token_reused")
        expect(diagnostic).not_to include("Codex startup diagnostic")
        expect(diagnostic).not_to include("private-terminal-noise")
      end

      it "records the late multiline stderr refresh diagnostic without startup or trailing noise" do # @spec RUNNER-FALLBACK-015
        stderr = ([ "Codex startup diagnostic" ] * 100 + [ "Failed to refresh token:", "invalid_client", "private-terminal-noise" ]).join("\n")
        result = Containers::Provision::Result.failure(error: "exit 1", stdout: "", stderr: stderr, exit_code: 1)
        allow(container_service).to receive(:execute).and_return(exec_success, result)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        diagnostic = agent_run.reload.runners_attempted
          .find { |entry| entry["error_type"] == "auth_expired" }
          .dig("diagnostics", "classification_provenance", "terminal_diagnostic")
        expect(diagnostic).to include("Failed to refresh token:")
        expect(diagnostic).to include("invalid_client")
        expect(diagnostic).not_to include("Codex startup diagnostic")
        expect(diagnostic).not_to include("private-terminal-noise")
      end

      it "ignores agent-authored MCP and command data during provider classification" do # @spec RUNNER-FALLBACK-015
        events = [
          codex_mcp_tool_output(content: "Fixture contains authentication_error, not a provider failure"),
          codex_mcp_tool_output(arguments: { query: "authentication_error" }, content: "completed without a provider error"),
          codex_mcp_tool_output(content: "completed", structured_content: { "nested" => [ { "detail" => "authentication_error" } ] }),
          codex_mcp_tool_output(content: "completed", structured_content: { "nested" => [ { "detail" => "quota exceeded: rate limit reached" } ] }),
          codex_mcp_tool_output(content: "unavailable", error: { "message" => "authentication_error" }, status: "failed"),
          codex_command_output(content: "authentication_error in source fixture")
        ]
        result = Containers::Provision::Result.success(stdout: events.join("\n"), stderr: "", exit_code: 0)
        allow(container_service).to receive(:execute).and_return(exec_success, result)

        expect(activity.execute(agent_run_id: agent_run.id)).to include(success: true, final_runner: "codex")
        expect(agent_run.reload).not_to be_auth_expired
        expect(agent_run.runners_attempted).to contain_exactly(hash_including("runner" => "codex", "success" => true))
      end

      it "retains a final provider diagnostic without a trailing newline" do # @spec RUNNER-FALLBACK-015
        result = Containers::Provision::Result.failure(
          error: "exit 1", stdout: codex_provider_auth_error, stderr: "", exit_code: 1
        )
        allow(container_service).to receive(:execute).and_return(exec_success, result)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        attempt = agent_run.reload.runners_attempted.find { |entry| entry["error_type"] == "auth_expired" }
        expect(attempt.fetch("diagnostics")).to include(
          "classification_provenance" => include(
            "origin" => "stdout",
            "category" => "auth_expired",
            "terminal_diagnostic" => include("authentication_error")
          )
        )
      end

      it "classifies a real provider error after malformed and MCP stdout data" do # @spec RUNNER-FALLBACK-015
        stdout = [
          "{malformed JSONL",
          codex_mcp_tool_output(content: "authentication_error in tool result"),
          codex_provider_auth_error
        ].join("\n")
        result = Containers::Provision::Result.failure(error: "exit 1", stdout: stdout, stderr: "", exit_code: 1)
        allow(container_service).to receive(:execute).and_return(exec_success, result)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        attempt = agent_run.reload.runners_attempted.find { |entry| entry["error_type"] == "auth_expired" }
        expect(agent_run).to be_auth_expired
        expect(attempt).to include("error_type" => "auth_expired")
        expect(attempt.fetch("diagnostics")).to include(
          "classification_provenance" => include(
            "origin" => "stdout",
            "category" => "auth_expired",
            "event_path" => "error.message",
            "terminal_diagnostic" => include("authentication_error")
          )
        )
      end

      it "records the matched provider envelope instead of trailing MCP task data" do # @spec RUNNER-FALLBACK-015
        stdout = [
          codex_provider_auth_error,
          codex_mcp_tool_output(content: "authentication_error authored by the completed MCP tool")
        ].join("\n")
        result = Containers::Provision::Result.failure(error: "exit 1", stdout: stdout, stderr: "", exit_code: 1)
        allow(container_service).to receive(:execute).and_return(exec_success, result)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        attempt = agent_run.reload.runners_attempted.find { |entry| entry["error_type"] == "auth_expired" }
        diagnostic = attempt.dig("diagnostics", "classification_provenance", "terminal_diagnostic")
        expect(diagnostic).to include("authentication_error")
        expect(diagnostic).not_to include("completed MCP tool")
      end

      it "marks the run as auth_expired when preflight exits 0 with auth error output" do
        auth_expired_exit0 = Containers::Provision::Result.success(
          stdout: "",
          stderr: <<~STDERR,
            ERROR codex_core::auth: Failed to refresh token: 401 Unauthorized
            "message": "Your refresh token has already been used to generate a new access token. Please try signing in again."
            "code": "refresh_token_reused"
          STDERR
          exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(auth_expired_exit0)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("auth_expired")
        expect(agent_run.auth_provider).to eq("codex")
        expect(agent_run.error_message).to include("refresh_token_reused")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "codex", "success" => false, "error_type" => "auth_expired")
        )
      end

      it "treats generic refresh failures during preflight as ordinary runner errors" do
        generic_refresh_failure = Containers::Provision::Result.failure(
          error: "exit 1",
          stdout: "",
          stderr: "ERROR codex_core::auth: Failed to refresh token: 500 Internal Server Error",
          exit_code: 1
        )
        # codex smoke exec → failure, cursor smoke exec → success, cursor main exec → success
        allow(container_service).to receive(:execute).and_return(generic_refresh_failure, exec_success, exec_success)
        allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.status).to eq("running")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "codex", "success" => false, "error_type" => "error"),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(agent_run.runner_switches).to eq(1)
        expect(container_service).to have_received(:execute).exactly(3).times
      end

      it "uses a finite cold-start allowance for Codex smoke preflight" do # @spec RUNNER-FALLBACK-020
        allow(container_service).to receive(:execute).and_return(codex_auth_expired_output, exec_success)
        allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
        allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

        activity.execute(agent_run_id: agent_run.id)

        expect(container_service).to have_received(:execute).with(
          array_including("-"),
          hash_including(
            stdin_data: "Reply with exactly OK.",
            timeout: 60,
            idle_timeout: 60
          )
        )
      end

      # @spec RUNNER-FALLBACK-020
      it "accepts a healthy proxy runner whose cold CLI response takes fourteen seconds" do
        runner = user.runners.find_or_create_by!(runner_key: "codex")
        runner.update!(auth_type: "subscription")
        allow(container_service).to receive(:execute) do |_command, timeout:, **_options|
          if timeout < 14
            raise Containers::Provision::TimeoutError.new("Command timed out after #{timeout} seconds",
              diagnostics: { container_stop_requested: true, elapsed_seconds: 14, output_received: true })
          end

          Containers::Provision::Result.success(stdout: "OK", stderr: "", exit_code: 0)
        end

        expect {
          run_smoke_preflight(activity: activity, agent_run: agent_run,
            container_service: container_service, provider: runner, user: user)
        }.not_to raise_error
        expect(container_service).to have_received(:execute).once
      end

      # @spec RUNNER-FALLBACK-020
      it "preserves an explicitly shorter runner smoke deadline" do
        runner = create_opencode_provider_for(user)
        runner.update!(config: runner.config.merge("opencode" => runner.opencode_config.merge("preflight_timeout_seconds" => "10")))
        allow(container_service).to receive(:execute).and_raise(
          Containers::Provision::TimeoutError.new("Command timed out after 10 seconds",
            diagnostics: { container_stop_requested: true, elapsed_seconds: 14, output_received: true })
        )

        expect {
          run_smoke_preflight(activity: activity, agent_run: agent_run,
            container_service: container_service, provider: runner, user: user)
        }.to raise_error(described_class::PreflightTimeoutError, /after 1 attempt/)
        expect(container_service).to have_received(:execute).with(%w[echo ok], hash_including(timeout: 10, idle_timeout: 10)).once
      end

      it "uses a longer timeout for direct-outbound provider preflight" do
        opencode_provider = create_opencode_provider_for(user)
        allow(container_service).to receive(:execute).and_return(exec_success)

        run_smoke_preflight(
          activity: activity,
          agent_run: agent_run,
          container_service: container_service,
          provider: opencode_provider,
          user: user
        )

        expect(container_service).to have_received(:execute).with(
          %w[echo ok],
          hash_including(
            timeout: described_class::DIRECT_OUTBOUND_PREFLIGHT_TIMEOUT_SECONDS,
            idle_timeout: described_class::DIRECT_OUTBOUND_PREFLIGHT_TIMEOUT_SECONDS
          )
        )
      end

      it "retries the smoke execution once when the execution environment remains live" do # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
        opencode_provider = create_opencode_provider_for(user)
        timeout_error = Containers::Provision::TimeoutError.new("Command timed out after 60 seconds")
        allow(container_service).to receive(:execute).and_raise(timeout_error)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(described_class::PreflightTimeoutError, /timed out.*on both attempts/)

        expect(container_service).to have_received(:execute).twice
        expect(container_service).to have_received(:container_running?).once
      end

      # @spec RUNNER-FALLBACK-006
      it "reports expired Claude authentication before truncating a failed smoke response" do
        runner = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        message = "Failed to authenticate: OAuth session expired and could not be refreshed"
        envelope = { usage: { padding: "x" * 600 }, type: "result", subtype: "success",
          is_error: true, result: message }.to_json
        allow(container_service).to receive(:execute).and_return(
          Containers::Provision::Result.failure(error: "exit 1", stdout: envelope, stderr: "", exit_code: 1)
        )

        expect {
          run_smoke_preflight(activity: activity, agent_run: agent_run, container_service: container_service,
            provider: runner, user: user)
        }.to raise_error(described_class::RunnerAuthExpiredError, message)
      end

      # @spec RUNNER-FALLBACK-003
      it "classifies a preflight streaming-event abort as an execution error, not rate_limited" do
        opencode_provider = create_opencode_provider_for(user)
        allow(container_service).to receive(:execute).and_raise(
          Containers::Provision::OutputAbortError.new(
            "Process aborted: streaming error event detected",
            matched_output: "streaming_event:error", source: :streaming_event,
            detail: "The configured model is not supported."
          )
        )

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(described_class::RunnerExecutionError, /streaming event/)
      end

      # @spec RUNNER-FALLBACK-014
      it "does not retry a container with watchdog stop intent while Docker still reports running" do
        timeout_error = Containers::Provision::TimeoutError.new(
          "Command timed out after 60 seconds", diagnostics: { container_stop_requested: true })
        allow(container_service).to receive(:execute).and_raise(timeout_error)

        expect {
          run_smoke_preflight(activity: activity, agent_run: agent_run,
            container_service: container_service, provider: create_opencode_provider_for(user), user: user)
        }.to raise_error(described_class::PreflightTimeoutError, /after 1 attempt/) { |error|
          expect(error.diagnostics).to include(container_stop_requested: true)
        }

        expect(container_service).to have_received(:execute).once
        expect(container_service).not_to have_received(:container_running?)
      end

      it "succeeds if the smoke execution passes on the retry after a first timeout" do
        opencode_provider = create_opencode_provider_for(user)
        timeout_error = Containers::Provision::TimeoutError.new("Command timed out after 60 seconds")
        call_count = 0
        allow(container_service).to receive(:execute) do
          call_count += 1
          call_count == 1 ? raise(timeout_error) : exec_success
        end

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.not_to raise_error

        expect(container_service).to have_received(:execute).twice
      end

      it "preserves the first timeout and its diagnostics when cleanup invalidates the container" do # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
        timeout_error = Containers::Provision::TimeoutError.new(
          "Command timed out after 60 seconds",
          diagnostics: { "elapsed_seconds" => 60, "output_received" => true }
        )
        allow(container_service).to receive(:execute) do
          AgentRun.where(id: agent_run.id).update_all(container_id: nil)
          raise timeout_error
        end

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: create_opencode_provider_for(user),
            user: user
          )
        }.to raise_error(described_class::PreflightTimeoutError, /after 1 attempt because the execution environment is unavailable/) { |error|
          expect(error.diagnostics).to include("elapsed_seconds" => 60, "output_received" => true)
        }

        expect(container_service).to have_received(:execute).once
      end

      it "does not retry the stale environment when cleanup replaces its persisted container" do # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
        timeout_error = Containers::Provision::TimeoutError.new(
          "Command timed out after 60 seconds",
          diagnostics: { "elapsed_seconds" => 60 }
        )
        allow(container_service).to receive(:execute) do
          AgentRun.where(id: agent_run.id).update_all(container_id: "replacement-container")
          raise timeout_error
        end

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: create_opencode_provider_for(user),
            user: user
          )
        }.to raise_error(described_class::PreflightTimeoutError, /after 1 attempt because the execution environment is unavailable/)

        expect(container_service).to have_received(:execute).once
      end

      it "uses a runner-specific preflight timeout override for opencode" do
        opencode_provider = create_opencode_provider_for(user)
        opencode_provider.update!(config: opencode_provider.config.merge("opencode" => opencode_provider.opencode_config.merge("preflight_timeout_seconds" => "90")))
        allow(container_service).to receive(:execute).and_return(exec_success)

        run_smoke_preflight(
          activity: activity,
          agent_run: agent_run,
          container_service: container_service,
          provider: opencode_provider,
          user: user
        )

        expect(container_service).to have_received(:execute).with(
          %w[echo ok],
          hash_including(timeout: 90, idle_timeout: 90)
        )
      end

      it "classifies direct-outbound preflight exit 137 as infrastructure failure when the container died and includes diagnostics" do
        opencode_provider = create_opencode_provider_for(user)
        allow(container_service).to receive(:execute).and_return(
          sigkill_preflight_failure(container_running: false)
        )

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(
          described_class::PreStartInfrastructureError,
          /Container unavailable during preflight \(exit code 137\)/
        ) { |error| expect(error.diagnostics).to include(container_running: false, oom_killed: false, exit_code: 137) }
      end

      it "classifies OOM-killed preflight exit 137 as infrastructure failure" do
        opencode_provider = create_opencode_provider_for(user)
        allow(container_service).to receive(:execute).and_return(oom_preflight_failure)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(
          described_class::RunnerInfraExecutionError,
          /container OOM-killed; memory limit 4.0 GB/
        )
      end

      it "keeps preflight exit 137 on the runner failure path when the container is still running" do
        opencode_provider = create_opencode_provider_for(user)
        allow(container_service).to receive(:execute).and_return(sigkill_preflight_failure)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(
          described_class::RunnerExecutionError,
          /Preflight check failed: Agent exited with code 137 \(process killed by SIGKILL; container OOM not reported; configured memory limit 4.0 GB, container_running=true\): > build · MiniMax-M3/
        )
      end

      # @spec RUNNER-FALLBACK-004
      it "repairs the opencode state tmpfs and retries when preflight fails on a WAL checkpoint error" do
        opencode_provider = create_opencode_provider_for(user)
        checkpoint_failure = wal_checkpoint_preflight_failure
        repair_success = Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: 0)
        allow(container_service).to receive(:execute).and_return(checkpoint_failure, repair_success, exec_success)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.not_to raise_error

        # The state dir is a tmpfs mountpoint: the repair must wipe its
        # contents in place (rm -rf on the mountpoint fails EBUSY and would
        # short-circuit the seed restore) and re-seed from the image.
        expect(container_service).to have_received(:execute).with(
          [ "sh", "-c",
           "find /home/agent/.local/share/opencode -mindepth 1 -delete && " \
           "if [ -d /opt/opencode-seed ]; then cp -a /opt/opencode-seed/. /home/agent/.local/share/opencode/; fi" ],
          hash_including(timeout: 30, stream: false)
        )
        expect(container_service).to have_received(:execute).exactly(3).times
      end

      # @spec RUNNER-FALLBACK-004 — the repair exec result must not be
      # silently discarded: a non-zero exit is logged and the bounded retry
      # still runs.
      it "logs a repair failure and still retries the smoke once when the repair command fails" do
        opencode_provider = create_opencode_provider_for(user)
        repair_failure = Containers::Provision::Result.failure(error: "exit 1", stdout: "", stderr: "cannot delete", exit_code: 1)
        logger = instance_double(ActiveSupport::Logger, debug: nil, info: nil, warn: nil, error: nil)
        allow(activity).to receive(:logger).and_return(logger)
        allow(container_service).to receive(:execute).and_return(wal_checkpoint_preflight_failure, repair_failure, exec_success)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.not_to raise_error

        expect(logger).to have_received(:error).with(hash_including(
          message: "agent_execution.preflight_runner_state_repair_failed", agent_run_id: agent_run.id, runner: "opencode", exit_code: 1))
        expect(logger).not_to have_received(:warn).with(hash_including(message: "agent_execution.preflight_runner_state_repaired"))
        expect(container_service).to have_received(:execute).exactly(3).times
      end

      # @spec RUNNER-FALLBACK-004
      it "fails the preflight when the WAL checkpoint failure persists after repair" do
        opencode_provider = create_opencode_provider_for(user)
        checkpoint_failure = wal_checkpoint_preflight_failure
        repair_success = Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: 0)
        allow(container_service).to receive(:execute).and_return(checkpoint_failure, repair_success, checkpoint_failure)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(
          described_class::RunnerExecutionError,
          /Failed query: PRAGMA wal_checkpoint/
        )

        expect(container_service).to have_received(:execute).exactly(3).times
      end

      # @spec RUNNER-FALLBACK-004 — Kilocode is an OpenCode fork with the
      # identical WAL-checkpoint ENOSPC failure signature.
      it "repairs the kilocode state tmpfs and retries when preflight fails on a WAL checkpoint error" do
        kilocode_provider = create_kilocode_provider_for(user)
        checkpoint_failure = wal_checkpoint_preflight_failure
        repair_success = Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: 0)
        allow(container_service).to receive(:execute).and_return(checkpoint_failure, repair_success, exec_success)

        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: kilocode_provider,
            user: user
          )
        }.not_to raise_error

        expect(container_service).to have_received(:execute).with(
          [ "sh", "-c",
           "find /home/agent/.local/share/kilo -mindepth 1 -delete && " \
           "if [ -d /opt/kilo-seed ]; then cp -a /opt/kilo-seed/. /home/agent/.local/share/kilo/; fi" ],
          hash_including(timeout: 30, stream: false)
        )
        expect(container_service).to have_received(:execute).exactly(3).times
      end

      # @spec RUNNER-FALLBACK-006
      it "marks the runner rate-limited when a nonzero preflight surfaces an insufficient credits error" do
        opencode_provider = create_opencode_provider_for(user)
        credit_error = Containers::Provision::Result.failure(
          error: "exit 1",
          stdout: "",
          stderr: "402 Insufficient Balance\nInsufficient Balance (type=unknown_error param=invalid_request_error)",
          exit_code: 1
        )
        allow(container_service).to receive(:execute).and_return(credit_error)
        expect {
          run_smoke_preflight(
            activity: activity,
            agent_run: agent_run,
            container_service: container_service,
            provider: opencode_provider,
            user: user
          )
        }.to raise_error(described_class::ProviderRateLimitError, /credit\/quota exhausted/)
      end

      it "opens the runner circuit after three consecutive preflight timeouts and skips later runs during cooldown" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(circuit_breaker_failure_threshold: 10)
        allow(Containers::Provision).to receive(:reconnect).and_return(container_service)
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::PreflightTimeoutError,
          "Preflight check failed: Runner smoke preflight timed out after 30s"
        )

        trip_runner_circuit_with_preflight_timeouts(activity: activity, project: project, runner: runner)

        state = user.runner_states.find_by!(runner_name: runner.state_key)
        expect(state).to be_circuit_open

        skipped_run = create_runner_backed_agent_run(project: project, runner: runner)

        expect(activity).not_to receive(:run_agent_with_runner)
        expect_all_runners_exhausted(activity: activity, agent_run: skipped_run)

        expect(skipped_run.reload.runners_attempted).to include(
          hash_including(
            "error_type" => "unavailable",
            "error_message" => "Skipped because runner circuit is open"
          )
        )
      end

      it "marks the agent run as rate_limited (not failed) when every runner is circuit-open" do
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 10,
          circuit_breaker_timeout_seconds: 600
        )
        runner = user.runners.find_by!(runner_key: "claude")
        create_open_runner_state(user: user, runner: runner, opened_at: Time.current)

        skipped_run = create_runner_backed_agent_run(project: project, runner: runner)
        expect(activity).not_to receive(:run_agent_with_runner)
        expect_all_runners_exhausted(activity: activity, agent_run: skipped_run)

        skipped_run.reload
        expect(skipped_run.status).to eq("rate_limited")
        expect(skipped_run.error_message).to include("circuit open")
        expect(skipped_run.rate_limited_until).to be_within(2.minutes).of(10.minutes.from_now)
      end

      it "reopens a half-open runner circuit when the recovery preflight times out" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 10,
          circuit_breaker_timeout_seconds: 300
        )
        state = create_open_runner_state(user: user, runner: runner, opened_at: 10.minutes.ago)
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::PreflightTimeoutError,
          "Preflight check failed: Runner smoke preflight timed out after 30s"
        )

        timed_out_run = create_runner_backed_agent_run(project: project, runner: runner)
        expect_all_runners_exhausted(activity: activity, agent_run: timed_out_run)

        state.reload
        expect(state).to be_circuit_open
        expect(state.circuit_opened_at).to be_within(5.seconds).of(Time.current)

        skipped_run = create_runner_backed_agent_run(project: project, runner: runner)

        expect(activity).not_to receive(:run_agent_with_runner)
        expect_all_runners_exhausted(activity: activity, agent_run: skipped_run)
      end

      # @spec TEST-SUITE-052
      it "does not trip the circuit breaker for model-not-found (deterministic config) errors" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 1
        )
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Runner model not found error from claude: Error: Model not found: bad-model\nProviderModelNotFoundError"
        )

        run = create_runner_backed_agent_run(project: project, runner: runner)
        expect_all_runners_exhausted(activity: activity, agent_run: run)

        state = user.runner_states.find_by(runner_name: runner.state_key)
        expect(state).to be_nil.or(satisfy(&:circuit_closed?))
      end

      # @spec TEST-SUITE-052
      it "does not trip the circuit breaker for cli-version-outdated (deterministic config) errors" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 1
        )
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Agent exited with code 1: The 'gpt-5.5' model requires a newer version of Codex CLI"
        )

        run = create_runner_backed_agent_run(project: project, runner: runner)
        expect_all_runners_exhausted(activity: activity, agent_run: run)

        state = user.runner_states.find_by(runner_name: runner.state_key)
        expect(state).to be_nil.or(satisfy(&:circuit_closed?))
      end

      # @spec TEST-SUITE-052, RUNNER-FALLBACK-025
      it "does not trip the circuit breaker for preflight exit 137 infrastructure failures" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 1
        )
        run = create_runner_backed_agent_run(project: project, runner: runner)
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::PreStartInfrastructureError.new("Preflight failed",
            diagnostics: { exit_code: 137, oom_killed: false, container_running: false })
        )

        expect_all_runners_exhausted(activity: activity, agent_run: run, error_type: "PreStartInfrastructureFailed")
        expect(run.reload.runners_attempted.last.fetch("diagnostics")).to include("container_running" => false)

        state = user.runner_states.find_by(runner_name: runner.state_key)
        expect(state).to be_nil.or(satisfy(&:circuit_closed?))
      end

      # @spec TEST-SUITE-052
      it "trips the circuit breaker when preflight exit 137 leaves the container running" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 1
        )
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Preflight check failed: Agent exited with code 137 (process killed by SIGKILL; container OOM not reported; configured memory limit 4.0 GB, container_running=true): > build · MiniMax-M3"
        )
        allow(Containers::Provision).to receive(:reconnect).and_return(container_service)
        allow(container_service).to receive(:container_running?).and_return(true)

        run = create_runner_backed_agent_run(project: project, runner: runner)
        expect_all_runners_exhausted(activity: activity, agent_run: run)

        state = user.runner_states.find_by(runner_name: runner.state_key)
        expect(state).to be_circuit_open
      end

      it "still records the attempt with error_type 'error' for deterministic config errors" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(fallback_enabled: false, fallback_runners: [])
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Runner model not found error from claude: Error: Model not found: bad-model\nProviderModelNotFoundError"
        )

        run = create_runner_backed_agent_run(project: project, runner: runner)
        expect_all_runners_exhausted(activity: activity, agent_run: run)

        run.reload
        attempt = run.runners_attempted.first
        expect(attempt["error_type"]).to eq("error")
        expect(attempt["error_message"]).to include("model not found error")
      end

      it "still trips the circuit breaker for transient execution errors" do
        runner = user.runners.find_by!(runner_key: "claude")
        user.settings.update!(
          fallback_enabled: false,
          fallback_runners: [],
          circuit_breaker_failure_threshold: 3
        )
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Agent exited with code 1: connection refused"
        )

        3.times do
          run = create_runner_backed_agent_run(project: project, runner: runner)
          expect_all_runners_exhausted(activity: activity, agent_run: run)
        end

        state = user.runner_states.find_by!(runner_name: runner.state_key)
        expect(state).to be_circuit_open
      end

      it "calls harness preflight_check with the main execution env and timeout" do
        harness_provider = recording_harness_preflight_provider
        allow(activity).to receive(:preflight_provider_instance).and_return(harness_provider)
        allow(activity).to receive(:run_harness_preflight!).and_call_original
        allow(activity).to receive(:command_env_for).and_wrap_original do |original, command_context, prompt|
          if prompt == "Reply with exactly OK."
            { "PROMPT_KIND" => "preflight" }
          else
            original.call(command_context, prompt).merge("PROMPT_KIND" => "main")
          end
        end
        allow_successful_agent_execution

        activity.execute(agent_run_id: agent_run.id)

        expect(harness_provider.preflight_calls).to include(
          env: hash_including("PROMPT_KIND" => "main"),
          timeout: described_class::PREFLIGHT_TIMEOUT_SECONDS
        )
      end

      # @spec RUNNER-FALLBACK-013 RUNNER-FALLBACK-018
      it "uses the structured MiniMax Token Plan limit to mark the attempt and fall back" do
        api_key = create(:runner_api_key, user: user, api_service_type: "minimax")
        minimax_runner = create(:runner, :api_key, user: user, runner_key: "opencode",
          provider_api_key: api_key, config: { "opencode" => { "model" => "MiniMax-M3", "api_provider" => "minimax" } })
        fallback = user.runners.find_or_create_by!(runner_key: "cursor")
        agent_run.update!(agent_type: "opencode", runner: minimax_runner)
        user.settings.update!(fallback_enabled: true, fallback_runners: [ fallback.runner_key ])
        allow(activity).to receive(:build_runner_order).and_return([ minimax_runner.routing_key, fallback.routing_key ])
        reset_at = 45.minutes.from_now.change(usec: 0)
        stub_minimax_token_plan_preflight(minimax_runner:, reset_at:)
        allow_successful_agent_execution

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result).to include(success: true)
        expect_minimax_rate_limited_fallback(agent_run:, minimax_runner:, fallback:, reset_at:)
      end

      # @spec RUNNER-FALLBACK-013
      it "parks a Token Plan-limited run using the bounded subscription retry window when no reset is supplied" do
        freeze_time do
          api_key = create(:runner_api_key, user: user, api_service_type: "minimax")
          minimax_runner = create(:runner, :api_key, user: user, runner_key: "opencode",
            provider_api_key: api_key, config: { "opencode" => { "model" => "MiniMax-M3", "api_provider" => "minimax" } })
          agent_run.update!(agent_type: "opencode", runner: minimax_runner)
          allow(activity).to receive(:run_agent_with_runner).and_raise(
            described_class::ProviderRateLimitError.new(
              "Subscription usage limit reached for opencode",
              limit_kind: :subscription_usage
            )
          )

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

          agent_run.reload
          expect(agent_run.status).to eq("rate_limited")
          expect(agent_run.error_message).to include("subscription usage limit")
          expect(agent_run.rate_limited_until).to eq(described_class::SUBSCRIPTION_USAGE_LIMIT_BACKOFF.from_now)
        end
      end

      # @spec RUNNER-FALLBACK-023
      it "records the request identity of a launched attempt separately from the original selection" do
        provider_api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
        opencode_runner = create_opencode_provider_entry(user: user, api_key: provider_api_key, name: nil,
          model: "moonshotai/kimi-k2-0905", api_provider: "openrouter")
        create(:model_selection, agent_run: agent_run, llm_model: create(:llm_model, model_id: "different-model", provider: "openrouter"))
        agent_run.update!(agent_type: "opencode", runner: opencode_runner)
        allow(activity).to receive(:build_runner_order).and_return([ opencode_runner.routing_key ])
        rate_limit = described_class::ProviderRateLimitError.new("Rate limited by opencode", reset_at: 30.minutes.from_now)
        allow(activity).to receive(:run_agent_with_runner).and_raise(rate_limit)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /rate limited/)

        attempt = agent_run.reload.runners_attempted.detect { |a| a["runner"] == opencode_runner.routing_key }
        expect(attempt).to include(
          "error_type" => "rate_limited",
          "selected_model_id" => "different-model",
          "request_model_id" => "openrouter/moonshotai/kimi-k2-0905"
        )
      end

      # @spec RUNNER-FALLBACK-013
      it "keeps a mixed rate-limit diagnostic from claiming every runner has a subscription limit" do
        minimax_api_key = create(:runner_api_key, user: user, api_service_type: "minimax")
        minimax_runner = create(:runner, :api_key, user: user, runner_key: "opencode",
          provider_api_key: minimax_api_key,
          config: { "opencode" => { "model" => "MiniMax-M3", "api_provider" => "minimax" } })
        metered_runner = user.runners.find_by!(runner_key: "claude")
        agent_run.update!(runner: metered_runner)
        allow(activity).to receive(:build_runner_order).and_return([ metered_runner.routing_key, minimax_runner.routing_key ])

        attempts = 0
        allow(activity).to receive(:run_agent_with_runner).and_wrap_original do |_original, *_args|
          attempts += 1
          limit_kind = attempts == 1 ? :metered_credit : :subscription_usage
          raise described_class::ProviderRateLimitError.new("Runner rate limited", limit_kind: limit_kind)
        end

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        expect(agent_run.reload.error_message).to start_with("All runners rate limited:")
        expect(agent_run.error_message).not_to include("subscription usage limit")
      end

      # @spec RUNNER-FALLBACK-013
      it "leaves a non-limit harness preflight failure on the transport-error path" do
        api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
        opencode_runner = create(:runner, :api_key, user: user, runner_key: "opencode",
          provider_api_key: api_key, config: { "opencode" => { "model" => "moonshotai/kimi-k2", "api_provider" => "openrouter" } })
        agent_run.update!(agent_type: "opencode", runner: opencode_runner)
        allow(activity).to receive(:run_agent_with_runner).and_raise(
          described_class::RunnerExecutionError,
          "Harness preflight failed: provider unavailable"
        )

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        expect(agent_run.reload.status).to eq("failed")
        expect(agent_run.runners_attempted.first).to include("error_type" => "error")
      end

      # @spec RUNNER-FALLBACK-018
      it "retains safe harness diagnostics and drops provider payloads" do
        provider = Object.new
        provider.define_singleton_method(:preflight_check) do |**_|
          { healthy: false, reason: "provider unavailable", error_category: :transient,
            diagnostics: { http_status: 503, retryable: true, retry_after_seconds: 20,
                           code: "server_error", stage: "request", body: "secret-token", endpoint: "https://secret" } }
        end
        allow(activity).to receive(:run_harness_preflight!).and_call_original

        expect {
          activity.send(:run_harness_preflight!, agent_run: agent_run,
            harness_provider: provider, runner: "opencode", execution_env: {}, provider_runtime: nil)
        }.to raise_error(described_class::RunnerExecutionError) { |error|
          expect(error.diagnostics).to include(error_category: "transient", http_status: 503, retryable: true)
          expect(error.diagnostics.to_json).not_to include("secret", "endpoint", "body")
        }
        log = AgentRunLog.where(agent_run: agent_run, content: "agent_execution.preflight_diagnostics").last
        expect(log.metadata).to include("http_status" => 503, "runner" => "opencode")
      end

      # @spec RUNNER-FALLBACK-018
      it "persists the public MiniMax preflight diagnostic contract" do
        transport = instance_double(AgentHarness::Api::ChatTransport)
        allow(transport).to receive(:call).and_return(
          status: :failed, error: { category: :authentication, code: :invalid_credential,
            http_status: 401, retryable: false, message: "secret-token" })
        provider = AgentHarness::Providers::Opencode.new(preflight_transport: transport)
        runtime = AgentHarness::ProviderRuntime.new(api_provider: "minimax", model: "MiniMax-M3",
          base_url: "https://example.test/anthropic")
        allow(activity).to receive(:run_harness_preflight!).and_call_original

        expect {
          activity.send(:run_harness_preflight!, agent_run: agent_run,
            harness_provider: provider, runner: "opencode",
            execution_env: { "MINIMAX_API_KEY" => "secret-token" }, provider_runtime: runtime)
        }.to raise_error(described_class::RunnerExecutionError) { |error|
          expect(error.diagnostics).to include(error_category: "authentication", code: "invalid_credential",
            http_status: 401, retryable: false, provider_stage: "provider_request")
        }
        log = AgentRunLog.where(agent_run: agent_run, content: "agent_execution.preflight_diagnostics").last
        expect(log.metadata).to include("code" => "invalid_credential", "provider_stage" => "provider_request")
        expect(log.metadata.to_json).not_to include("secret-token", "example.test")
      end

      # @spec RUNNER-FALLBACK-006
      it "classifies the public Claude structured usage-limit envelope" do
        envelope = { type: "result", subtype: "success", is_error: true,
          api_error_status: 429, api_error: "usage_limit_reached",
          result: "You've hit your 5-hour limit · resets 7:40am (UTC)" }.to_json

        expect(activity.send(:claude_session_limit_error?, "claude", envelope, "")).to be(true)
      end

      # @spec RUNNER-FALLBACK-018
      it "marks unsupported diagnostic fields unavailable without retaining strings" do
        result = activity.send(:safe_preflight_diagnostics,
          { error_category: "secret-token", diagnostics: { code: "secret-token", http_status: "secret-token", retryable: "yes" } })

        expect(result).to eq(diagnostics_status: "unavailable")
      end

      # @spec RUNNER-FALLBACK-013
      it "handles an unhealthy harness preflight result without an error category" do
        harness_provider = instance_double(AgentHarness::Providers::Codex)
        preflight_signature = instance_double(
          Method,
          parameters: [ [ :keyreq, :env ], [ :keyreq, :timeout ] ]
        )
        allow(activity).to receive(:run_harness_preflight!).and_call_original
        allow(harness_provider).to receive(:method).with(:preflight_check).and_return(preflight_signature)
        allow(harness_provider).to receive(:preflight_check).with(env: {}, timeout: described_class::PREFLIGHT_TIMEOUT_SECONDS).and_return(
          { healthy: false, reason: "provider reachability check failed" }
        )

        expect {
          activity.send(:run_harness_preflight!, agent_run: agent_run,
            harness_provider: harness_provider, runner: "codex", execution_env: {}, provider_runtime: nil)
        }.to raise_error(
          described_class::RunnerExecutionError,
          /Harness preflight failed: provider reachability check failed/
        )
      end

      context "when codex subscription auth is active" do
        let(:codex_provider) do
          user.runners.find_or_create_by!(runner_key: "codex").tap do |p|
            p.update!(auth_type: "subscription")
          end
        end
        let(:agent_run) do
          create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123",
            project: project,
            issue: issue,
            agent_type: "codex",
            runner: codex_provider,
            container_id: "abc123")
        end

        before do
          user.runners.find_or_create_by!(runner_key: "cursor")
          user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
          allow(activity).to receive(:logger).and_return(instance_double(ActiveSupport::Logger, info: nil, warn: nil, error: nil))
          allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
          allow(activity).to receive(:run_runner_preflight!).and_call_original
          allow(activity).to receive(:run_harness_preflight!).and_call_original
        end

        it "skips harness preflight and uses smoke exec preflight instead" do
          harness_provider = instance_double(AgentHarness::Providers::Codex)
          allow(activity).to receive(:preflight_provider_instance).and_return(harness_provider)
          # If harness preflight were called, it would raise — proving the skip works.
          allow(harness_provider).to receive(:preflight_check).and_raise(
            "harness preflight should not be called for subscription auth"
          )
          allow(container_service).to receive(:execute).and_return(exec_success)
          allow(git_ops).to receive(:commit_uncommitted_changes).and_return(false)
          allow(git_ops).to receive(:has_changes_since?).with("pre_agent_sha_abc123").and_return(false)

          result = activity.execute(agent_run_id: agent_run.id)

          agent_run.reload
          expect(result).to include(success: true)
          expect(agent_run.status).to eq("running")
          expect(container_service).to have_received(:execute).at_least(:twice)
        end
      end
    end

    context "when agent times out (wall clock)" do
      before do
        allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
        allow(container_service).to receive(:execute)
          .and_raise(Containers::Provision::TimeoutError)
      end

      it "persists a wall-clock timeout, queues processing and raises exhaustion" do
        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("wall_clock_timeout")
      end

      it "does not enqueue ProcessRunQueueJob when another process finished the run first" do
        allow(container_service).to receive(:execute) do
          agent_run.update!(status: "completed", completed_at: Time.current)
          raise Containers::Provision::TimeoutError
        end

        expect(ProcessRunQueueJob).not_to receive(:perform_later)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError)
      end
    end

    context "when agent hits startup timeout" do
      before do
        allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
        allow(container_service).to receive(:execute)
          .and_raise(Containers::Provision::StartupTimeoutError)
      end

      it "persists startup timeout diagnostics and raises exhaustion" do
        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("startup_timeout")
        expect(agent_run.runners_attempted.first["diagnostics"]).to include(
          "timeout_type" => "startup", "output_received" => false
        )
      end
    end

    context "when Claude hits the silent-startup heartbeat bug signature" do
      let(:heartbeat_bug_diagnostics) do
        {
          "elapsed_seconds" => 370.5,
          "output_received" => false,
          "stdout_bytes" => 0,
          "stderr_bytes" => 0,
          "heartbeat_supported" => true,
          "heartbeat_path_configured" => true,
          "heartbeat_active" => nil,
          "heartbeat_age_seconds" => nil
        }
      end

      before do
        user.runner_states.create!(runner_name: "claude", failure_count: 0, circuit_state: "closed")
        allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
        allow(container_service).to receive(:execute)
          .and_raise(
            Containers::Provision::StartupTimeoutError.new(
              "No output received within 360 seconds",
              diagnostics: heartbeat_bug_diagnostics
            )
          )
      end

      it "preserves failure classification, queue and circuit state for the heartbeat startup bug" do
        expect {
          expect {
            activity.execute(agent_run_id: agent_run.id)
          }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
        }.not_to have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        aggregate_failures do
          expect(agent_run.status).to eq("failed")
          expect(agent_run.error_message).to eq("All runners exhausted: claude_code")
          expect(agent_run.runners_attempted.first).to include("runner" => "claude_code", "error_type" => "error")
          expect(agent_run.runners_attempted.first["error_message"]).to include("known Claude heartbeat/MCP startup bug")
          expect_heartbeat_setup_diagnosis(agent_run.runners_attempted.first)
          expect(agent_run.runners_attempted.first.dig("diagnostics", "startup_timeout_seconds"))
            .to eq(described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["claude"])
          state = user.runner_states.find_by!(runner_name: "claude")
          expect(state.failure_count).to eq(0)
          expect(state.circuit_state).to eq("closed")
        end
      end

      # @spec RUNNER-FALLBACK-022
      it "records a bounded startup diagnosis and falls back to another eligible runner" do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        calls = 0
        allow(container_service).to receive(:execute) do
          calls += 1
          raise Containers::Provision::StartupTimeoutError.new(
            "No output received within 360 seconds",
            diagnostics: heartbeat_bug_diagnostics
          ) if calls == 1

          exec_success
        end
        allow(git_ops).to receive_messages(commit_uncommitted_changes: false, has_changes_since?: false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result).to include(success: true, final_runner: "cursor")
        attempts = agent_run.reload.runners_attempted
        expect_heartbeat_setup_diagnosis(attempts.first)
        expect(attempts.first).to include("runner" => "claude_code", "success" => false, "error_type" => "error")
        expect(attempts.first.dig("diagnostics", "stdout_bytes")).to eq(0)
        expect(attempts.first.dig("diagnostics", "stderr_bytes")).to eq(0)
        expect(attempts.last).to include("runner" => "cursor", "success" => true)
      end
    end

    context "when agent hits idle timeout" do
      before do
        allow(git_ops).to receive(:head_sha).and_return("pre_agent_sha_abc123")
        allow(container_service).to receive(:execute)
          .and_raise(Containers::Provision::IdleTimeoutError)
      end

      it "persists an idle timeout and raises exhaustion" do
        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("idle_timeout")
        expect(agent_run.runners_attempted.first["diagnostics"]).to include(
          "timeout_type" => "idle",
          "effective_timeout_seconds" => AGENT_TIMEOUT_DEFAULT,
          "startup_timeout_seconds" => described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["claude"],
          "idle_timeout_seconds" => described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["claude_code"],
          "heartbeat_supported" => true
        )
      end
    end

    context "when a timeout invalidates the container before fallback" do
      before do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
        execute_calls = 0
        allow(container_service).to receive(:execute) do
          execute_calls += 1
          if execute_calls == 1
            AgentRun.where(id: agent_run.id).update_all(container_id: nil)
            raise Containers::Provision::TimeoutError.new(
              "execution timed out",
              diagnostics: { "elapsed_seconds" => 901.2, "output_received" => true, "heartbeat_active" => false }
            )
          else
            exec_success
          end
        end
        allow(Containers::Provision).to receive(:reconnect) do |agent_run:, container_id:|
          raise "unexpected container id #{container_id}" unless [ "abc123", "reprovisioned-123" ].include?(container_id)

          container_service
        end
      end

      it "reprovisions the container and continues with the fallback runner" do
        expect(agent_run).to receive(:provision_execution_environment).with(restart_provisioning_cycle: true) do
          agent_run.update!(container_id: "reprovisioned-123")
        end

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect_timeout_fallback_recovery(agent_run)
      end
    end

    context "when a preflight timeout invalidates the container before fallback" do
      before do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
        allow(activity).to receive(:run_runner_preflight!).and_call_original
        allow(activity).to receive(:run_harness_preflight!)

        execute_calls = 0
        allow(container_service).to receive(:execute) do
          execute_calls += 1
          if execute_calls == 1
            AgentRun.where(id: agent_run.id).update_all(container_id: nil)
            raise Containers::Provision::TimeoutError.new(
              "smoke timed out",
              diagnostics: { "elapsed_seconds" => 60, "output_received" => true }
            )
          end

          exec_success
        end
        allow(agent_run).to receive(:provision_execution_environment) do
          agent_run.update!(container_id: "reprovisioned-123")
        end
        allow(Containers::Provision).to receive(:reconnect) do |agent_run:, container_id:|
          raise "unexpected container id #{container_id}" unless [ "abc123", "reprovisioned-123" ].include?(container_id)

          container_service
        end
      end

      # @spec RUNNER-FALLBACK-014
      it "reprovisions before fallback when a watchdog stop is pending but Docker reports running" do
        calls = 0
        allow(container_service).to receive(:execute) do
          calls += 1
          if calls == 1
            raise Containers::Provision::TimeoutError.new("smoke timed out",
              diagnostics: { container_stop_requested: true })
          end
          exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.reload.container_id).to eq("reprovisioned-123")
        expect(agent_run.runners_attempted.first).to include("error_type" => "preflight_timeout",
          "diagnostics" => hash_including("container_stop_requested" => true))
        expect(agent_run).to have_received(:provision_execution_environment).once
      end

      it "records the preflight timeout and recovers only for the fallback runner" do # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including(
            "runner" => "claude_code",
            "success" => false,
            "error_type" => "preflight_timeout",
            "error_message" => a_string_matching(/smoke timed out/)
          ),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(agent_run.runners_attempted).not_to include(
          hash_including("error_message" => a_string_matching(/No container provisioned/))
        )
        expect(agent_run.container_id).to eq("reprovisioned-123")
        expect(container_service).to have_received(:execute).exactly(3).times
      end
    end

    context "when a preflight timeout invalidates the container and the only fallback is ineligible" do
      before do
        disabled_fallback = user.runners.find_or_create_by!(runner_key: "cursor")
        disabled_fallback.update!(enabled_for_agent_runs: false)
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
        allow(activity).to receive(:run_runner_preflight!).and_call_original
        allow(activity).to receive(:run_harness_preflight!)

        allow(container_service).to receive(:execute) do
          AgentRun.where(id: agent_run.id).update_all(container_id: nil)
          raise Containers::Provision::TimeoutError.new(
            "smoke timed out",
            diagnostics: { "elapsed_seconds" => 60, "output_received" => true }
          )
        end
      end

      it "does not reprovision for a fallback the main loop would skip anyway" do # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
        expect(agent_run).not_to receive(:provision_execution_environment)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("failed")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including(
            "runner" => "claude_code",
            "success" => false,
            "error_type" => "preflight_timeout",
            "error_message" => a_string_matching(/smoke timed out/)
          )
        )
        expect(agent_run.runners_attempted).not_to include(
          hash_including("error_message" => a_string_matching(/No container provisioned/))
        )
      end
    end

    context "when a preflight timeout invalidates the container and the only fallback cannot resolve its tier model" do
      before do
        incompatible_model = create(:llm_model, :openai, model_id: "gpt-incompatible-fallback", tier: "mid")
        fallback_runner = user.runners.find_or_create_by!(runner_key: "cursor")
        # Simulate a stale persisted mapping from before compatibility validation
        # rejected this provider/model pairing.
        fallback_runner.update_columns(tier_models: {}, tier_model_ids: { "mid" => incompatible_model.model_id })
        create(:model_selection, agent_run: agent_run,
          llm_model: create(:llm_model, model_id: "claude-fallback-primary", provider: "anthropic", tier: "mid"), tier: "mid")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
        allow(activity).to receive(:run_runner_preflight!).and_call_original
        allow(activity).to receive(:run_harness_preflight!)
        allow(container_service).to receive(:execute) do
          AgentRun.where(id: agent_run.id).update_all(container_id: nil)
          raise Containers::Provision::TimeoutError.new(
            "smoke timed out",
            diagnostics: { "elapsed_seconds" => 60, "output_received" => true }
          )
        end
      end

      it "does not reprovision for a fallback the runner loop skips for tier resolution" do # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
        expect(agent_run).not_to receive(:provision_execution_environment)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "preflight_timeout")
        )
        expect(agent_run.runners_attempted).not_to include(
          hash_including("error_message" => a_string_matching(/No container provisioned/))
        )
      end
    end

    context "when a runner execution failure kills the container before fallback (OOM / exit 137)" do
      before do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
        execute_calls = 0
        allow(container_service).to receive(:execute) do
          execute_calls += 1
          if execute_calls == 1
            # Simulate an OOM kill: Docker reports exit code 137 (SIGKILL) and
            # the container is gone, so container_id is cleared. This surfaces as
            # a RunnerExecutionError whose message does NOT match the docker
            # "not running" pattern, so the dead container is only detectable via
            # the blank container_id.
            AgentRun.where(id: agent_run.id).update_all(container_id: nil)
            Containers::Provision::Result.failure(
              error: "exit 137",
              stdout: "",
              stderr: "> build · MiniMax-M3",
              exit_code: 137
            )
          else
            exec_success
          end
        end
        allow(agent_run).to receive(:provision_execution_environment) { agent_run.update!(container_id: "reprovisioned-123") }
        allow(Containers::Provision).to receive(:reconnect) do |agent_run:, container_id:|
          raise "unexpected container id #{container_id}" unless [ "abc123", "reprovisioned-123" ].include?(container_id)

          container_service
        end
      end

      it "reprovisions the container and continues with the fallback runner instead of failing every runner" do
        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "error"),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(agent_run.runners_attempted).not_to include(
          hash_including("error_message" => a_string_matching(/No container provisioned/))
        )
        expect(agent_run.runner_switches).to eq(1)
        expect(agent_run.container_id).to eq("reprovisioned-123")
        expect(git_ops).to have_received(:clone_and_restore_branch).with(
          branch_name: agent_run.branch_name,
          base_commit_sha: agent_run.base_commit_sha,
          pull_request_number: agent_run.source_pull_request_number
        )
      end
    end

    context "when a timeout leaves a stale container id before fallback" do
      before do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )

        execute_calls = 0
        allow(container_service).to receive(:execute) do
          execute_calls += 1
          if execute_calls == 1
            raise Containers::Provision::TimeoutError.new(
              "execution timed out",
              diagnostics: { "elapsed_seconds" => 901.2, "output_received" => true, "heartbeat_active" => false }
            )
          else
            exec_success
          end
        end

        allow(agent_run).to receive(:provision_execution_environment) { agent_run.update!(container_id: "reprovisioned-123") }

        reconnect_calls = 0
        allow(Containers::Provision).to receive(:reconnect) do |agent_run:, container_id:|
          reconnect_calls += 1
          if reconnect_calls == 2
            raise wrap_error(
              Containers::Provision::ProvisionError.new("Container #{container_id} not found")
            )
          end

          raise "unexpected container id #{container_id}" unless [ "abc123", "reprovisioned-123" ].include?(container_id)

          container_service
        end
      end

      it "reprovisions the container and continues with the fallback runner" do
        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect_timeout_fallback_recovery(agent_run)
      end
    end

    context "when fallback recovery cannot reprovision the container" do
      before do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
        allow(container_service).to receive(:execute) do
          AgentRun.where(id: agent_run.id).update_all(container_id: nil)
          raise Containers::Provision::TimeoutError.new(
            "execution timed out",
            diagnostics: { "elapsed_seconds" => 901.2, "output_received" => true, "heartbeat_active" => false }
          )
        end
        allow(agent_run).to receive(:provision_execution_environment).and_raise(Containers::Provision::ProvisionError, "docker unavailable")
      end

      it "preserves the timeout instead of failing the fallback with no container" do
        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("wall_clock_timeout")
        expect(agent_run.error_message).not_to include("No container provisioned")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "timeout")
        )
      end
    end

    context "when a timeout is followed by a transient reconnect failure during fallback availability checks" do
      before do
        user.runners.find_or_create_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])
        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )

        execute_calls = 0
        allow(container_service).to receive(:execute) do
          execute_calls += 1
          if execute_calls == 1
            raise Containers::Provision::TimeoutError, "execution timed out"
          else
            exec_success
          end
        end

        reconnect_calls = 0
        allow(Containers::Provision).to receive(:reconnect) do
          reconnect_calls += 1
          if reconnect_calls == 2
            raise wrap_error(
              Containers::Provision::ProvisionError.new("Failed to reconnect to container: connection reset")
            )
          end

          container_service
        end
      end

      it "still attempts fallback and succeeds" do
        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true, final_runner: "cursor")
        expect(agent_run.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "timeout"),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(agent_run.runner_switches).to eq(1)
      end
    end

    context "when primary preflight times out at mid and a direct-outbound fallback succeeds with its native mid model" do
      let(:opencode_runner) do
        api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
        create_opencode_runner_entry(
          user: user, api_key: api_key,
          name: "Kimi K2", model: "moonshotai/kimi-k2-0905"
        )
      end

      before do
        llm_model = create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid")
        create(:model_selection, agent_run: agent_run, llm_model: llm_model, tier: "mid")

        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode])

        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ opencode_runner.routing_key ]
        )

        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )

        allow(activity).to receive(:run_runner_preflight!).and_call_original
        allow(activity).to receive(:run_harness_preflight!)
      end

      it "falls back to the direct-outbound runner and records per-attempt resolved ids" do
        call_count = 0
        execute_calls = []
        allow(container_service).to receive(:execute) do |command, **opts|
          call_count += 1
          execute_calls << [ command, opts ]

          # The preflight smoke retries once on timeout, so the first two calls
          # (both preflight attempts for the primary runner) must time out to
          # trip the circuit and trigger the fallback to the opencode runner.
          call_count <= 2 ? raise(Containers::Provision::TimeoutError, "execution timed out") : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true)
        expect(result[:final_runner]).to eq(opencode_runner.routing_key)
        expect_opencode_runtime_execute_calls(execute_calls)
        expect_resolved_model_attempts(agent_run, opencode_runner)
        expect(agent_run.runner_switches).to eq(1)
      end
    end

    context "when a direct-outbound fallback runner has no tier_models entry for the requested tier" do
      let(:opencode_runner) do
        api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
        create_opencode_runner_entry(
          user: user, api_key: api_key,
          name: "Kimi K2", model: "moonshotai/kimi-k2-0905"
        ).tap { |runner| runner.update!(tier_models: {}) }
      end

      before do
        llm_model = create(:llm_model, model_id: "claude-sonnet-4-6", provider: "anthropic", tier: "mid")
        create(:model_selection, agent_run: agent_run, llm_model: llm_model, tier: "mid")

        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode])

        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ opencode_runner.routing_key ]
        )

        allow(git_ops).to receive_messages(
          head_sha: "pre_agent_sha_abc123",
          commit_uncommitted_changes: false,
          has_changes_since?: false
        )
      end

      it "keeps the fallback in the order and runs it with its own model instead of filtering it out" do
        rate_limit_failure = Containers::Provision::Result.failure(
          error: "rate limit", stdout: "", stderr: "rate limit exceeded", exit_code: 1
        )
        call_count = 0
        allow(container_service).to receive(:execute) do |_command, **_opts|
          call_count += 1
          call_count == 1 ? rate_limit_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result).to include(success: true)
        expect(result[:final_runner]).to eq(opencode_runner.routing_key)
        expect(agent_run.runners_attempted.map { |attempt| attempt["runner"] })
          .to eq([ "claude_code", opencode_runner.routing_key ])
      end

      it "emits the tier-filter log only for runners that are genuinely dropped" do
        logger = instance_double(ActiveSupport::Logger, info: nil, warn: nil, error: nil, debug: nil)
        allow(activity).to receive(:logger).and_return(logger)

        # gemini has no mid tier_models and no google catalog default, so the tier
        # filter drops it (and logs it); claude and opencode (direct-outbound) stay.
        extra = create(:runner, user: user, runner_key: "gemini",
          tier_models: { "low" => { "model_id" => "g", "provider_id" => 1 } })
        user.settings.update!(fallback_runners: [ extra.routing_key, opencode_runner.routing_key ])
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude gemini opencode])

        allow(container_service).to receive(:execute).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)

        expect(logger).to have_received(:warn).with(hash_including(
          message: "agent_execution.runner_filtered_by_tier",
          agent_run_id: agent_run.id,
          runner: "gemini",
          tier: "mid"
        ))
        expect(logger).not_to have_received(:warn).with(hash_including(
          message: "agent_execution.runner_filtered_by_tier",
          runner: "opencode"
        ))
      end
    end

    context "when no configured runner supports the requested tier" do
      before do
        llm_model = create(:llm_model, model_id: "claude-opus-4-1", provider: "anthropic", tier: "high")
        create(:model_selection, agent_run: agent_run, llm_model: llm_model, tier: "high")

        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor])
        # Direct-outbound runners bypass the tier filter, so this fast-fail path
        # can only trigger for managed runners (claude/cursor) with no tier default.
        allow(Runners::DefaultTierModelIds).to receive(:call).and_return({})
      end

      it "fast-fails before any attempt executes, flagging drift when the tier filter emptied the order" do # @spec RUNNER-FALLBACK-011
        # Reuse the default managed runner (claude) for the primary and add a
        # fresh cursor fallback — neither is direct-outbound, and both are
        # restricted to a low-only tier_models entry so the tier filter drops them.
        low_only = { "low" => { "model_id" => "claude-sonnet-4", "provider_id" => 1 } }
        primary_runner = user.runners.find_by!(runner_key: "claude")
        primary_runner.update!(tier_models: low_only)
        fallback_runner = create(:runner, user: user, runner_key: "cursor", tier_models: low_only)
        agent_run.update!(runner: primary_runner)
        user.settings.update!(fallback_enabled: true, fallback_runners: [ fallback_runner.routing_key ])

        expect(container_service).not_to receive(:execute)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.type).to eq("TierCapabilityDrifted")
          expect(error.non_retryable).to be(true)
        }

        agent_run.reload
        expect(agent_run.status).to eq("failed")
        expect(agent_run.error_message).to eq(
          "No runner supports tier high (tier capability changed after the run was queued)"
        )
        expect(agent_run.runners_attempted).to eq([])
      end

      it "fast-fails with the plain NoTierCapableRunner error when the order was empty before the tier filter" do # @spec RUNNER-FALLBACK-011
        # The enqueue-time check in CreateAgentRunActivity rejects runs whose
        # dispatch order can never satisfy the tier, so an empty order that was
        # NOT emptied by the tier filter means no runnable runner exists at all.
        agent_run.update!(agent_type: "api")
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude])

        expect(container_service).not_to receive(:execute)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.type).to eq("NoTierCapableRunner")
          expect(error.message).to eq("No runner supports tier high")
        }

        agent_run.reload
        expect(agent_run.error_message).to eq("No runner supports tier high")
      end

      # @spec RUNNER-FALLBACK-012
      it "parks an auto-picked issue after the configured consecutive dispatch failure limit" do
        project.update!(max_issue_runner_failures: 2)
        agent_run.update!(auto_pick: true)
        create(:agent_run, :failed, project: project, issue: issue, goal: agent_run.goal,
          error_message: "No runner supports tier high")

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /No runner supports tier high/)

        issue.reload
        expect(issue).to be_runner_retry_abandoned
        expect(issue.runner_retry_abandon_reason).to eq(
          "No runner supports tier high — fix runner tier configuration or project model preferences."
        )
      end

      it "filters a free-policy runner before execution when no free model resolves for the requested tier" do
        fallback_runner = create_low_only_openrouter_free_runner(user: user)
        user.settings.update!(fallback_enabled: true, fallback_runners: [ fallback_runner.routing_key ])
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode])

        expect(container_service).not_to receive(:execute)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /No runner supports tier high/)

        agent_run.reload
        expect(agent_run.runners_attempted).to eq([])
      end
    end

    context "when no container is provisioned" do
      # @spec RUNNER-FALLBACK-025
      it "records a never-provisioned container as a pre-start failure" do
        other_issue = create(:issue, project: project)
        run_no_container = create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project, issue: other_issue, container_id: nil)
        expect_all_runners_exhausted(activity: activity, agent_run: run_no_container,
          error_type: "PreStartInfrastructureFailed")
        expect(run_no_container.reload.runners_attempted.last).to include("error_type" => "infrastructure")
      end

      # @spec RUNNER-FALLBACK-025
      it "retains prior attempts when the pre-start container reference is missing" do
        other_issue = create(:issue, project: project)
        prior_attempt = { "runner" => "claude_code", "success" => false, "error_type" => "error",
                          "error_message" => "prior runner failure (real root cause)" }
        run_no_container = create(
          :agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123",
          project: project,
          issue: other_issue,
          container_id: nil,
          runners_attempted: [ prior_attempt ]
        )
        expect_all_runners_exhausted(activity: activity, agent_run: run_no_container,
          error_type: "PreStartInfrastructureFailed")
        expect(run_no_container.reload.runners_attempted.last).to include("error_type" => "infrastructure")

        expect(run_no_container.runners_attempted.first)
          .to include("error_message" => "prior runner failure (real root cause)")
      end
    end

    it "raises an error when no prompt is available" do
      agent_run_no_prompt = create(:agent_run, :with_custom_prompt, project: project, container_id: "abc123")
      allow(agent_run_no_prompt).to receive(:effective_prompt).and_return(nil)
      allow(AgentRun).to receive(:find).with(agent_run_no_prompt.id).and_return(agent_run_no_prompt)

      expect {
        activity.execute(agent_run_id: agent_run_no_prompt.id)
      }.to raise_error(Temporalio::Error::ApplicationError, /No prompt available/)
    end

    it "raises UntrustedIssue when prompt building rejects an untrusted issue" do
      allow(agent_run).to receive(:effective_prompt)
        .and_raise(Prompts::BuildForIssue::UntrustedIssueError, "Issue #1 creator 'attacker' is not trusted")

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.message).to include("Issue #1 creator 'attacker' is not trusted")
        expect(error.type).to eq("UntrustedIssue")
      }
    end

    it "raises CodeScanningAlertResolved when the alert resolved before the run executed" do
      # @spec GITHUB-SYNC-015
      allow(agent_run).to receive(:effective_prompt)
        .and_raise(PromptAssembly::BuildIssuePrompt::AlertResolvedError, "Code scanning alert #1667 is no longer open (state: fixed)")

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.message).to include("Code scanning alert #1667 is no longer open")
        expect(error.type).to eq("CodeScanningAlertResolved")
      }
    end

    it "raises CodeScanningEvidenceUnavailable when finding evidence cannot be refreshed" do
      # @spec GITHUB-SYNC-019
      allow(agent_run).to receive(:effective_prompt)
        .and_raise(PromptAssembly::BuildIssuePrompt::AlertEvidenceError, "Code scanning alert evidence refresh failed")

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("CodeScanningEvidenceUnavailable")
      }
    end

    it "raises ActiveRecord::RecordNotFound for invalid agent_run_id" do
      allow(AgentRun).to receive(:find).and_call_original

      expect {
        activity.execute(agent_run_id: -1)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "raises for unsupported agent types" do
      unsupported_issue = create(:issue, project: project)
      unsupported_run = create(:agent_run, project: project, issue: unsupported_issue,
        agent_type: "api", container_id: "abc123")
      allow(AgentRun).to receive(:find).with(unsupported_run.id).and_return(unsupported_run)
      allow(Containers::Provision).to receive(:reconnect)
        .with(hash_including(agent_run: unsupported_run, container_id: "abc123"))
        .and_return(container_service)
      allow(Containers::GitOperations).to receive(:new)
        .with(container_service: container_service, agent_run: unsupported_run)
        .and_return(git_ops)
      allow(git_ops).to receive(:head_sha).and_return("sha123")

      expect {
        activity.execute(agent_run_id: unsupported_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
    end

    context "when goal is create_issue" do
      let(:agent_run) do
        create(:agent_run, :create_issue_goal, :with_git_context, base_commit_sha: "pre_agent_sha_abc123",
          project: project, container_id: "abc123")
      end

      before do
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
      end

      it "uses issue goal timeouts and includes curl timeouts in its prompt" do
        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: described_class::DEFAULT_ISSUE_GOAL_TIMEOUT,
            idle_timeout: described_class::DEFAULT_ISSUE_GOAL_IDLE_TIMEOUT
          )
        ) do |command, **_options|
          expect(command.last).to include("--connect-timeout 10", "--max-time 30")
          exec_success
        end

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    context "when goal is analyze_issue" do
      let(:agent_run) do
        create(:agent_run, :analyze_issue_goal, project: project, issue: issue, container_id: "abc123")
      end

      before do
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive(:head_sha).and_return("sha123")
      end

      it "uses the shorter issue goal timeout" do
        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(timeout: described_class::DEFAULT_ISSUE_GOAL_TIMEOUT)
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    context "when goal is create_pr" do
      it "uses runner-specific idle timeout (claude_code) on first attempt" do
        project.update!(max_execution_seconds: 86_400)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["claude"],
            idle_timeout: described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["claude_code"]
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      # @spec TEST-SUITE-029
      it "caps startup timeout by the remaining execution budget" do
        freeze_time do
          agent_run.update!(status: "running", started_at: 4.minutes.ago)
          project.update!(max_execution_seconds: 270)
          allow(container_service).to receive(:execute).and_return(exec_success)
          allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

          expect(container_service).to receive(:execute).with(
            anything,
            hash_including(
              timeout: 30,
              startup_timeout: 30
            )
          ).and_return(exec_success)

          activity.execute(agent_run_id: agent_run.id)
        end
      end

      it "does not apply idle timeout to runners without heartbeat support" do
        agent_run.update!(agent_type: "gemini")
        project.update!(max_execution_seconds: 86_400)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::DEFAULT_AGENT_STARTUP_TIMEOUT,
            idle_timeout: nil,
            heartbeat_path: nil
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "applies runner-specific idle timeout to kilocode via upstream harness" do
        agent_run.update!(agent_type: "kilocode")
        project.update!(max_execution_seconds: 86_400)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["kilocode"],
            idle_timeout: described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["kilocode"],
            heartbeat_path: "/tmp/paid-heartbeat-test/.paid-heartbeat"
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      # @spec RUNNER-FALLBACK-021
      it "applies the coarse heartbeat allowance to opencode" do
        agent_run.update!(agent_type: "opencode")
        project.update!(max_execution_seconds: 86_400)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["opencode"],
            idle_timeout: described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["opencode"] * Containers::HeartbeatSetup::COARSE_HEARTBEAT_IDLE_TIMEOUT_MULTIPLIER,
            heartbeat_path: "/tmp/paid-heartbeat-test/.paid-heartbeat"
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "applies extended idle timeout to codex using per-runner constant with coarse heartbeat multiplier" do
        agent_run.update!(agent_type: "codex")
        project.update!(max_execution_seconds: 86_400)
        allow(activity).to receive(:run_harness_preflight!)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expected_idle = described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["codex"] * Containers::HeartbeatSetup::COARSE_HEARTBEAT_IDLE_TIMEOUT_MULTIPLIER

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["codex"],
            idle_timeout: expected_idle,
            heartbeat_path: "/tmp/paid-heartbeat-test/.paid-heartbeat"
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "uses explicit user idle timeout when customized to a non-nil value" do
        agent_run.update!(agent_type: "codex")
        project.update!(max_execution_seconds: 86_400)
        user.settings.update!(create_pr_idle_timeout_seconds: 420)
        allow(activity).to receive(:run_harness_preflight!)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expected_idle = 420 * Containers::HeartbeatSetup::COARSE_HEARTBEAT_IDLE_TIMEOUT_MULTIPLIER

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["codex"],
            idle_timeout: expected_idle
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "honours explicit user idle timeout on subsequent attempts without applying the retry multiplier" do
        agent_run.update!(agent_type: "codex")
        project.update!(max_execution_seconds: 86_400)
        user.settings.update!(create_pr_idle_timeout_seconds: 420)
        agent_run.record_runner_attempt("codex", success: false, error_type: "error")
        allow(activity).to receive(:run_harness_preflight!)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        # Explicit user value (420) must be used verbatim — the retry multiplier
        # only escalates the per-runner tuned default, not explicit user
        # customizations.
        expected_idle = 420 * Containers::HeartbeatSetup::COARSE_HEARTBEAT_IDLE_TIMEOUT_MULTIPLIER

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["codex"],
            idle_timeout: expected_idle
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "applies the retry idle timeout multiplier when a prior attempt produced output" do
        project.update!(max_execution_seconds: 86_400)
        agent_run.record_runner_attempt("claude_code", success: false, error_type: "error", output_chars: 4200)
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expected_idle = (described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["claude_code"] *
          described_class::RETRY_IDLE_TIMEOUT_MULTIPLIER).ceil

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["claude"],
            idle_timeout: expected_idle
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "does not apply the retry idle timeout multiplier when a prior attempt produced no output" do
        project.update!(max_execution_seconds: 86_400)
        agent_run.record_runner_attempt("claude_code", success: false, error_type: "error")
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["claude"],
            idle_timeout: described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["claude_code"]
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "falls back to the container heartbeat path for volume-backed workspaces" do
        agent_run.update!(worktree_path: nil)
        project.update!(max_execution_seconds: 86_400)
        allow(container_service).to receive_messages(execute: exec_success, heartbeat_host_path: nil)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        expect(container_service).to receive(:execute).with(
          anything,
          hash_including(
            timeout: AGENT_TIMEOUT_DEFAULT,
            startup_timeout: described_class::CREATE_PR_RUNNER_STARTUP_TIMEOUTS["claude"],
            idle_timeout: described_class::CREATE_PR_RUNNER_IDLE_TIMEOUTS["claude_code"],
            heartbeat_path: Containers::HeartbeatSetup::CONTAINER_HEARTBEAT_PATH
          )
        ).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    context "with fallback enabled" do
      let(:rate_limit_failure) do
        Containers::Provision::Result.failure(
          error: "rate limit", stdout: "", stderr: "rate limit exceeded", exit_code: 1
        )
      end

      # @spec TEST-SUITE-051
      before_all do
        TenantContext.with_system_access do
          fixture_user = User.find(user.id)
          fixture_user.runners.find_or_create_by!(runner_key: "cursor")
          fixture_user.runners.find_or_create_by!(runner_key: "copilot")
          fixture_user.settings.update!(fallback_enabled: true, fallback_runners: %w[claude cursor copilot])
        end
      end

      before do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor copilot])
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
      end

      it "skips a failed Claude login before executing the fallback on the same container" do # @spec RUNNER-FALLBACK-026
        primary = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run.update!(runner: primary, agent_type: "claude_code")
        RunnerAuthMaterialization.create!(account: project.account, project: project, agent_run: agent_run,
          runner_key: "claude", auth_source: "none", container_id: agent_run.container_id, materialized_at: Time.current)
        allow(container_service).to receive(:execute).and_return(exec_success)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:final_runner]).to eq("cursor")
        expect(agent_run.reload.runners_attempted.first).to include(
          "runner" => "claude", "success" => false, "error_message" => /renewal/
        )
        expect(container_service).to have_received(:execute).once
      end

      it "allows Claude on a replacement container after a failed renewal" do # @spec RUNNER-FALLBACK-026
        primary = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run.update!(runner: primary, agent_type: "claude_code")
        RunnerAuthMaterialization.create!(account: project.account, project: project, agent_run: agent_run,
          runner_key: "claude", auth_source: "none", container_id: "previous-container", materialized_at: Time.current)
        allow(container_service).to receive(:execute).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.runners_attempted.first).to include("runner" => "claude", "success" => true)
      end

      it "allows a distinct Claude API-key runner after a subscription renewal failure" do # @spec RUNNER-FALLBACK-026
        primary = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        key = create(:provider_api_key, user: user, api_service_type: "anthropic")
        fallback = create(:runner, :api_key, runner_key: "claude", user: user, provider_api_key: key)
        user.settings.update!(fallback_runners: [ fallback.routing_key ])
        agent_run.update!(runner: primary, agent_type: "claude_code")
        RunnerAuthMaterialization.create!(account: project.account, project: project, agent_run: agent_run,
          runner_key: "claude", auth_source: "none", container_id: agent_run.container_id, materialized_at: Time.current)
        allow(container_service).to receive(:execute).and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.runners_attempted.last).to include("runner" => fallback.routing_key, "success" => true)
        expect(container_service).to have_received(:execute).once
      end

      it "keeps the API-key attempt isolated from the configured subscription fallback" do # @spec RUNNER-FALLBACK-026
        key = create(:provider_api_key, user: user, api_service_type: "anthropic")
        primary = create(:runner, :api_key, runner_key: "claude", user: user, provider_api_key: key)
        subscription = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run.update!(runner: primary, agent_type: "claude_code")
        user.settings.update!(fallback_runners: [ subscription.routing_key ])
        commands = []
        allow(container_service).to receive(:execute) do |command, **_options|
          commands << command
          exec_success
        end

        activity.execute(agent_run_id: agent_run.id)

        expect(commands.first[2]).to include("-u CLAUDE_CODE_OAUTH_TOKEN")
        expect(commands.first[2]).to include('ANTHROPIC_API_KEY="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN"')
      end

      it "executes the configured subscription fallback after a failed API-key attempt" do # @spec RUNNER-FALLBACK-026
        key = create(:provider_api_key, user: user, api_service_type: "anthropic")
        primary = create(:runner, :api_key, runner_key: "claude", user: user, provider_api_key: key)
        subscription = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run.update!(runner: primary, agent_type: "claude_code")
        user.settings.update!(fallback_runners: [ subscription.routing_key ])
        commands = []
        allow(container_service).to receive(:execute) do |command, **_options|
          commands << command
          commands.size == 1 ? exec_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(commands.last[2]).to include("PAID_CLAUDE_SUBSCRIPTION_AUTH")
        expect(agent_run.reload.runners_attempted.last).to include("runner" => "claude", "success" => true)
      end

      it "falls back on rate limit and records the runner switch" do
        call_count = 0
        allow(container_service).to receive(:execute) do |_command, **_options|
          call_count += 1
          call_count == 1 ? rate_limit_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("cursor")
        expect(agent_run.reload.runner_switches).to eq(1)
      end

      # @spec MODEL-POLICY-024
      it "preserves an unsnapshotted bound runner ZDR requirement across runtime fallback" do
        primary = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        primary.update!(zero_data_retention: true)
        agent_run.update!(runner: primary)
        user.settings.update!(fallback_runners: [ user.runners.find_by!(runner_key: "cursor").routing_key ])
        allow(container_service).to receive(:execute).and_return(rate_limit_failure)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(AgentHarness::ConfigurationError, /cannot enforce the required zero data retention policy/)

        expect(container_service).to have_received(:execute).once
        expect(agent_run.reload.external_metadata["zdr_required"]).to be(true)
      end

      it "falls back to the next runner on docker exec failures" do
        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          if call_count == 1
            raise Containers::Provision::ExecutionError, "Connection reset by peer"
          end

          exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("cursor")
        expect(agent_run.reload.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "error",
            "error_message" => include("Docker exec error")),
          hash_including("runner" => "cursor", "success" => true)
        )
      end

      it "annotates the runner error with the container OOM kill and memory limit" do
        oom_failure = Containers::Provision::Result.failure(
          error: "exit 137", stdout: "", stderr: "Killed",
          exit_code: 137, oom_killed: true, memory_limit_bytes: 4 * 1024 * 1024 * 1024
        )
        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          call_count == 1 ? oom_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(agent_run.reload.runners_attempted).to include(
          hash_including(
            "runner" => "claude_code", "success" => false,
            "error_message" => include("container OOM-killed; memory limit 4.0 GB")
          )
        )
      end

      # @spec CONTAINER-RUNTIME-077
      it "retains container launch sizes in the failed runner attempt" do
        failure = Containers::Provision::Result.failure(
          error: "exit 255", stdout: "", stderr: "argument list too long", exit_code: 255,
          diagnostics: { argv_count: 6, max_argument_bytes: 150_440, exec_env_bytes: 2_000 })
        allow(container_service).to receive(:execute).and_return(failure, exec_success)

        expect(activity.execute(agent_run_id: agent_run.id)[:success]).to be true
        expect(agent_run.reload.runners_attempted).to include(
          hash_including("success" => false, "diagnostics" => hash_including(
            "max_argument_bytes" => 150_440, "exec_env_bytes" => 2_000)))
      end

      it "annotates bare SIGKILL without implying the container memory limit fired" do
        sigkill_failure = Containers::Provision::Result.failure(
          error: "exit 137", stdout: "", stderr: "Killed",
          exit_code: 137, oom_killed: false,
          memory_limit_bytes: 4 * 1024 * 1024 * 1024,
          container_running: false
        )
        allow(container_service).to receive(:execute).and_return(sigkill_failure, exec_success)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(agent_run.reload.runners_attempted).to include(
          hash_including(
            "runner" => "claude_code", "success" => false,
            "error_message" => include(
              "process killed by SIGKILL; container OOM not reported; configured memory limit 4.0 GB, container_running=false"
            )
          )
        )
      end

      it "does not trip the circuit breaker when the container dies mid-execution" do
        # "Container is not running" Docker errors from exec must be classified as
        # RunnerInfraExecutionError so the per-runner circuit breaker is NOT tripped.
        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          if call_count == 1
            raise Containers::Provision::ExecutionError,
              'Failed to restore prepared runtime state: {"message":"Container abc123 is not running"}'
          end

          exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("cursor")

        # The infra failure should NOT open the circuit breaker for claude
        runner_state = user.runner_states.find_by(runner_name: "claude")
        expect(runner_state&.circuit_state).not_to eq("open")

        expect(agent_run.reload.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "error",
            "error_message" => include("Container died during execution")),
          hash_including("runner" => "cursor", "success" => true)
        )
      end

      # @spec RUNNER-FALLBACK-025
      it "does not trip the circuit breaker when the container is dead before execution starts" do
        allow(container_service).to receive_messages(container_running?: false, container: nil, execute: exec_success)

        expect_all_runners_exhausted(activity: activity, agent_run: agent_run, error_type: "PreStartInfrastructureFailed")
        expect(agent_run.reload.runners_attempted.size).to eq(1)
        expect(container_service).not_to have_received(:execute)

        # The infra failure should NOT open the circuit breaker for claude
        runner_state = user.runner_states.find_by(runner_name: "claude")
        expect(runner_state&.circuit_state).not_to eq("open")
      end

      # Regression for run 7417 (#3974): a chat-only fallback runner
      # (agent runs disabled, chat + fallback enabled) must not be attempted
      # for an agent run even when saved in the fallback order.
      # @spec RUNNER-USAGE-002
      it "does not attempt runners disabled for agent runs as fallback" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode cursor])
        api_key = create(:provider_api_key, user: user, api_service_type: "openrouter")
        chat_only = create(:runner, :api_key, user: user, runner_key: "opencode", name: "OpenRouter Free Chat",
          provider_api_key: api_key, enabled_for_agent_runs: false, enabled_for_chat: true,
          enabled_for_fallback: true,
          config: { "opencode" => { "api_provider" => "openrouter", "model" => "moonshotai/kimi-k2-0905" } })
        cursor = user.runners.find_by!(runner_key: "cursor")
        user.settings.update!(fallback_enabled: true, fallback_runners: [ chat_only.routing_key, cursor.routing_key ])

        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          call_count == 1 ? rate_limit_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("cursor")
        expect(agent_run.reload.runners_attempted.map { |attempt| attempt["runner"] }).not_to include(chat_only.routing_key)
      end

      # @spec RUNNER-USAGE-003
      it "does not insert rate-limit fallbacks disabled for agent runs" do
        api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")
        chat_only = user.runners.create!(runner_key: "claude", auth_type: "api_key", provider_api_key: api_key,
          fallback_role: "rate_limit_fallback", enabled_for_agent_runs: false, enabled_for_chat: true,
          enabled_for_fallback: true)
        user.settings.update!(fallback_enabled: true, fallback_runners: [])

        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          call_count == 1 ? rate_limit_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("copilot")
        expect(agent_run.reload.runners_attempted.map { |attempt| attempt["runner"] }).not_to include(chat_only.routing_key)
      end

      # @spec RUNNER-USAGE-004
      it "skips runners disabled for agent runs after queuing" do
        pinned = user.runners.find_by!(runner_key: "cursor")
        agent_run.update!(runner: pinned)
        user.settings.update!(
          fallback_enabled: true,
          fallback_runners: [ user.runners.find_by!(runner_key: "copilot").routing_key ]
        )
        pinned.update!(enabled_for_agent_runs: false)

        allow(container_service).to receive(:execute).and_return(exec_success)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
        expect(result[:final_runner]).to eq("copilot")
        # Subscription entries are recorded under their runner key
        # (see #runner_attempt_label).
        expect(agent_run.reload.runners_attempted).to include(
          hash_including("runner" => "cursor", "success" => false, "error_type" => "unavailable")
        )
      end

      # Regression test for the hook-staleness-on-fallback bug
      # (#1163 comment thread): the commit-msg hook is seeded at clone time
      # with the initial runner's trailer. If the agent's first runner
      # hits a rate limit and falls back, intermediate commits made by the
      # fallback runner's agent must carry the *fallback* runner's
      # trailer — not the initial one. Refreshing the trailer file on each
      # runner attempt is how that guarantee is kept.
      it "refreshes the co-author trailer file for each runner attempt so fallback commits get the new trailer" do
        claude = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        cursor = user.runners.find_by!(runner_key: "cursor")
        claude.update!(agent_co_author_trailer: "Co-Authored-By: Claude <noreply@anthropic.com>")
        cursor.update!(agent_co_author_trailer: "Co-Authored-By: Cursor <ai@cursor.com>")

        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          if call_count == 1
            rate_limit_failure
          else
            exec_success
          end
        end

        activity.execute(agent_run_id: agent_run.id)

        # Two runner attempts → two trailer refreshes, in order.
        expect(git_ops).to have_received(:write_co_author_trailer).with(claude).ordered
        expect(git_ops).to have_received(:write_co_author_trailer).with(cursor).ordered
      end

      it "does not refresh the co-author trailer file when the run has no git repo" do
        create_issue_run = create(:agent_run, :create_issue_goal, :with_git_context, base_commit_sha: "pre_agent_sha_abc123",
          project: project, issue: issue, container_id: "abc123")
        allow(AgentRun).to receive(:find).with(create_issue_run.id).and_return(create_issue_run)
        allow(Containers::Provision).to receive(:reconnect)
          .with(hash_including(agent_run: create_issue_run, container_id: "abc123"))
          .and_return(container_service)
        allow(Containers::GitOperations).to receive(:new)
          .with(container_service: container_service, agent_run: create_issue_run)
          .and_return(git_ops)

        allow(container_service).to receive(:execute).and_return(exec_success)

        activity.execute(agent_run_id: create_issue_run.id)

        expect(git_ops).not_to have_received(:write_co_author_trailer)
      end

      it "continues to the next runner when the first runner times out" do
        allow(container_service).to receive(:execute)
          .and_raise(Containers::Provision::TimeoutError, "took too long")

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload

        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("wall_clock_timeout")
        expect(agent_run.runners_attempted.map { |attempt| attempt["runner"] }).to eq(
          %w[claude_code cursor copilot]
        )
        expect(agent_run.final_runner).to be_nil
      end

      # @spec RUNNER-FALLBACK-003
      it "preserves OpenCode activity without treating split tool output as a quota error" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[opencode])
        agent_run.update!(agent_type: "opencode", runner: create_opencode_provider_for(user))
        user.settings.update!(fallback_enabled: false)
        event = { type: "tool_use", part: { state: { output: "HTTP 429 Too Many Requests" } } }.to_json
        split = event.index("HTTP")
        allow(container_service).to receive(:execute) do
          agent_run.log!("stdout", event[...split])
          agent_run.log!("stdout", event[split..])
          raise Containers::Provision::IdleTimeoutError, "No output received"
        end

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
        expect(agent_run.reload.runners_attempted.first).to include("error_type" => "timeout", "output_chars" => event.length)
      end

      it "reclassifies timeout output that contains quota errors as rate limited" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          agent_run.log!("stderr", "Error: Free tier limit reached. Please upgrade to a paid plan to continue using the service.")
          3.times { |index| agent_run.log!("stdout", "still waiting on runner chunk #{index}") }
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      # @spec TEST-SUITE-053
      it "reclassifies timeout output as rate limited when quota message is within the log scan window" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          insert_bounded_timeout_logs(agent_run, stdout_count: 100)
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      def insert_bounded_timeout_logs(agent_run, stdout_count: 201)
        now = Time.current
        rows = [ {
          agent_run_id: agent_run.id,
          log_type: "stderr",
          content: "Free tier limit reached. Please upgrade for higher usage.",
          created_at: now
        } ]
        rows.concat(Array.new(stdout_count) do |index|
          {
            agent_run_id: agent_run.id,
            log_type: "stdout",
            content: "runner still warming up: #{index}",
            created_at: now
          }
        end)
        AgentRunLog.insert_all!(rows)
      end

      # @spec TEST-SUITE-053
      it "does not reclassify timeout when quota message falls outside the bounded log scan window" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          insert_bounded_timeout_logs(agent_run)
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("timeout")
      end

      it "reclassifies timeout output as rate limited when the quota signal spans chunk boundaries" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          agent_run.log!("stderr", "Free tier")
          agent_run.log!("stderr", " limit reached while processing request")
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      it "reclassifies timeout output as rate limited when HTTP 429 appears in output" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          agent_run.log!("stderr", "Error: HTTP 429 Too Many Requests")
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      it "reclassifies timeout output as rate limited when 'too many requests' appears with 429 context" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          agent_run.log!("stderr", "Error 429: Too many requests. Please retry after 60 seconds.")
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      it "does not reclassify timeouts when recent output only mentions rate limits conversationally" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          agent_run.log!("stdout", "Document how to handle a service overloaded response and a server at capacity banner in the retry guide.")
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("idle_timeout")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("timeout")
      end

      it "does not reclassify timeouts when 'too many requests' appears without 429 context" do
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          agent_run.log!("stdout", "You have sent too many requests in a given amount of time.")
          raise Containers::Provision::IdleTimeoutError, "No output received for 300 seconds"
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("idle_timeout")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("timeout")
      end

      it "classifies OutputAbortError from quota patterns as rate_limited instead of timeout" do
        allow(container_service).to receive(:execute).and_raise(
          Containers::Provision::OutputAbortError.new(
            "Process aborted: fatal output pattern detected",
            matched_output: "Error: Free tier limit reached. Please upgrade to a paid plan."
          )
        )

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      # @spec RUNNER-FALLBACK-003
      it "classifies a streaming-event abort as an execution error, not rate_limited" do
        # A streaming {"type":"error"} JSONL event is a generic execution failure
        # (e.g. Codex 400 invalid_request_error), not a rate limit. See run 24528.
        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          (call_count += 1) == 1 ? raise(Containers::Provision::OutputAbortError.new(
            "streaming error", matched_output: "streaming_event:error", source: :streaming_event,
            detail: "The 'gpt-5.6' model is not supported with a ChatGPT account.")) : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result.values_at(:success, :final_runner)).to eq([ true, "cursor" ])
        # The payload propagates into the message so deterministic_runner_config_error? can inspect it.
        expect(agent_run.reload.runners_attempted).to contain_exactly(
          hash_including("runner" => "claude_code", "success" => false, "error_type" => "error",
            "error_message" => include("gpt-5.6").and(include("streaming event"))),
          hash_including("runner" => "cursor", "success" => true)
        )
        expect(user.runner_states.find_by(runner_name: "claude")&.rate_limited_until).to be_nil
      end

      # @spec RUNNER-FALLBACK-003
      it "classifies a streaming-event abort carrying a rate-limit payload as rate_limited" do
        # A real upstream 429/quota can arrive as a JSONL {"type":"error"} event.
        # The streaming payload must be inspected so genuine rate limits still
        # get backoff (otherwise the loop hammers the rate-limited API).
        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          if call_count == 1
            raise Containers::Provision::OutputAbortError.new(
              "Process aborted: streaming error event detected",
              matched_output: "streaming_event:error", source: :streaming_event,
              detail: "Error: Free model usage limit reached. Please try again later."
            )
          else
            exec_success
          end
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be(true)
        expect(result[:final_runner]).to eq("cursor")
        expect(agent_run.reload.runners_attempted.first).to include(
          "runner" => "claude_code", "success" => false, "error_type" => "rate_limited"
        )
      end

      # @spec RUNNER-FALLBACK-013
      it "detects a real quota error returned with exit code 0 and marks the runner rate-limited" do
        provider_response_token = "provider-response-secret"
        quota_success = Containers::Provision::Result.success(
          stdout: "Error: Your billing limit has been reached. Please add credits. token=#{provider_response_token}",
          stderr: "", exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(quota_success)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_message"]).to include("credit/quota exhausted")
        expect(agent_run.runners_attempted.first["error_message"]).not_to include(provider_response_token)
        runner_state = user.runner_states.find_by(runner_name: "claude")
        expect(runner_state&.rate_limited_until).to be_within(2.minutes).of(
          described_class::INSUFFICIENT_CREDITS_BACKOFF.from_now
        )
      end

      it "does not misclassify substantial agent output as a quota error when pattern appears in test descriptions" do
        long_stdout = (1..40).map { |i| "includes test case number #{i} for the billing and rate limit patterns" }.join("\n")
        long_output_success = Containers::Provision::Result.success(
          stdout: long_stdout, stderr: "", exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(long_output_success)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
      end

      it "detects a short standalone rate limit error returned with exit code 0" do
        rate_limit_success = Containers::Provision::Result.success(
          stdout: "Free model usage limit reached. Please try again later.", stderr: "", exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(rate_limit_success)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      it "detects a weekly limit error returned with exit code 0" do
        rate_limit_success = Containers::Provision::Result.success(
          stdout: "Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-05-18 11:22:32", stderr: "", exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(rate_limit_success)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      it "detects a short rate limit line wrapped in otherwise successful output" do
        rate_limit_success = Containers::Provision::Result.success(
          stdout: "OK.\nWeekly/Monthly Limit Exhausted. Your limit will reset at 2026-05-18 11:22:32",
          stderr: "",
          exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(rate_limit_success)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("rate_limited")
      end

      it "detects ProviderModelNotFoundError returned with exit code 0" do
        model_not_found_stderr = <<~ERR
          Error: Model not found: glm-5.1/.
          ProviderModelNotFoundError
           data: {
            providerID: "glm-5.1",
            modelID: "",
            suggestions: [],
          }
        ERR
        model_not_found_success = Containers::Provision::Result.success(
          stdout: "", stderr: model_not_found_stderr, exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(model_not_found_success)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("failed")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("error")
        expect(agent_run.runners_attempted.first["error_message"]).to include("model not found error")
      end

      it "detects ProviderModelNotFoundError even when stderr includes a long stack trace" do
        stack_trace = Array.new(60) { |i| "    at resolveModel (file:///app/.opencode/vendor/index.js:#{200 + i}:17)" }.join("\n")
        model_not_found_stderr = <<~ERR
          Error: Model not found: glm-5.1/.
          ProviderModelNotFoundError
          #{stack_trace}
        ERR
        model_not_found_success = Containers::Provision::Result.success(
          stdout: "", stderr: model_not_found_stderr, exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(model_not_found_success)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("failed")
        expect(agent_run.runners_attempted.first["error_type"]).to eq("error")
        expect(agent_run.runners_attempted.first["error_message"]).to include("model not found error")
      end

      it "does not misclassify substantial agent output as model not found when ProviderModelNotFoundError appears in structured output" do
        long_stdout = (1..40).map { |i| "line #{i}: processing test for ProviderModelNotFoundError handling" }.join("\n")
        long_output_success = Containers::Provision::Result.success(
          stdout: long_stdout, stderr: "", exit_code: 0
        )
        allow(container_service).to receive(:execute).and_return(long_output_success)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
      end

      it "preserves timeout handling when the timeout happens before runner execution starts" do
        allow(activity).to receive(:augment_prompt_for_goal)
          .and_raise(Containers::Provision::TimeoutError, "took too long before exec")

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("wall_clock_timeout")
      end

      it "raises AllProvidersExhausted when all fallbacks fail" do
        allow(container_service).to receive(:execute).and_return(exec_failure)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
      end

      it "marks run as rate_limited when all runners hit rate limits" do
        allow(container_service).to receive(:execute).and_return(rate_limit_failure)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
      end

      it "surfaces a single compatible attempted runner as rate limited" do
        kimi_runner = configure_single_compatible_opencode_runner(agent_run: agent_run, user: user)

        allow(container_service).to receive(:execute).and_return(rate_limit_failure)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(
          Temporalio::Error::ApplicationError,
          /No compatible runner available: .* is the only runner compatible with moonshotai\/kimi-k2-0905 and it is currently rate limited/
        )

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to match(
          /No compatible runner available: .* is the only runner compatible with moonshotai\/kimi-k2-0905 and it is currently rate limited/
        )
        expect(agent_run.runners_attempted.map { |attempt| attempt["runner"] }).to eq([ kimi_runner.routing_key ])
      end

      it "classifies 'exhausted ... capacity' as a rate limit" do
        gemini_rate_limit = Containers::Provision::Result.failure(
          error: "exit 1", stdout: "", stderr: "You have exhausted your capacity on this model.", exit_code: 1
        )
        allow(container_service).to receive(:execute).and_return(gemini_rate_limit)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.rate_limited_until).to be_present
      end

      it "classifies kilocode glm free model usage limit wording as a rate limit" do
        glm_rate_limit = Containers::Provision::Result.failure(
          error: "exit 1", stdout: "", stderr: "Free model usage limit reached. Please try again later.", exit_code: 1
        )
        allow(container_service).to receive(:execute).and_return(glm_rate_limit)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.rate_limited_until).to be_present
      end

      it "classifies weekly limit wording as a rate limit" do
        weekly_rate_limit = Containers::Provision::Result.failure(
          error: "exit 1", stdout: "", stderr: "Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-05-18 11:22:32", exit_code: 1
        )
        allow(container_service).to receive(:execute).and_return(weekly_rate_limit)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("rate limited")
        expect(agent_run.rate_limited_until).to be_present
      end

      it "executes a rate-limit fallback entry for the same runner key" do
        fallback_provider = create_claude_rate_limit_fallback_provider

        expect_same_provider_rate_limit_fallback_execution(fallback_provider)
      end

      it "skips a rate-limit fallback entry whose RunnerState is already rate limited" do
        fallback_provider = create_claude_rate_limit_fallback_provider
        fallback_provider.user.runner_states.find_or_create_by!(runner_name: fallback_provider.routing_key).update!(
          rate_limited_until: 2.hours.from_now
        )
        user.settings.update!(fallback_enabled: true, fallback_runners: [ "claude" ])
        execute_calls = []

        allow(container_service).to receive(:execute) do |command, **opts|
          execute_calls << [ command, opts ]
          execute_calls.one? ? rate_limit_failure : exec_success
        end

        result = activity.execute(agent_run_id: agent_run.id)

        agent_run.reload
        expect(result[:success]).to be true
        expect(agent_run.runners_attempted).to include(
          include("runner" => "claude_code", "error_type" => "rate_limited"),
          include("runner" => fallback_provider.routing_key, "error_type" => "rate_limited")
        )
        expect(execute_calls.any? { |_command, opts| opts[:env].value?("sk-fallback-secret") }).to be(false)
      end

      it "uses runner display names in exhausted-runner labels" do
        api_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
        kimi = create_opencode_runner_entry(user: user, api_key: api_key, name: "Kimi K2.5", model: "moonshotai/kimi-k2-0905")
        opus = create_opencode_runner_entry(user: user, api_key: api_key, name: "Opus via OpenCode", model: "anthropic/claude-opus-4.1")

        labels = activity.send(:runner_attempt_labels, [ kimi.routing_key, opus.routing_key ], agent_run, user)

        expect(labels).to eq([ "Kimi K2.5", "Opus via OpenCode" ])
      end

      it "executes routing-key fallbacks with the runner entry config intact" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor copilot opencode])
        api_key = create(:runner_api_key, user: user, api_service_type: "openrouter", api_key: "sk-openrouter-secret")
        opencode_runner = create_opencode_runner_entry(
          user: user,
          api_key: api_key,
          name: "Kimi K2.5",
          model: "moonshotai/kimi-k2-0905"
        )
        user.settings.update!(fallback_enabled: true, fallback_runners: [ opencode_runner.routing_key ])

        expect_opencode_fallback_execution(opencode_runner)
      end

      # @spec RUNNER-FALLBACK-013
      it "keeps the subscription classification when all runners are already rate limited" do
        reset_time = 2.hours.from_now

        # Pre-set all runner states as rate limited so runner_unavailable? skips them
        %w[claude cursor copilot].each do |provider_name|
          user.runner_states.find_or_create_by!(runner_name: provider_name).tap do |state|
            state.update!(
              rate_limited_until: reset_time,
              metadata: { "rate_limit_kind" => "subscription_usage" }
            )
          end
        end

        # No container execution should occur since all runners are skipped
        expect(container_service).not_to receive(:execute)

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)

        agent_run.reload
        expect(agent_run.status).to eq("rate_limited")
        expect(agent_run.error_message).to include("subscription usage limit")
        expect(agent_run.rate_limited_until).to be_present
      end

      it "preserves timeout status when timeout is followed by other failures" do
        call_count = 0
        allow(container_service).to receive(:execute) do |_cmd, **_opts|
          call_count += 1
          if call_count == 1
            raise Containers::Provision::TimeoutError, "took too long"
          else
            exec_failure
          end
        end

        expect {
          activity.execute(agent_run_id: agent_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /All runners exhausted/)
          .and have_enqueued_job(ProcessRunQueueJob)

        agent_run.reload
        expect(agent_run.status).to eq("timeout")
        expect(agent_run.error_message).to include("wall_clock_timeout")
      end

      it "caps fallback attempts to the remaining project time budget" do
        freeze_time do
          agent_run.update!(status: "running", started_at: 10.seconds.ago)
          project.update!(max_execution_seconds: 90)

          call_count = 0
          expect(container_service).to receive(:execute).twice do |_cmd, **opts|
            call_count += 1
            if call_count == 1
              expect(opts[:timeout]).to eq(80)
              agent_run.update!(started_at: 89.seconds.ago)
              exec_failure
            else
              expect(opts[:timeout]).to eq(1)
              exec_success
            end
          end

          result = activity.execute(agent_run_id: agent_run.id)

          expect(result[:success]).to be true
          expect(result[:final_runner]).to eq("cursor")
        end
      end
    end

    context "when resolving user settings" do
      it "resolves user settings from project creator" do
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:success]).to be true
      end

      it "raises MissingUser when no user is available" do
        orphan_account = create(:account)
        orphan_token = create(:github_token, :without_creator, account: orphan_account)
        project_without_creator = create(:project, :without_creator, account: orphan_account, github_token: orphan_token)
        issue_for_orphan = create(:issue, project: project_without_creator)
        orphan_run = create(:agent_run, :with_git_context, base_commit_sha: "pre_agent_sha_abc123", project: project_without_creator,
          issue: issue_for_orphan, container_id: "abc123")
        allow(AgentRun).to receive(:find).with(orphan_run.id).and_return(orphan_run)
        comments_url = %r{https://api.github.com/repos/#{project_without_creator.full_name}/issues/#{issue_for_orphan.github_number}/comments}
        stub_request(:get, comments_url)
          .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

        expect {
          activity.execute(agent_run_id: orphan_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError, /No user available/)
      end
    end
  end

  describe "max_execution_seconds enforcement", :container_execution do
    before do
      allow(container_service).to receive(:execute).and_return(exec_success)
      allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
    end

    it "caps effective_timeout by remaining execution time" do
      project.update!(max_execution_seconds: 600)
      agent_run.update!(started_at: 5.minutes.ago, status: "running")

      expect(container_service).to receive(:execute).with(
        anything,
        hash_including(timeout: a_value <= 300)
      ).and_return(exec_success)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "uses the full execution budget when admission happened before execution started" do
      project.update!(max_execution_seconds: 60)
      agent_run.update!(status: "running", started_at: nil)

      expect(container_service).to receive(:execute).with(
        anything,
        hash_including(timeout: 60)
      ).and_return(exec_success)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "times out when execution time limit is exceeded" do
      project.update!(max_execution_seconds: 60)
      agent_run.update!(started_at: 2.minutes.ago, status: "running")

      allow(AgentRuns::Cancel).to receive(:call)

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(
        Temporalio::Error::ApplicationError,
        "All runners exhausted"
      )

      agent_run.reload
      expect(agent_run.status).to eq("timeout")
      expect(agent_run.guardrail_violation_type).to eq("time_limit")
      expect(AgentRuns::Cancel).to have_received(:call).with(agent_run: agent_run, skip_status_update: true)
    end

    it "preserves a terminal result when another guardrail already timed out the run" do
      project.update!(max_execution_seconds: 60)
      agent_run.update!(started_at: 2.minutes.ago, status: "running")

      violation_result = instance_double(Guardrails::ViolationHandler::Result, paused?: false)
      allow(Guardrails::ViolationHandler).to receive(:call) do
        agent_run.update!(status: "timeout", completed_at: Time.current, guardrail_violation_type: "cost_limit")
        violation_result
      end

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(
        Temporalio::Error::ApplicationError,
        "All runners exhausted"
      )

      agent_run.reload
      expect(agent_run.status).to eq("timeout")
      expect(agent_run.guardrail_violation_type).to eq("cost_limit")
    end
  end

  describe "user-configurable max_execution_seconds", :container_execution do
    before do
      allow(container_service).to receive(:execute).and_return(exec_success)
      allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
    end

    it "uses user setting max_execution_seconds when set" do
      project.update!(max_execution_seconds: 3600)
      user.settings.update!(max_execution_seconds: 600)
      agent_run.update!(started_at: 5.minutes.ago, status: "running")

      expect(container_service).to receive(:execute).with(
        anything,
        hash_including(timeout: a_value <= 300)
      ).and_return(exec_success)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "falls back to project setting when user setting is nil" do
      project.update!(max_execution_seconds: 600)
      user.settings.update!(max_execution_seconds: nil)
      agent_run.update!(started_at: 5.minutes.ago, status: "running")

      expect(container_service).to receive(:execute).with(
        anything,
        hash_including(timeout: a_value <= 300)
      ).and_return(exec_success)

      activity.execute(agent_run_id: agent_run.id)
    end
  end

  describe "loop guardrail handling", :container_execution do
    before do
      allow(container_service).to receive(:execute).and_return(exec_success)
      allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
    end

    it "does not overwrite a terminal guardrail result raised during loop handling" do
      allow(activity).to receive(:run_agent_with_runner).and_raise(described_class::InfiniteLoopError, "loop detected")

      violation_result = instance_double(Guardrails::ViolationHandler::Result, paused?: false)
      allow(Guardrails::ViolationHandler).to receive(:call) do
        agent_run.update!(status: "timeout", completed_at: Time.current, guardrail_violation_type: "cost_limit")
        violation_result
      end

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(
        Temporalio::Error::ApplicationError,
        "Infinite loop detected: loop detected"
      )

      agent_run.reload
      expect(agent_run.status).to eq("timeout")
      expect(agent_run.guardrail_violation_type).to eq("cost_limit")
    end
  end

  describe "#rate_limit_reset_at" do
    let(:harness_provider) { double(parse_rate_limit_reset: 1.hour.ago) }

    before do
      allow(RunnerSupport).to receive(:runner_key_for_agent_type).with("claude_code").and_return("claude")
      allow(RunnerSupport).to receive(:harness_runner_key_for).with("claude").and_return("claude")
      allow(AgentHarness).to receive(:provider).with(:claude).and_return(harness_provider)
    end

    it "falls back when agent-harness parses a stale reset time" do
      freeze_time do
        reset_at = activity.send(:rate_limit_reset_at, "claude_code", "Rate limit exceeded. Reset at: 1")

        expect(reset_at).to eq(1.hour.from_now)
      end
    end
  end

  describe "terminal guardrail preservation after runner exhaustion", :container_execution do
    before do
      allow(container_service).to receive(:execute).and_return(exec_failure)
      allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
    end

    it "preserves terminal guardrail state when a guardrail times out the run during runner execution" do
      # Simulate a cost budget guardrail timing out the run during execution
      allow(container_service).to receive(:execute) do
        agent_run.update!(status: "timeout", completed_at: Time.current, guardrail_violation_type: "cost_limit")
        exec_failure
      end

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(
        Temporalio::Error::ApplicationError,
        "All runners exhausted"
      )

      agent_run.reload
      expect(agent_run.status).to eq("timeout")
      expect(agent_run.guardrail_violation_type).to eq("cost_limit")
    end
  end

  describe "MCP-enabled execution", :container_execution do
    describe "#effective_mcp_servers_for" do
      it "returns empty array when no MCP servers are provisioned" do
        result = activity.send(:effective_mcp_servers_for, agent_run)
        expect(result).to eq([])
      end

      it "assembles stdio servers from provisioned state" do
        agent_run.update_columns(mcp_provisioned_servers: {
          "stdio_servers" => [ { "name" => "fs", "transport" => "stdio", "command" => "npx-pkg", "args" => [ "/ws" ] } ],
          "url_servers" => []
        })

        result = activity.send(:effective_mcp_servers_for, agent_run)

        expect(result).to contain_exactly(
          { name: "fs", transport: "stdio", command: "npx-pkg", args: [ "/ws" ] }
        )
      end

      it "assembles url servers from provisioned state" do
        agent_run.update_columns(mcp_provisioned_servers: {
          "stdio_servers" => [],
          "url_servers" => [ { "name" => "pw", "transport" => "sse", "url" => "http://host:3000/sse" } ]
        })

        result = activity.send(:effective_mcp_servers_for, agent_run)

        expect(result).to contain_exactly(
          { name: "pw", transport: "sse", url: "http://host:3000/sse" }
        )
      end

      it "combines both stdio and url servers" do
        agent_run.update_columns(mcp_provisioned_servers: {
          "stdio_servers" => [ { "name" => "fs", "transport" => "stdio", "command" => "npx-pkg" } ],
          "url_servers" => [ { "name" => "pw", "transport" => "sse", "url" => "http://host:3000/sse" } ]
        })

        result = activity.send(:effective_mcp_servers_for, agent_run)

        expect(result.size).to eq(2)
        expect(result.map { |s| s[:name] }).to contain_exactly("fs", "pw")
      end
    end

    describe "#validate_provider_mcp_support!" do
      it "does nothing when mcp_servers is empty" do
        expect {
          activity.send(:validate_provider_mcp_support!, "claude_code", [])
        }.not_to raise_error
      end

      it "passes for runners that support MCP" do
        expect {
          activity.send(:validate_provider_mcp_support!, "claude_code",
            [ { name: "t", transport: "stdio", command: "echo" } ])
        }.not_to raise_error
      end

      it "raises RunnerExecutionError for runners that do not support MCP" do
        expect {
          activity.send(:validate_provider_mcp_support!, "opencode",
            [ { name: "t", transport: "stdio", command: "echo" } ])
        }.to raise_error(
          Activities::RunAgentActivity::RunnerExecutionError,
          /does not support MCP/
        )
      end
    end

    describe "#synchronize_marketplace_mcp_for_runner!" do
      let(:provisioner) { instance_double(Containers::McpProvisioner) }

      before do
        mcp_server_snapshot = []
        mcp_provisioned_servers = nil

        allow(activity).to receive(:marketplace_attachments_attached?).with(agent_run).and_return(true)
        allow(agent_run).to receive(:mcp_server_snapshot) { mcp_server_snapshot }
        allow(agent_run).to receive(:mcp_provisioned_servers) { mcp_provisioned_servers }
        allow(MarketplaceEntries::RerenderForRun).to receive(:call) do
          mcp_server_snapshot << { "name" => "fs" }
        end
        allow(Containers::Provision).to receive(:network_for).with(agent_run: agent_run).and_return("paid-network")
        allow(Containers::McpProvisioner).to receive(:for).with(agent_run).and_return(provisioner)
      end

      it "wraps provisioning failures in RunnerExecutionError" do
        allow(provisioner).to receive(:provision).and_raise(StandardError, "boom")

        expect {
          activity.send(
            :synchronize_marketplace_mcp_for_runner!,
            agent_run: agent_run,
            runner_candidate: "claude_code",
            runner: "claude",
            user: user
          )
        }.to raise_error(
          Activities::RunAgentActivity::RunnerExecutionError,
          "Failed to synchronize marketplace MCP servers: boom"
        )
      end

      it "re-raises RunnerExecutionError unchanged" do
        allow(provisioner).to receive(:provision)
          .and_raise(Activities::RunAgentActivity::RunnerExecutionError, "provider failed")

        expect {
          activity.send(
            :synchronize_marketplace_mcp_for_runner!,
            agent_run: agent_run,
            runner_candidate: "claude_code",
            runner: "claude",
            user: user
          )
        }.to raise_error(Activities::RunAgentActivity::RunnerExecutionError, "provider failed")
      end
    end

    context "when executing with MCP servers" do
      before do
        allow(container_service).to receive(:execute).and_return(exec_success)
        allow(git_ops).to receive_messages(head_sha: "sha123", commit_uncommitted_changes: false, has_changes_since?: false)
      end

      it "passes MCP servers as --mcp-config flag for claude runner" do
        agent_run.update_columns(mcp_provisioned_servers: {
          "stdio_servers" => [ { "name" => "fs", "transport" => "stdio", "command" => "npx-pkg", "args" => [ "/ws" ] } ],
          "url_servers" => []
        })

        expect(container_service).to receive(:execute) do |command, options|
          expect_claude_mcp_command(command)
          expect(options).to include(timeout: anything)
        end.and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "includes both stdio and url MCP servers in execution" do
        agent_run.update_columns(mcp_provisioned_servers: {
          "stdio_servers" => [ { "name" => "fs", "transport" => "stdio", "command" => "npx-pkg" } ],
          "url_servers" => [ { "name" => "pw", "transport" => "sse", "url" => "http://host:3000/sse" } ]
        })

        expect(container_service).to receive(:execute) do |command, options|
          expect_claude_mcp_command(command)
          expect(options).to include(timeout: anything)
        end.and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      it "passes an explicit empty MCP config when no servers are configured" do
        expect(container_service).to receive(:execute) do |command, options|
          # Variadic --mcp-config must use --flag=value so it does not swallow
          # the trailing positional prompt.
          expect_claude_mcp_command(command)
          expect(options).to include(timeout: anything)
        end.and_return(exec_success)

        activity.execute(agent_run_id: agent_run.id)
      end

      def expect_claude_mcp_command(command)
        expect(command[0..1]).to eq(%w[sh -c])
        expect(command[2]).to include("PAID_CLAUDE_SUBSCRIPTION_AUTH")
        arguments = Shellwords.split(command[2])
        expect(arguments).to include("claude", a_string_starting_with("--mcp-config="))
        expect(arguments).not_to include("--mcp-config")
      end

      it "does not reuse a cached plan when MCP servers change between executions" do
        # First call: no MCP servers → plan built with the explicit empty MCP config
        plan_without_mcp = activity.send(:harness_execution_plan_for, "claude_code", "do stuff")

        # Simulate a second execution where MCP servers are now provisioned
        activity.instance_variable_set(:@effective_mcp_servers, [
          { name: "fs", transport: "stdio", command: "npx-pkg", args: [ "/ws" ] }
        ])

        plan_with_mcp = activity.send(:harness_execution_plan_for, "claude_code", "do stuff")

        # The cache must produce distinct plans — not reuse the first one
        expect(plan_with_mcp).not_to eq(plan_without_mcp)
      end
    end
  end

  describe "#evaluate_pre_commit_requirements without runnable checks" do
    [ :none, :performance_only, :after_commit_only ].each do |configuration|
      it "avoids container inspection for #{configuration}" do # @spec CONTAINER-RUNTIME-085
        requirements = case configuration
        when :none then []
        when :performance_only then [ instance_double(PreCommitRequirement, run_before_commit?: true, check_type: "performance_measurement") ]
        else [ instance_double(PreCommitRequirement, run_before_commit?: false, check_type: "test") ]
        end
        expect(PreCommitRequirement).to receive(:resolve).once.and_return(requirements)
        allow(PreCommitRequirements::Evaluate).to receive(:call).and_call_original
        expect(activity).not_to receive(:reconnect_container)
        expect(git_ops).not_to receive(:with_preserved_dependency_locks)

        result = activity.send(:evaluate_pre_commit_requirements, agent_run)

        expect(result).to eq(passed: true, results: [], blocking: false)
      end
    end
  end
end
