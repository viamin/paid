# frozen_string_literal: true

require "rbconfig"
require "tmpdir"
require "timeout"

module Runners
  # Isolates the harness's process-global Claude store from Rails requests.
  # @spec SUBSCRIPTION-RUNNER-AUTH-019
  class RefreshClaudeCredential
    TIMEOUT_SECONDS = 45
    MAX_NATIVE_BYTES = 1024 * 1024
    MAX_FAILURE_BYTES = 4096
    ERROR_CATEGORIES = %w[authentication transport rate_limited service_unavailable credential_refresh unsupported malformed_response].freeze
    ERROR_CODES = %w[timeout transport_failure throttled provider_unavailable provider_rejected invalid_refresh_token
      refresh_token_reused refresh_token_revoked refresh_token_expired missing_refresh_token unsupported_capability
      malformed_token_response].freeze
    EXCHANGE = <<~'RUBY'.freeze
      require "agent_harness"
      require "json"
      begin
        AgentHarness::Authentication.exchange_refresh_token(:claude)
      rescue AgentHarness::Error => error
        if AgentHarness.const_defined?(:CredentialRefreshError, false)
          metadata = %i[error_category error_code retryable retry_after].to_h do |field|
            [ field, error.respond_to?(field) ? error.public_send(field) : nil ]
          end
          path = File.join(ENV.fetch("CLAUDE_CONFIG_DIR"), "refresh-result.json")
          File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write(JSON.generate(metadata))
          end
        end
        exit 1
      end
    RUBY

    class Error < StandardError
      attr_reader :error_category, :error_code, :retryable, :retry_after

      def initialize(error_code = "exchange_failed", error_category: nil, retryable: false, retry_after: nil)
        @error_code = error_code
        @error_category = error_category
        @retryable = retryable
        @retry_after = retry_after
        super(error_code)
      end
    end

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
        Thread.handle_interrupt(Timeout::Error => :never, Timeout::ExitException => :never, SignalException => :never) do
          begin
            Thread.handle_interrupt(Timeout::Error => :immediate, Timeout::ExitException => :immediate, SignalException => :immediate) do
              exchange(directory)
            end
          rescue StandardError, Timeout::ExitException, SignalException => error
            exchange_error = error
          end
          # A rotated native file can commit before the child reports completion.
          # Preserve that grant without replaying its one-use provider exchange.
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
            metadata: ManagedCredentialLifecycle.metadata_with_stable_origin(credential).merge("source" => "server_refresh",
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

    def exchange_failure(directory)
      raw = File.binread(File.join(directory, "refresh-result.json"), MAX_FAILURE_BYTES + 1)
      return Error.new("exchange_failed") if raw.bytesize > MAX_FAILURE_BYTES

      metadata = JSON.parse(raw)
      valid = metadata.is_a?(Hash) && ERROR_CATEGORIES.include?(metadata["error_category"]) &&
        ERROR_CODES.include?(metadata["error_code"]) && [ true, false ].include?(metadata["retryable"])
      retry_after = metadata["retry_after"] if metadata.is_a?(Hash)
      valid &&= retry_after.nil? || (retry_after.is_a?(Integer) && retry_after.between?(0, 3600))
      return Error.new("exchange_failed") unless valid

      Error.new(metadata.fetch("error_code"), error_category: metadata.fetch("error_category"),
        retryable: metadata.fetch("retryable"), retry_after: retry_after)
    rescue JSON::ParserError, SystemCallError
      Error.new("exchange_failed")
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
                raise exchange_failure(directory) unless completed.last.success?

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
