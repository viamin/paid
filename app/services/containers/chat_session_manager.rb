# frozen_string_literal: true

require "docker-api"
require "base64"
require "shellwords"
require "stringio"

module Containers
  # Manages the lifecycle of a chat session's Docker container.
  #
  # Handles command execution, idle timeout extension, health checks,
  # and cleanup for interactive workspace chat sessions.
  #
  # @example Execute an agent command
  #   manager = Containers::ChatSessionManager.new(chat_session)
  #   result = manager.execute_agent_command(prompt: "Fix the tests")
  #
  # @example Resume a session
  #   result = manager.execute_agent_command(
  #     prompt: "Continue with the refactor",
  #     session_id: "previous-session-id"
  #   )
  class ChatSessionManager
    Result = Containers::Provision::Result

    class Error < StandardError; end
    class ContainerNotRunning < Error; end

    # Raised when container exec fails; carries the output streamed before the
    # failure so bounded callers can retain it as partial evidence.
    class ExecutionError < Error
      attr_reader :stdout, :stderr

      def initialize(msg, stdout: nil, stderr: nil)
        @stdout = stdout
        @stderr = stderr
        super(msg)
      end
    end

    EXECUTE_TIMEOUT = 1.hour.to_i
    MAX_SESSION_DURATION = 4.hours

    attr_reader :chat_session

    def initialize(chat_session)
      @chat_session = chat_session
    end

    # Executes an agent CLI command inside the container.
    #
    # Delegates command building to agent-harness via Runners::HarnessExecutionPlan
    # so the correct CLI is invoked for whatever runner the chat session uses
    # (Claude, Codex, Gemini, etc.) without hard-coding runner-specific commands.
    # Carries the full execution plan (command, env, preparation) through to the
    # container exec call, matching how RunAgentActivity applies plans.
    #
    # @param prompt [String] The prompt/task for the agent
    # @param session_id [String, nil] Session ID for resuming a previous session
    # @param timeout [Integer] Wall-clock exec timeout in seconds; bounded
    #   callers (e.g. chat investigations, which live under a job-level
    #   perform_timeout) pass their own tighter ceiling
    # @return [Result] with stdout, stderr, exit_code, and extracted session_id
    def execute_agent_command(prompt:, session_id: nil, timeout: EXECUTE_TIMEOUT)
      ensure_container_running!

      plan = build_execution_plan(prompt: prompt, session_id: session_id)
      command = Array(plan.command)

      apply_preparation!(plan.preparation) if plan.preparation
      stdout_buffer = []
      stderr_buffer = []

      exec_options = { wait: timeout.to_i }
      exec_options[:Env] = plan.env.map { |k, v| "#{k}=#{v}" } if plan.env.present?

      exec_result = execute_plan(command, plan.stdin_data, exec_options) do |stream_type, chunk|
        case stream_type
        when :stdout then stdout_buffer << chunk
        when :stderr then stderr_buffer << chunk
        end
      end

      exit_code = if exec_result.is_a?(Array)
        exec_result[2]
      else
        log("execute.unexpected_result", result_class: exec_result.class.name)
        -1
      end
      stdout = stdout_buffer.join
      stderr = stderr_buffer.join

      extend_idle_timeout!

      log("execute.complete", exit_code: exit_code)

      if exit_code == 0
        Result.success(
          stdout: stdout,
          stderr: stderr,
          exit_code: exit_code,
          session_id: extract_session_id(stdout) || session_id
        )
      else
        Result.failure(
          error: "Agent command exited with code #{exit_code}",
          stdout: stdout,
          stderr: stderr,
          exit_code: exit_code,
          session_id: session_id
        )
      end
    rescue Docker::Error::DockerError => e
      log("execute.failed", error: e.message)
      raise ExecutionError.new(
        "Docker exec error: #{e.message}",
        stdout: stdout_buffer&.join,
        stderr: stderr_buffer&.join
      )
    end

    # Resets the idle timeout on the chat session, clamped to MAX_SESSION_DURATION
    # from the session's creation time to prevent unbounded container lifetimes.
    #
    # @param duration [ActiveSupport::Duration] Timeout duration (default: 30 minutes)
    def extend_idle_timeout!(duration: 30.minutes)
      max_timeout_at = chat_session.created_at + MAX_SESSION_DURATION
      new_timeout_at = [ duration.from_now, max_timeout_at ].min
      chat_session.update!(idle_timeout_at: new_timeout_at)
    end

    # Checks if the container is running and responsive.
    #
    # @return [Hash] { healthy: true/false, message: "..." }
    def health_check
      unless chat_session.container_id.present?
        return { healthy: false, message: "No container assigned" }
      end

      container.refresh!
      running = container.info.dig("State", "Running") == true

      if running
        { healthy: true, message: "Container is running" }
      else
        { healthy: false, message: "Container is not running" }
      end
    rescue Docker::Error::NotFoundError
      { healthy: false, message: "Container not found" }
    rescue Docker::Error::DockerError => e
      { healthy: false, message: "Docker error: #{e.message}" }
    end

    # Stops and removes the container and persistent volumes.
    # Keeps both workspace and state when preserve_state is true for session resume.
    #
    # @param preserve_state [Boolean] Whether to keep the workspace and state volumes
    def cleanup!(preserve_state: false)
      log("cleanup.start")
      release_resources!(preserve_state:)
      chat_session.update!(container_capability: "stopped", container_id: nil, workspace_volume: nil)
      @container = nil
      log("cleanup.success")
    end

    # Stops and removes the provisioned container and (unless +preserve_state+)
    # its workspace and state volumes. Unlike #cleanup!, it does not change
    # chat-session state — the caller owns the resulting capability transition.
    # Used by failure paths (e.g. reopen-restore failure) that must reclaim the
    # just-provisioned resources before recording a failure, so a retry provisions
    # fresh resources instead of leaking a running container whose stale ids stay
    # attached to the session.
    #
    # @param preserve_state [Boolean] Whether to keep the workspace and state volumes
    def release_resources!(preserve_state: false)
      stop_and_remove_container if chat_session.container_id.present?
      return if preserve_state

      remove_workspace_volume
      remove_state_volume
    end

    private

    def container
      @container ||= Containers.backend.get_container(chat_session.container_id)
    end

    def ensure_container_running!
      raise ContainerNotRunning, "No container assigned" unless chat_session.container_id.present?

      container.refresh!
      running = container.info.dig("State", "Running") == true
      raise ContainerNotRunning, "Container is not running" unless running
    rescue Docker::Error::NotFoundError
      raise ContainerNotRunning, "Container not found"
    end

    # Builds a full execution plan using agent-harness.
    # When a Runner record is available, uses HarnessExecutionPlan.call to
    # include per-runner runtime config (API keys, custom base URLs, etc.).
    # Falls back to for_runner_key when no Runner record exists.
    def build_execution_plan(prompt:, session_id: nil)
      options = session_id.present? ? { session_id: session_id } : {}

      if chat_session.runner.present?
        Runners::HarnessExecutionPlan.call(
          runner: chat_session.runner,
          prompt: prompt,
          options: options,
          provider_runtime: free_chat_runtime,
          project: chat_session.llm_policy_project
        )
      else
        Runners::HarnessExecutionPlan.for_runner_key(
          runner_key: "claude",
          prompt: prompt,
          options: options
        )
      end
    end

    # Frames the prompt with a declared byte count (Containers::Provision::STDIN_COMMAND)
    # so the EOF-driven CLI's own stdin closes once that many bytes are read,
    # instead of relying on DockerExecWithStdin's deadline-only socket close.
    # @spec AGENT-HARNESS-006
    def execute_plan(command, stdin_data, options, &)
      if stdin_data.nil?
        Containers.backend.exec_in_container(container, command, **options, &)
      else
        framed_command = [ "python3", "-c", Containers::Provision::STDIN_COMMAND, stdin_data.bytesize.to_s, *command ]
        Containers.backend.exec_in_container_with_stdin(container, framed_command,
          stdin: StringIO.new(stdin_data.b), **options, &)
      end
    end

    # @spec MODEL-POLICY-013, MODEL-POLICY-023
    def free_chat_runtime
      runner = chat_session.runner
      return unless runner&.free_model_policy?

      model = FreeModels::SelectChatModel.for_session(runner: runner, chat_session: chat_session, transport: :container)
      runner.free_model_policy_runner_runtime(project: chat_session.llm_policy_project, model_id: model.model_id)
    end

    # Materializes preparation file writes inside the container using
    # base64-encoded env vars, matching the pattern in Containers::Provision.
    def apply_preparation!(preparation)
      return if preparation.nil?
      return unless preparation.respond_to?(:file_writes)

      preparation.file_writes.each do |write|
        encoded = Base64.strict_encode64(write.content)
        Containers.backend.exec_in_container(
          container,
          [ "sh", "-c", "mkdir -p $(dirname #{Shellwords.escape(write.path)}) && echo $PAID_PREPARATION_B64 | base64 -d > #{Shellwords.escape(write.path)}" ],
          Env: [ "PAID_PREPARATION_B64=#{encoded}" ]
        )
      end
    end

    def extract_session_id(output)
      match = output.match(/session_id[=: ]+([a-f0-9-]+)/i)
      match&.captures&.first
    end

    def stop_and_remove_container
      docker_container = Containers.backend.get_container(chat_session.container_id)
      begin
        Containers.backend.stop_container(docker_container, timeout: 10)
      rescue Docker::Error::NotFoundError
        return
      rescue Docker::Error::DockerError
        # Container may have already stopped
      end

      begin
        Containers.backend.delete_container(docker_container, force: true, v: true)
      rescue Docker::Error::DockerError
        # Container may already be gone
      end
    rescue Docker::Error::NotFoundError
      # Container already removed
    end

    def remove_workspace_volume
      volume_name = chat_session.workspace_volume || "paid-chat-workspace-#{chat_session.id}"
      Containers.backend.delete_volume(Containers.backend.get_volume(volume_name))
    rescue Docker::Error::DockerError
      # Volume may already be removed
    end

    def remove_state_volume
      volume_name = "paid-chat-state-#{chat_session.id}"
      Containers.backend.delete_volume(Containers.backend.get_volume(volume_name))
    rescue Docker::Error::DockerError
      # Volume may already be removed
    end

    def log(action, **metadata)
      Rails.logger.info(
        message: "container_manager.chat.#{action}",
        chat_session_id: chat_session.id,
        project_id: chat_session.project_id,
        **metadata
      )
    end
  end
end
