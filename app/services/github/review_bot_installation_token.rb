# frozen_string_literal: true

require "faraday"

module Github
  class ReviewBotInstallationToken
    APP_ID = "3340381"
    APP_SLUG = "paid-code-reviewer"
    CREDENTIAL_KEY = :"paid-code-reviewer-private-key"
    API_BASE_URL = "https://api.github.com"

    class Error < StandardError; end
    class ConfigurationError < Error; end
    class NotInstalledError < Error; end

    class ResponseError < Error
      attr_reader :status

      def initialize(message, status:)
        @status = status
        super(message)
      end
    end

    # @spec REVIEW-VERIFY-012
    def self.app_id
      ENV["PAID_CODE_REVIEWER_APP_ID"].presence ||
        Rails.application.credentials.dig(:"paid-code-reviewer-app-id").to_s.strip.presence ||
        APP_ID
    end

    def self.slug
      configured_slug || APP_SLUG
    end

    def self.configured_slug
      ENV["PAID_CODE_REVIEWER_APP_SLUG"].presence&.strip&.downcase.presence ||
        Rails.application.credentials.dig(:"paid-code-reviewer-app-slug").to_s.strip.downcase.presence
    end

    def self.bot_login
      "#{slug}[bot]"
    end

    def self.private_key
      ENV["PAID_CODE_REVIEWER_PRIVATE_KEY"].presence ||
        Rails.application.credentials.dig(CREDENTIAL_KEY).presence
    end

    def self.configured?
      app_id.present? && private_key.present? && private_key_parseable?
    end

    def self.private_key_parseable?
      Github::AppJwt.private_key_parseable?(private_key)
    end

    def self.bot_logins
      current_slug = slug
      [ current_slug, "#{current_slug}[bot]" ].freeze
    end

    def initialize(repo_full_name:)
      @repo_full_name = repo_full_name
    end

    def fetch
      validate_configuration!

      resolved_id = installation_id
      token_response = post("/app/installations/#{resolved_id}/access_tokens")

      token_response.fetch("token")
    rescue KeyError => e
      raise Error, "GitHub review bot token response missing #{e.key}"
    end

    def installation_id
      validate_configuration!

      installation = installation_response
      slug = installation["app_slug"]
      expected_slug = self.class.configured_slug
      if slug.present? && expected_slug.present? && !expected_slug.casecmp?(slug)
        raise ConfigurationError, "The reviewer App slug does not match the GitHub installation. Check the reviewer credentials."
      end
      installation.fetch("id")
    rescue KeyError => e
      raise Error, "GitHub review bot installation response missing #{e.key}"
    end

    private

    attr_reader :repo_full_name

    def validate_configuration!
      return if self.class.configured?

      raise ConfigurationError, "Paid review bot GitHub App is not configured"
    end

    def installation_response
      owner, repo = repo_full_name.split("/", 2)
      get("/repos/#{owner}/#{repo}/installation")
    rescue ResponseError => e
      raise NotInstalledError, "GitHub review bot is not installed on #{repo_full_name}" if e.status == 404

      raise
    end

    def get(path)
      response = connection.get(path) do |request|
        app_headers.each { |key, value| request.headers[key] = value }
      end

      parse_response(response)
    rescue Faraday::Error => e
      raise Error, "GitHub review bot request failed: #{e.message}"
    end

    def post(path)
      response = connection.post(path) do |request|
        app_headers.each { |key, value| request.headers[key] = value }
        request.headers["Content-Type"] = "application/json"
        request.body = "{}"
      end

      parse_response(response)
    rescue Faraday::Error => e
      raise Error, "GitHub review bot request failed: #{e.message}"
    end

    def app_headers
      {
        "Accept" => "application/vnd.github+json",
        "Authorization" => "Bearer #{app_jwt}"
      }
    end

    def app_jwt
      Github::AppJwt.sign(app_id: self.class.app_id, private_key: self.class.private_key)
    end

    def connection
      @connection ||= Faraday.new(url: API_BASE_URL) do |faraday|
        faraday.options.timeout = 30
        faraday.options.open_timeout = 10
      end
    end

    def parse_response(response)
      body = JSON.parse(response.body)
      return body if response.success?

      message = body.is_a?(Hash) ? body["message"] : response.body
      raise ResponseError.new(
        "GitHub review bot request failed (status #{response.status}): #{message}",
        status: response.status
      )
    rescue JSON::ParserError
      raise ResponseError.new(
        "GitHub review bot request returned invalid JSON (status #{response.status})",
        status: response.status
      )
    end
  end
end
