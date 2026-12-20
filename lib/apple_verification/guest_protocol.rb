# frozen_string_literal: true

module AppleVerification
  # @spec APPLE-VERIFY-003
  # @spec APPLE-VERIFY-004
  # @spec APPLE-VERIFY-006
  class GuestProtocol
    VERSION = 1
    OPERATION_TYPES = %w[materialize_source generate_xcode_project resolve_swift_packages inspect_xcode build test boot_simulator install_app launch_app ui_action capture collect_diagnostics export_artifacts].freeze
    SHELL_FIELDS = %w[command shell script executable].freeze
    CAPTURE_STAGES = %w[launch readiness action selection export].freeze
    ROOT_FIELDS = %w[version source_lanes operations].freeze
    OPERATION_FIELDS = %w[type payload].freeze
    OPERATION_OPTIONAL_FIELDS = %w[required].freeze
    XCODE_CONTAINER_FIELDS = %w[project workspace].freeze
    PAYLOAD_FIELDS = {
      "materialize_source" => %w[digest],
      "generate_xcode_project" => %w[spec],
      "resolve_swift_packages" => [],
      "inspect_xcode" => %w[scheme],
      "build" => %w[scheme],
      "test" => %w[scheme],
      "boot_simulator" => %w[destination],
      "install_app" => %w[bundle_id],
      "launch_app" => %w[bundle_id],
      "capture" => %w[platform target name],
      "collect_diagnostics" => [],
      "export_artifacts" => []
    }.freeze
    # Fields required in addition to "action", specific to each declarative UI action.
    UI_ACTION_FIELDS = {
      "tap" => %w[accessibility_id],
      "type" => %w[accessibility_id text],
      "select" => %w[accessibility_id value],
      "wait_for_accessibility_id" => %w[accessibility_id],
      "wait_for_process" => %w[process],
      "wait_for_window" => %w[window],
      "wait" => %w[seconds],
      "rotate_simulator" => %w[orientation],
      "resize_window" => %w[width height]
    }.freeze
    UI_ACTION_OPTIONAL_FIELDS = %w[timeout_seconds].freeze

    UnsupportedVersionError = Class.new(ArgumentError)
    UnsupportedOperationError = Class.new(ArgumentError)
    InvalidManifestError = Class.new(ArgumentError)
    ArbitraryShellError = Class.new(ArgumentError)

    class << self
      def validate!(manifest)
        validate_root!(manifest)
        manifest.fetch("operations").each { |operation| validate_operation!(operation) }
        manifest
      end

      def capture_failure(platform:, target:, stage:, message:)
        validate_capture!(platform, target, stage)
        { "status" => "failed", "failure_class" => "capture_#{stage}", "platform" => platform, "target" => target, "message" => message.to_s }
      end

      private

      def validate_root!(manifest)
        raise InvalidManifestError, "manifest must be an object" unless manifest.is_a?(Hash)
        unexpected_fields = manifest.keys.map(&:to_s) - ROOT_FIELDS
        raise InvalidManifestError, "manifest contains unsupported fields: #{unexpected_fields.join(', ')}" if unexpected_fields.any?
        raise InvalidManifestError, "manifest is missing required fields: version, operations" unless manifest.key?("version") && manifest.key?("operations")
        raise UnsupportedVersionError, "unsupported guest protocol version" unless manifest["version"] == VERSION
        raise InvalidManifestError, "operations must be an array" unless manifest["operations"].is_a?(Array)
        AppleVerificationWorkers.validate_lanes!(manifest.fetch("source_lanes")) if manifest.key?("source_lanes")
      end

      def validate_operation!(operation)
        raise InvalidManifestError, "operation must be an object" unless operation.is_a?(Hash)

        type = operation["type"]
        raise UnsupportedOperationError, "unsupported guest operation #{type.inspect}" unless OPERATION_TYPES.include?(type)
        validate_fields!(operation, OPERATION_FIELDS, "operation", optional_fields: OPERATION_OPTIONAL_FIELDS)
        validate_required!(operation)
        validate_payload!(type, operation["payload"])
        validate_generation_payload!(operation.fetch("payload")) if type == "generate_xcode_project"
        validate_capture_payload!(operation.fetch("payload")) if type == "capture"
      end

      def validate_payload!(type, payload)
        raise InvalidManifestError, "operation payload must be an object" unless payload.is_a?(Hash)
        raise ArbitraryShellError, "guest operations cannot contain shell text" if shell_field?(payload)

        return validate_ui_action_payload!(payload) if type == "ui_action"

        return validate_xcode_payload!(type, payload) if xcode_operation?(type)

        validate_fields!(payload, PAYLOAD_FIELDS.fetch(type), "#{type} payload")
      end

      def validate_required!(operation)
        return unless operation.key?("required")
        return if [ true, false ].include?(operation["required"])

        raise InvalidManifestError, "operation required must be true or false"
      end

      def xcode_operation?(type)
        type.in?(%w[build test])
      end

      def validate_xcode_payload!(type, payload)
        optional_fields = XCODE_CONTAINER_FIELDS
        optional_fields += [ "test_plan" ] if type == "test"
        validate_fields!(payload, PAYLOAD_FIELDS.fetch(type), "#{type} payload", optional_fields:)
        validate_xcode_target!(payload)
      end

      def validate_xcode_target!(payload)
        return unless payload.key?("project") && payload.key?("workspace")

        raise InvalidManifestError, "Xcode operation must not contain both project and workspace"
      end

      def validate_generation_payload!(payload)
        return if payload["spec"] == "project.yml"

        raise InvalidManifestError, "Xcode generation spec must be project.yml"
      end

      def validate_fields!(value, allowed_fields, name, optional_fields: [])
        unexpected_fields = value.keys.map(&:to_s) - allowed_fields - optional_fields
        missing_fields = allowed_fields - value.keys.map(&:to_s)
        return if unexpected_fields.empty? && missing_fields.empty?

        if unexpected_fields.any?
          raise InvalidManifestError, "#{name} contains unsupported fields: #{unexpected_fields.join(', ')}"
        end

        raise InvalidManifestError, "#{name} is missing required fields: #{missing_fields.join(', ')}"
      end

      def shell_field?(value)
        case value
        when Hash
          value.any? { |key, nested| SHELL_FIELDS.include?(key.to_s) || shell_field?(nested) }
        when Array
          value.any? { |item| shell_field?(item) }
        else
          false
        end
      end

      def validate_ui_action_payload!(payload)
        action = payload["action"]
        raise InvalidManifestError, "unsupported declarative UI action" unless UI_ACTION_FIELDS.key?(action)

        validate_fields!(payload, %w[action] + UI_ACTION_FIELDS.fetch(action), "ui_action payload for #{action}", optional_fields: UI_ACTION_OPTIONAL_FIELDS)
      end

      def validate_capture_payload!(payload)
        validate_capture!(payload["platform"], payload["target"], "export")
      end

      def validate_capture!(platform, target, stage)
        valid_target = (platform == "ios" || platform == "ipados") && target == "simulator_screen" || platform == "macos" && target == "app_window"
        raise InvalidManifestError, "unsupported capture platform or target" unless valid_target
        raise InvalidManifestError, "unsupported capture failure stage" unless CAPTURE_STAGES.include?(stage)
      end
    end
  end
end
