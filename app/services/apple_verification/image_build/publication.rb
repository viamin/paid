# frozen_string_literal: true

module AppleVerification
  module ImageBuild
    # Binds a published registry artifact to the existing AppleVerificationImage
    # identity contract. The image digest column keeps the scheme the operator
    # setup preflight recomputes on the host (a digest over the local Tart VM
    # directory tree); the registry artifact identity is recorded separately in
    # the provenance so the two schemes are never treated as interchangeable.
    # @spec APPLE-IMAGE-007
    # @spec APPLE-IMAGE-008
    class Publication
      DIGEST_PATTERN = /\Asha256:[0-9a-f]{64}\z/
      IMAGE_DIGEST_SCHEME = "vm_directory_tree"
      REGISTRY_DIGEST_SCHEME = "oci_manifest"
      REPORT_KEYS = %w[recipe_sha256 golden_vm golden_digest golden_digest_scheme registry toolchain capabilities missing_capabilities smoke_test].freeze
      TOOLCHAIN_KEYS = %w[macos_version macos_build xcode_version xcode_build sdk_versions simulator_runtimes executor_version xcodegen_version].freeze

      InvalidPublicationError = Class.new(ArgumentError)

      def self.call(account:, recipe:, report:, guest_executor_url:)
        new(account: account, recipe: recipe, report: report, guest_executor_url: guest_executor_url).call
      end

      def initialize(account:, recipe:, report:, guest_executor_url:)
        @account = account
        @recipe = recipe
        @report = report.deep_stringify_keys
        @guest_executor_url = guest_executor_url.to_s
      end

      def call
        validate!
        AppleVerificationImage.create!(attributes)
      end

      def attributes
        {
          account: account,
          name: recipe.name,
          digest: report.fetch("golden_digest"),
          toolchain: report.fetch("toolchain"),
          resources: recipe.resources.except("max_active_vms"),
          network_capability: recipe.network,
          gui_account: recipe.guest_account,
          smoke_test: report.fetch("smoke_test"),
          provenance: provenance
        }
      end

      private

      attr_reader :account, :recipe, :report, :guest_executor_url

      def validate!
        validate_report!
        validate_recipe_binding!
        validate_digest_schemes!
        validate_registry!
        validate_toolchain!
        validate_capabilities!
        validate_smoke_test!
        validate_executor_url!
      end

      def validate_report!
        missing = REPORT_KEYS.reject { |key| report.key?(key) }
        raise InvalidPublicationError, "build report is missing required fields: #{missing.join(', ')}" if missing.any?
      end

      # The published image is bound to the committed recipe that produced it.
      def validate_recipe_binding!
        return if report.fetch("recipe_sha256") == recipe.sha256

        raise InvalidPublicationError, "build report does not match the committed build recipe"
      end

      def validate_digest_schemes!
        scheme = report.fetch("golden_digest_scheme")
        unless scheme == IMAGE_DIGEST_SCHEME
          raise InvalidPublicationError, "image digest must use the #{IMAGE_DIGEST_SCHEME} scheme, not #{scheme}"
        end
        return if report.fetch("golden_digest").to_s.match?(DIGEST_PATTERN)

        raise InvalidPublicationError, "image digest must be an immutable sha256 digest"
      end

      def validate_registry!
        registry = report.fetch("registry")
        unless registry["reference"] == recipe.registry.fetch("reference") && registry["tag"] == recipe.registry.fetch("tag")
          raise InvalidPublicationError, "build report publishes to a registry or tag the recipe does not approve"
        end
        unless registry["digest_scheme"] == REGISTRY_DIGEST_SCHEME
          raise InvalidPublicationError, "registry digest must use the #{REGISTRY_DIGEST_SCHEME} scheme"
        end
        return if registry["digest"].to_s.match?(DIGEST_PATTERN)

        raise InvalidPublicationError, "registry digest must be an immutable sha256 digest"
      end

      # The observed toolchain must be the toolchain the recipe declares.
      def validate_toolchain!
        observed = report.fetch("toolchain")
        missing = TOOLCHAIN_KEYS.reject { |key| observed.key?(key) }
        raise InvalidPublicationError, "build report toolchain is missing: #{missing.join(', ')}" if missing.any?

        expected = expected_toolchain
        mismatched = expected.reject { |key, value| observed[key] == value }
        return if mismatched.empty?

        raise InvalidPublicationError, "build report toolchain does not match the recipe: #{mismatched.keys.join(', ')}"
      end

      def expected_toolchain
        {
          "macos_version" => recipe.source.fetch("guest_macos_version"),
          "macos_build" => recipe.source.fetch("guest_macos_build"),
          "xcode_version" => recipe.xcode.fetch("version"),
          "xcode_build" => recipe.xcode.fetch("build"),
          "sdk_versions" => [ recipe.xcode.fetch("sdk_version") ],
          "simulator_runtimes" => recipe.variant.fetch("simulator_runtimes"),
          "executor_version" => recipe.guest_executor.fetch("version"),
          "xcodegen_version" => recipe.xcodegen.fetch("version")
        }
      end

      # An image can only claim the capabilities the recipe declares it
      # provides, and it must report the capabilities it does not provide.
      def validate_capabilities!
        capabilities = Array(report.fetch("capabilities"))
        missing = Array(report.fetch("missing_capabilities"))
        provided = recipe.capabilities.fetch("provided")
        unavailable = recipe.capabilities.fetch("unavailable")

        claimed = capabilities & unavailable
        unless claimed.empty?
          raise InvalidPublicationError, "build report claims capabilities the image does not provide: #{claimed.join(', ')}"
        end
        unknown = capabilities - provided - unavailable
        unless unknown.empty?
          raise InvalidPublicationError, "build report claims capabilities the recipe does not provide: #{unknown.join(', ')}"
        end
        uncovered = unavailable - missing
        return if uncovered.empty?

        raise InvalidPublicationError, "build report does not report the unavailable capabilities: #{uncovered.join(', ')}"
      end

      def validate_smoke_test!
        smoke_test = report.fetch("smoke_test")
        return if smoke_test["passed"] == true

        raise InvalidPublicationError, "only a smoke-tested build report can be published"
      end

      def validate_executor_url!
        uri = URI.parse(guest_executor_url)
        return if uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.blank? && uri.query.nil? && uri.fragment.nil?

        raise InvalidPublicationError, "guest executor URL must be a credential-free HTTPS URL"
      rescue URI::InvalidURIError
        raise InvalidPublicationError, "guest executor URL must be a credential-free HTTPS URL"
      end

      def provenance
        {
          "guest_executor_url" => guest_executor_url,
          "registry" => report.dig("registry", "reference"),
          "registry_tag" => report.dig("registry", "tag"),
          "registry_digest" => report.dig("registry", "digest"),
          "registry_digest_scheme" => REGISTRY_DIGEST_SCHEME,
          "image_digest_scheme" => IMAGE_DIGEST_SCHEME,
          "recipe_path" => Recipe::DEFAULT_PATH,
          "recipe_sha256" => recipe.sha256,
          "source_image" => recipe.source.fetch("image"),
          "source_digest" => recipe.source.fetch("digest"),
          "packer_plugin_version" => recipe.builder.dig("packer_plugin", "version"),
          "disk_gib" => recipe.disk.fetch("size_gib"),
          "recovery_partition" => recipe.disk.fetch("recovery_partition"),
          "capabilities" => report.fetch("capabilities"),
          "missing_capabilities" => report.fetch("missing_capabilities")
        }
      end
    end
  end
end
