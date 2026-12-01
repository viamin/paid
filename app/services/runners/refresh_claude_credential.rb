# frozen_string_literal: true

require "rbconfig"
require "tmpdir"
require "timeout"

module Runners
  # Isolates the harness's process-global Claude store from Rails requests.
  # @spec SUBSCRIPTION-RUNNER-AUTH-017
  class RefreshClaudeCredential
    TIMEOUT_SECONDS = 45
    MAX_NATIVE_BYTES = 1024 * 1024
    EXCHANGE = 'require "agent_harness"; AgentHarness::Authentication.exchange_refresh_token(:claude)'.freeze

    class Error < StandardError; end

    def self.call(credential:, timeout: TIMEOUT_SECONDS)
      new(credential, timeout:).call
    end

    def initialize(credential, timeout: TIMEOUT_SECONDS)
      @credential = credential
      @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + [ timeout.to_f, TIMEOUT_SECONDS ].min.clamp(0, TIMEOUT_SECONDS)
    end

    def call
      raise Error, "deadline_exceeded" if deadline_expired?

      credential.reload
      raise Error, "unavailable" unless credential.runner_key == "claude" &&
        credential.auth_kind == "oauth_token" && !credential.revoked? && !credential.long_lived?

      original = credential.token.to_s
      raise Error, "invalid_source" if original.bytesize > MAX_NATIVE_BYTES
      generation = credential.updated_at
      account_id = credential.account_id
      source = ClaudeCredentials::Secret.parse(original)
      raise Error, "missing_refresh_material" unless source.native_credentials_json? && source.refresh_token.is_a?(String) && source.refreshable?

      Dir.mktmpdir("paid-claude-refresh-") do |directory|
        path = File.join(directory, ".credentials.json")
        File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(native_source(source)) }
        exchange_error = nil
        begin
          exchange(directory)
        rescue StandardError, Timeout::ExitException => error
          exchange_error = error
        end
        # A rotated native file can commit before the child reports completion.
        # Preserve that grant without replaying its one-use provider exchange.
        Thread.handle_interrupt(Timeout::Error => :never, Timeout::ExitException => :never) do
          begin
            raw = File.binread(path, MAX_NATIVE_BYTES + 1)
            raise Error, "invalid_response" if raw.bytesize > MAX_NATIVE_BYTES

            native = validate_rotation(raw, source)
          rescue Error, SystemCallError => error
            raise(exchange_error || error)
          end
          raise exchange_error if exchange_error && !rotation_changed?(native, source)

          persist(native, original:, generation:, account_id:)
        end
        raise exchange_error if exchange_error && !exchange_error.is_a?(Error)
      end
      true
    rescue ActiveRecord::RecordNotFound
      raise Error, "superseded"
    end

    private

    attr_reader :credential

    def persist(native, original:, generation:, account_id:)
      credential.class.transaction(requires_new: true) do
        connection = credential.class.connection
        lock_timeout = connection.select_value("SHOW lock_timeout")
        statement_timeout = connection.select_value("SHOW statement_timeout")
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("SET LOCAL statement_timeout = '5s'")
        raise Error, "superseded" unless credential.persisted?

        credential.with_lock do
          raise Error, "superseded" if credential.revoked? || credential.updated_at != generation ||
            credential.token.to_s != original || credential.account_id != account_id ||
            credential.runner_key != "claude" || credential.auth_kind != "oauth_token" || credential.long_lived?

          parsed = ClaudeCredentials::Secret.parse(native)
          credential.update!(token: native, expires_at: parsed.expires_at,
            metadata: credential.metadata.to_h.merge("source" => "server_refresh",
              "storage_format" => "claude_credentials_json", "access_token_expires_at" => parsed.expires_at.iso8601))
        end
        connection.execute("SET LOCAL lock_timeout = #{connection.quote(lock_timeout)}")
        connection.execute("SET LOCAL statement_timeout = #{connection.quote(statement_timeout)}")
      end
    end

    def native_source(source)
      return source.credentials_json if source.payload["claudeAiOauth"].is_a?(Hash)

      JSON.generate(source.payload.merge("claudeAiOauth" => {
        "accessToken" => source.oauth_token, "refreshToken" => source.refresh_token,
        "expiresAt" => source.expires_at&.iso8601,
        "subscriptionType" => source.subscription_type, "scopes" => source.scopes
      }.compact))
    end

    def rotation_changed?(native, source)
      parsed = ClaudeCredentials::Secret.parse(native)
      [ parsed.oauth_token, parsed.refresh_token, parsed.expires_at ] !=
        [ source.oauth_token, source.refresh_token, source.expires_at ]
    end

    def validate_rotation(raw, source)
      parsed = ClaudeCredentials::Secret.parse(raw)
      unless parsed.native_credentials_json? && parsed.oauth_token.is_a?(String) && parsed.oauth_token.present? &&
          parsed.refresh_token.is_a?(String) && parsed.refreshable? && parsed.expires_at && parsed.expires_at > Time.current
        raise Error, "invalid_response"
      end

      # The harness replaces the OAuth block; account presentation metadata
      # belongs to the original login and survives a token-only response.
      payload = source.payload.merge(parsed.payload)
      payload["claudeAiOauth"] = source.payload.fetch("claudeAiOauth", {}).merge(parsed.payload.fetch("claudeAiOauth", {}))
      JSON.generate(payload)
    end

    def deadline_expired?
      Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @deadline
    end

    def exchange(directory)
      raise Error, "deadline_exceeded" if deadline_expired?

      # Publish the owned PID before an interrupt can enter cleanup, and reap
      # before releasing it so cancellation cannot orphan or misidentify a child.
      Thread.handle_interrupt(Exception => :never) do
        pid = Process.spawn({ "CLAUDE_CONFIG_DIR" => directory }, RbConfig.ruby,
          "-rbundler/setup", "-e", EXCHANGE, pgroup: true,
          in: File::NULL, out: File::NULL, err: File::NULL)
        begin
          Thread.handle_interrupt(Exception => :immediate) do
            loop do
              completed = Thread.handle_interrupt(Exception => :never) do
                result = Process.waitpid2(pid, Process::WNOHANG)
                pid = nil if result
                result
              end
              if completed
                raise Error, "exchange_failed" unless completed.last.success?

                return
              end
              raise Error, "deadline_exceeded" if deadline_expired?

              sleep 0.05
            end
          end
        ensure
          if pid
            begin
              Process.kill("KILL", -pid)
            rescue Errno::ESRCH
              nil
            end
            Process.waitpid(pid)
          end
        end
      end
    end
  end
end
