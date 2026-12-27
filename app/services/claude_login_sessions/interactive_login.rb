# frozen_string_literal: true

require "shellwords"

module ClaudeLoginSessions
  class InteractiveLogin
    CONFIG_DIR = "/home/agent/.claude-session".freeze
    CREDENTIALS_PATH = "#{CONFIG_DIR}/.credentials.json"
    OAUTH_URL_PATTERN = %r{https://(?:claude\.com|claude\.ai)/[^\s\e]+(?=[\s\e])}.freeze
    IMAGE = Containers::Provision::DEFAULTS.fetch(:image)

    def initialize(session:, backend: Containers.backend)
      @session = session
      @session_id = session.id
      @account_id = session.account_id
      @session_expires_at = session.expires_at
      @context_mutex = Mutex.new
      @backend = backend
      @coordination = ClaudeLoginSessions::Coordination.new(session: session)
      @heartbeat_interval = ClaudeLoginSessions::Coordination::LIVE_TTL / 2.0
      @mutex = Mutex.new
      @url_ready = ConditionVariable.new
      @last_output = +""
      @running = false
    end

    def start
      create_container!
      coordination.register_live!
      @running = true
      spawn_login_process!
    rescue StandardError
      cleanup
      raise
    end

    def wait_for_url(timeout: 10)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

      mutex.synchronize do
        until session.oauth_url.present? || session.terminal?
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0

          url_ready.wait(mutex, remaining)
        end
      end
    end

    def cleanup
      @running = false
      close_io(writer)
      close_io(reader)
      coordination.clear!
    ensure
      cleanup_container
    end

    private

    attr_reader :session, :backend, :container, :reader, :writer, :wait_thread, :mutex, :url_ready, :last_output, :coordination

    def create_container!
      @container = backend.create_container(
        "Image" => IMAGE,
        "name" => "paid-claude-login-#{session.id}-#{SecureRandom.hex(4)}",
        "User" => "agent",
        "WorkingDir" => "/home/agent",
        "Env" => [ "HOME=/home/agent" ],
        "Cmd" => [ "tail", "-f", "/dev/null" ],
        "Tty" => false,
        "OpenStdin" => false,
        "HostConfig" => {
          "ReadonlyRootfs" => true,
          "CapDrop" => [ "ALL" ],
          "CapAdd" => [ "CHOWN" ],
          "SecurityOpt" => [ "no-new-privileges:true" ],
          "Memory" => 512 * 1024 * 1024,
          "MemorySwap" => 512 * 1024 * 1024,
          "CpuPeriod" => 100_000,
          "CpuQuota" => 50_000,
          "PidsLimit" => 128,
          "NetworkMode" => NetworkPolicy::INFRA_NETWORK_NAME,
          "Tmpfs" => {
            "/tmp" => "exec,size=268435456,mode=1777",
            "/home/agent" => "exec,size=67108864,mode=700"
          }
        }
      )
      backend.start_container(container)
      backend.exec_in_container(container, [ "sh", "-lc", "mkdir -p #{Shellwords.escape(CONFIG_DIR)} && chown -R agent:agent /home/agent" ], user: "root")

      session.update!(container_id: container.id)
    end

    def spawn_login_process!
      @reader, @writer = IO.pipe
      @wait_thread = spawn_worker_thread do
        exit_code = run_login_exec!
        finalize_process!(exit_code)
      ensure
        close_io(reader)
      end
      spawn_heartbeat_thread!
      spawn_code_consumer_thread!
      spawn_deadline_watcher_thread!
    end

    def spawn_heartbeat_thread!
      spawn_worker_thread do
        while running?
          coordination.refresh_live!
          sleep(@heartbeat_interval)
        end
      end
    end

    def spawn_code_consumer_thread!
      spawn_worker_thread do
        while running?
          submitted_code = coordination.pop_code
          next if submitted_code.blank?

          write_code_to_process(submitted_code)
        end
      end
    end

    def spawn_deadline_watcher_thread!
      spawn_worker_thread do
        while running?
          enforce_deadline!
          sleep(1)
        end
      end
    end

    def spawn_worker_thread
      Thread.new do
        yield
      rescue StandardError => e
        fail_worker(e)
      end.tap do |thread|
        thread.report_on_exception = false
      end
    end

    # Keep application work short; native I/O must not hold the reload lock.
    def run_in_thread_context
      @context_mutex.synchronize do
        Rails.application.executor.wrap do
          ActiveRecord::Base.connection_pool.with_connection do
            account = TenantContext.with_system_access { Account.find(@account_id) }
            TenantContext.with(account) do
              @session = ClaudeLoginSession.find(@session_id)
              yield
            end
          end
        end
      end
    end

    def fail_worker(error)
      message = "Claude login process failed (#{error.class.name}). Start a new browser login."
      run_in_thread_context do
        unless session.terminal?
          session.fail!(message)
          record_failure_audit(message)
        end
      end
    ensure
      signal_waiters
      cleanup
    end

    def consume_output(chunk)
      match = append_output(chunk).match(OAUTH_URL_PATTERN)
      return unless match
      return if @oauth_url_captured

      run_in_thread_context do
        return if session.terminal? || session.expired?

        session.update!(oauth_url: match[0], status: "awaiting_code") unless session.oauth_url.present?
        @oauth_url_captured = true
      end
      signal_waiters
    end

    def append_output(chunk)
      mutex.synchronize do
        last_output << chunk.to_s
        last_output.slice!(0, last_output.length - 4000) if last_output.length > 4000
        last_output.dup
      end
    end

    def write_code_to_process(code)
      raise ArgumentError, "authorization code is blank" if code.blank?

      writer.puts(code)
      writer.flush
    end

    def enforce_deadline!
      expired = run_in_thread_context do
        next false if session.terminal? || !session.expired?

        message = "This Claude login session expired before the browser login completed."
        session.fail!(message)
        record_failure_audit(message)
        true
      end
      return unless expired

      signal_waiters
      cleanup
    end

    def finalize_process!(exit_code)
      credentials_json = read_container_file(CREDENTIALS_PATH)

      run_in_thread_context do
        session.with_lock do
          next if session.terminal?

          if !session.expired? && exit_code == 0 && credentials_json.present?
            persist_captured_credentials!(credentials_json)
          else
            message = if session.expired?
              "This login session expired before confirmation completed. Start a new browser login."
            else
              "Claude login exited before a credential was captured. Start a new browser login."
            end
            session.fail!(message)
            record_failure_audit(message)
          end
        end
      end
    ensure
      signal_waiters
      cleanup
    end

    def persist_captured_credentials!(credentials_json)
      parsed = ClaudeCredentials::Secret.parse(credentials_json)
      status = Runners::SubscriptionAuthProviders.for_runner("claude").status(secret: credentials_json)
      unless parsed.native_credentials_json? && parsed.oauth_token.is_a?(String) &&
          parsed.oauth_token.present? && status.valid? && status.expires_at.present?
        raise ArgumentError, "Claude login did not produce a usable native credential"
      end

      session.class.transaction(requires_new: true) do
        credential = existing_or_new_runner_credential

        credential.assign_attributes(
          created_by: session.created_by,
          auth_kind: "oauth_token",
          token: credentials_json,
          long_lived: false,
          revoked_at: nil,
          expires_at: parsed.expires_at,
          metadata: credential.metadata.to_h.merge(
            "origin" => RunnerCredential::RUNNER_LOGIN_ORIGIN,
            "source" => "browser_completed_login",
            "storage_format" => "claude_credentials_json",
            "access_token_expires_at" => parsed.expires_at&.iso8601,
            "subscription_type" => parsed.subscription_type,
            "scopes" => parsed.scopes
          ).compact
        )
        credential.save!

        session.update!(
          runner_credential: credential,
          status: "completed",
          completed_at: Time.current,
          error_message: nil,
          expires_at: parsed.expires_at
        )

        Audit::RecordEvent.call(
          action: "runner.claude_login_completed",
          actor: session.created_by,
          subject: credential,
          account: session.account,
          metadata: {
            credential_name: session.credential_name,
            runner_key: session.target_runner_key,
            details: [ "Captured native Claude OAuth credential via server-side login session." ]
          }
        )
      end
    end

    def existing_or_new_runner_credential
      session.account.runner_credentials.find_or_initialize_by(
        runner_key: session.target_runner_key,
        name: session.credential_name
      )
    end

    def record_failure_audit(message)
      Audit::RecordEvent.call(
        action: "runner.claude_login_failed",
        actor: session.created_by,
        subject: session,
        account: session.account,
        metadata: {
          credential_name: session.credential_name,
          runner_key: session.target_runner_key,
          details: Array(message).compact
        }
      )
    rescue StandardError
      nil
    end

    def read_container_file(path)
      stdout, _stderr, exit_code = backend.exec_in_container(
        container,
        [ "sh", "-lc", "cat #{Shellwords.escape(path)}" ],
        user: "agent"
      )
      return nil unless exit_code.to_i.zero?

      Array(stdout).join
    rescue Docker::Error::DockerError
      nil
    end

    def run_login_exec!
      remaining = @session_expires_at - Time.current
      raise Docker::Error::TimeoutError, "Claude login session expired" unless remaining.positive?

      _stdout, _stderr, exit_code = backend.exec_in_container_with_stdin(
        container,
        [ "sh", "-lc", "mkdir -p #{Shellwords.escape(CONFIG_DIR)} && claude auth login" ],
        "User" => "agent",
        tty: true,
        stdin: reader,
        wait: remaining,
        deadline: remaining,
        "Env" => [ "HOME=/home/agent", "CLAUDE_CONFIG_DIR=#{CONFIG_DIR}" ]
      ) do |chunk|
        consume_output(chunk)
      end

      exit_code
    end

    def cleanup_container
      return unless container

      begin
        backend.stop_container(container, timeout: 0)
      ensure
        backend.delete_container(container, force: true)
      end
    rescue Docker::Error::DockerError
      nil
    end

    def close_io(io)
      io&.close unless io&.closed?
    rescue IOError
      nil
    end

    def signal_waiters
      mutex.synchronize { url_ready.broadcast }
    end

    def running?
      @running
    end
  end
end
