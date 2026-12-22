# frozen_string_literal: true

require "uri"

module AppleVerification
  module Deployment
    # Portable service-manager input for the trusted host and guest executor.
    # It deliberately carries references rather than credentials or commands.
    # @spec APPLE-SETUP-008
    class Declaration
      DIGEST_PATTERN = /\Asha256:[0-9a-f]{64}\z/
      SECRET_REFERENCE_PATTERN = /\Asecret:\/\/[a-z0-9][a-z0-9._\/-]*\z/i
      MANAGED_STORAGE_ROOT = "/var/lib/paid"
      FIELDS = %w[version service_identity image_digest guest_executor secret_references storage_root capacity network].freeze
      GUEST_EXECUTOR_FIELDS = %w[endpoint version protocol_version].freeze
      SECRET_FIELDS = %w[host_service_token guest_executor_token].freeze
      CAPACITY_FIELDS = %w[cpu_cores memory_mib max_active_vms].freeze
      NETWORK_FIELDS = %w[proxy_relay].freeze

      InvalidDeclarationError = Class.new(ArgumentError)

      attr_reader :attributes

      def initialize(attributes)
        @attributes = normalize(attributes)
        validate!
      end

      def image_digest
        attributes.fetch("image_digest")
      end

      def readiness
        {
          "image_digest" => image_digest,
          "guest_executor_version" => guest_executor.fetch("version"),
          "guest_protocol_version" => guest_executor.fetch("protocol_version")
        }
      end

      private

      def normalize(value)
        raise InvalidDeclarationError, "deployment declaration must be an object" unless value.is_a?(Hash)

        value.deep_stringify_keys
      end

      def validate!
        validate_fields!(attributes, FIELDS, "deployment declaration")
        validate_version!
        validate_service_identity!
        validate_image_digest!
        validate_guest_executor!
        validate_secret_references!
        validate_storage_root!
        validate_capacity!
        validate_network!
      end

      def validate_version!
        raise InvalidDeclarationError, "deployment declaration version must be 1" unless attributes["version"] == 1
      end

      def validate_service_identity!
        identity = attributes["service_identity"].to_s
        return if identity.match?(/\A[a-z][a-z0-9._-]{2,63}\z/)

        raise InvalidDeclarationError, "service identity is invalid"
      end

      def validate_image_digest!
        raise InvalidDeclarationError, "image digest must be an immutable SHA-256 digest" unless attributes["image_digest"].to_s.match?(DIGEST_PATTERN)
      end

      def validate_guest_executor!
        validate_fields!(guest_executor, GUEST_EXECUTOR_FIELDS, "guest executor")
        uri = URI.parse(guest_executor.fetch("endpoint"))
        unless uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.blank? && uri.query.nil? && uri.fragment.nil?
          raise InvalidDeclarationError, "guest executor endpoint must be credential-free HTTPS"
        end
        raise InvalidDeclarationError, "guest executor version is required" if guest_executor.fetch("version").to_s.blank?
        return if guest_executor.fetch("protocol_version") == GuestProtocol::VERSION

        raise InvalidDeclarationError, "guest executor protocol version must be #{GuestProtocol::VERSION}"
      rescue URI::InvalidURIError
        raise InvalidDeclarationError, "guest executor endpoint must be credential-free HTTPS"
      end

      def validate_secret_references!
        validate_fields!(secret_references, SECRET_FIELDS, "secret references")
        return if secret_references.values.all? { |reference| reference.to_s.match?(SECRET_REFERENCE_PATTERN) }

        raise InvalidDeclarationError, "secret references must use secret:// references"
      end

      def validate_storage_root!
        root = File.expand_path(attributes["storage_root"].to_s)
        return if root.start_with?("#{MANAGED_STORAGE_ROOT}/")

        raise InvalidDeclarationError, "storage root must be under /var/lib/paid"
      rescue ArgumentError
        raise InvalidDeclarationError, "storage root must be under /var/lib/paid"
      end

      def validate_capacity!
        validate_fields!(capacity, CAPACITY_FIELDS, "capacity")
        return if capacity.values.all? { |value| value.is_a?(Integer) && value.positive? }

        raise InvalidDeclarationError, "capacity values must be positive integers"
      end

      def validate_network!
        validate_fields!(network, NETWORK_FIELDS, "network")
        return if network.fetch("proxy_relay") == "paid-egress"

        raise InvalidDeclarationError, "network must use the paid-egress proxy relay"
      end

      def validate_fields!(value, fields, name)
        raise InvalidDeclarationError, "#{name} must be an object" unless value.is_a?(Hash)

        unknown = value.keys - fields
        missing = fields - value.keys
        raise InvalidDeclarationError, "#{name} contains unsupported fields: #{unknown.join(', ')}" if unknown.any?
        raise InvalidDeclarationError, "#{name} is missing required fields: #{missing.join(', ')}" if missing.any?
      end

      def guest_executor
        attributes.fetch("guest_executor")
      end

      def secret_references
        attributes.fetch("secret_references")
      end

      def capacity
        attributes.fetch("capacity")
      end

      def network
        attributes.fetch("network")
      end
    end
  end
end
