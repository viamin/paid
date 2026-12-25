# frozen_string_literal: true

module AppleVerification
  module ImageBuild
    class Recipe
      # Fail-closed validation of the committed build recipe. Structural or
      # unsafe inputs are errors; inputs an operator still has to record (the
      # approved Xcode artifact checksum) are gaps that block the build without
      # invalidating the recipe.
      # @spec APPLE-IMAGE-001
      # @spec APPLE-IMAGE-002
      # @spec APPLE-IMAGE-004
      class Validator
        DIGEST_PATTERN = /\Asha256:[0-9a-f]{64}\z/
        REGISTRY_REFERENCE_PATTERN = %r{\A[a-z0-9][a-z0-9.-]*\.[a-z]{2,}(?::\d+)?/[a-z0-9._/-]+\z}
        PLUGIN_VERSION_PATTERN = /\A\d+(\.\d+)*\z/
        ENV_NAME_PATTERN = /\A[A-Z][A-Z0-9_]*\z/
        WORKER_NAME_PATTERN = /\A[a-z0-9][a-z0-9-]{2,63}\z/
        TAG_PATTERN = /\A[a-z0-9][a-z0-9._-]{0,63}\z/
        # Runtime admission minimum for cloning a worker (RDR-068). The build
        # must leave at least this much free host disk behind.
        MIN_FREE_DISK_GIB_AFTER_BUILD = 60

        attr_reader :attributes, :errors, :gaps

        def initialize(attributes)
          @attributes = attributes
          @errors = []
          @gaps = []
        end

        def validate!
          validate_shape!
          validate_source!
          validate_builder!
          validate_disk!
          validate_xcode!
          validate_xcodegen!
          validate_guest_executor!
          validate_capabilities!
          validate_variant!
          validate_resources!
          validate_guest_account!
          validate_network!
          validate_registry!
          validate_capacity!
          validate_sanitizer!

          raise Recipe::InvalidRecipeError, error_message unless errors.empty?

          attributes
        end

        private

        def error_message
          "invalid build recipe: #{errors.join('; ')}"
        end

        def validate_shape!
          errors << "version must be 1" unless attributes["version"] == 1
          name = attributes["name"].to_s
          errors << "name must be a lowercase worker name" unless name.match?(WORKER_NAME_PATTERN)
        end

        def validate_source!
          source = section("source")
          return unless source

          require_keys!(source, "source", %w[image digest guest_macos_version guest_macos_build])
          image = source["image"].to_s
          errors << "source image must be a registry reference without a tag" unless image.match?(REGISTRY_REFERENCE_PATTERN)
          errors << "source image must be pinned by digest" if image.split("/", 2).last.to_s.match?(/[@:]/)
          errors << "source digest must be an immutable sha256 digest" unless source["digest"].to_s.match?(DIGEST_PATTERN)
        end

        def validate_builder!
          plugin = section("builder")&.fetch("packer_plugin", nil)
          return unless plugin.is_a?(Hash)

          require_keys!(plugin, "builder.packer_plugin", %w[source version archive_url archive_sha256])
          errors << "builder plugin source must be github.com/cirruslabs/tart" unless plugin["source"] == "github.com/cirruslabs/tart"
          errors << "builder plugin version must be pinned exactly" unless plugin["version"].to_s.match?(PLUGIN_VERSION_PATTERN)
          errors << "builder plugin archive must be an https URL" unless plugin["archive_url"].to_s.start_with?("https://")
          errors << "builder plugin archive must be pinned by digest" unless plugin["archive_sha256"].to_s.match?(DIGEST_PATTERN)
          validate_console!(section("builder")&.fetch("console", nil))
        end

        def validate_console!(console)
          return unless console.is_a?(Hash)

          require_keys!(console, "builder.console", %w[user_env credential_env])
          %w[user_env credential_env].each do |key|
            errors << "builder console #{key} must name an environment variable" unless console[key].to_s.match?(ENV_NAME_PATTERN)
          end
        end

        def validate_disk!
          disk = section("disk")
          return unless disk

          require_keys!(disk, "disk", %w[size_gib recovery_partition])
          errors << "disk size must be a positive integer" unless positive_integer?(disk["size_gib"])
          errors << "disk recovery partition must be kept or relocated" unless %w[keep relocate].include?(disk["recovery_partition"].to_s)
        end

        def validate_xcode!
          xcode = section("toolchain")&.fetch("xcode", nil)
          return unless xcode.is_a?(Hash)

          require_keys!(xcode, "toolchain.xcode", %w[version build sdk_version artifact])
          artifact = xcode["artifact"]
          return unless artifact.is_a?(Hash)

          require_keys!(artifact, "toolchain.xcode.artifact", %w[source path_env])
          errors << "xcode artifact must be operator-provided" unless artifact["source"] == "operator-provided"
          errors << "xcode artifact path must come from an environment variable" unless artifact["path_env"].to_s.match?(ENV_NAME_PATTERN)
          validate_xcode_checksum!(artifact["sha256"])
        end

        def validate_xcode_checksum!(checksum)
          if checksum.nil?
            gaps << "record the approved Xcode artifact checksum in the build recipe before building"
            return
          end
          errors << "xcode artifact checksum must be an immutable sha256 digest" unless checksum.to_s.match?(DIGEST_PATTERN)
        end

        def validate_xcodegen!
          xcodegen = section("toolchain")&.fetch("xcodegen", nil)
          return unless xcodegen.is_a?(Hash)

          require_keys!(xcodegen, "toolchain.xcodegen", %w[version artifact])
          artifact = xcodegen["artifact"]
          return unless artifact.is_a?(Hash)

          require_keys!(artifact, "toolchain.xcodegen.artifact", %w[url sha256])
          errors << "xcodegen artifact must be an https URL" unless artifact["url"].to_s.start_with?("https://")
          errors << "xcodegen artifact must be pinned by digest" unless artifact["sha256"].to_s.match?(DIGEST_PATTERN)
        end

        def validate_guest_executor!
          executor = section("toolchain")&.fetch("guest_executor", nil)
          return unless executor.is_a?(Hash)

          require_keys!(executor, "toolchain.guest_executor", %w[name version artifact protocol_version])
          artifact = executor["artifact"]
          if artifact.is_a?(Hash)
            require_keys!(artifact, "toolchain.guest_executor.artifact", %w[url sha256])
            errors << "guest executor artifact must be an https URL" unless artifact["url"].to_s.start_with?("https://")
            errors << "guest executor artifact must be pinned by digest" unless artifact["sha256"].to_s.match?(DIGEST_PATTERN)
          end
          errors << "guest executor must speak guest protocol version #{GuestProtocol::VERSION}" unless executor["protocol_version"] == GuestProtocol::VERSION
        end

        # The image declares which capabilities it provides and which it does
        # not, so a published image can never claim a capability it lacks.
        def validate_capabilities!
          capabilities = section("capabilities")
          return unless capabilities

          require_keys!(capabilities, "capabilities", %w[provided unavailable])
          %w[provided unavailable].each do |key|
            values = capabilities[key]
            unless values.is_a?(Array) && values.any?
              errors << "capabilities #{key} must declare at least one capability"
              next
            end
            errors << "capabilities #{key} must be lowercase identifiers" unless values.all? { |value| value.to_s.match?(/\A[a-z][a-z0-9_]*\z/) }
          end
          overlap = Array(capabilities["provided"]) & Array(capabilities["unavailable"])
          errors << "capabilities cannot be both provided and unavailable: #{overlap.join(', ')}" if overlap.any?
        end

        def validate_variant!
          variant = section("variant")
          return unless variant

          require_keys!(variant, "variant", %w[id platform simulator_runtimes extra_tools])
          errors << "variant platform must be macos" unless variant["platform"] == "macos"
          runtimes = variant["simulator_runtimes"]
          unless runtimes.is_a?(Array) && runtimes.any?
            errors << "variant must declare the macOS runtime"
            return
          end
          non_macos = runtimes.reject { |runtime| runtime.to_s.start_with?("macOS ") }
          errors << "variant must not ship unrelated simulator runtimes: #{non_macos.join(', ')}" if non_macos.any?
          errors << "variant must not ship unrelated extra tools" unless Array(variant["extra_tools"]).empty?
        end

        def validate_resources!
          resources = section("resources")
          return unless resources

          require_keys!(resources, "resources", %w[cpu_count memory_gib disk_gib max_active_vms])
          %w[cpu_count memory_gib disk_gib].each do |key|
            errors << "resource #{key} must be a positive integer" unless positive_integer?(resources[key])
          end
          errors << "resource max_active_vms must be 1 for the first-release envelope" unless resources["max_active_vms"] == 1
          disk = section("disk")
          errors << "resource disk_gib must match the provisioned disk size" if disk && resources["disk_gib"] != disk["size_gib"]
        end

        def validate_guest_account!
          account = section("guest_account")
          return unless account

          require_keys!(account, "guest_account", %w[name uid admin apple_id personal_data host_credentials persistent_secret_keychain ready_gui_session clipboard_sharing host_shares])
          errors << "guest account uid must be a positive integer" unless positive_integer?(account["uid"])
          {
            "admin" => false,
            "apple_id" => false,
            "personal_data" => false,
            "host_credentials" => false,
            "persistent_secret_keychain" => false,
            "ready_gui_session" => true,
            "clipboard_sharing" => false
          }.each do |key, expected|
            errors << "guest account #{key} must be #{expected}" unless account[key] == expected
          end
          errors << "guest account must not share host paths" unless Array(account["host_shares"]).empty?
        end

        def validate_network!
          network = section("network")
          return unless network

          require_keys!(network, "network", %w[mechanism egress_enforced proxy_relay])
          errors << "network egress must be enforced" unless network["egress_enforced"] == true
          errors << "network must use the paid-egress proxy relay" unless network["proxy_relay"] == "paid-egress"
        end

        def validate_registry!
          registry = section("registry")
          return unless registry

          require_keys!(registry, "registry", %w[reference tag public])
          errors << "registry reference must name a registry repository" unless registry["reference"].to_s.match?(REGISTRY_REFERENCE_PATTERN)
          errors << "registry reference must not carry a tag" if registry["reference"].to_s.split("/", 2).last.to_s.match?(/:/)
          errors << "registry tag must be a lowercase tag" unless registry["tag"].to_s.match?(TAG_PATTERN)
          errors << "registry must be private" unless registry["public"] == false
        end

        def validate_capacity!
          capacity = section("capacity")
          return unless capacity

          require_keys!(capacity, "capacity", %w[min_free_disk_gib_before_build download_gib min_free_disk_gib_after_build])
          errors << "capacity download_gib must be a positive integer" unless positive_integer?(capacity["download_gib"])
          errors << "capacity min_free_disk_gib_before_build must be a positive integer" unless positive_integer?(capacity["min_free_disk_gib_before_build"])
          errors << "capacity min_free_disk_gib_after_build must be a positive integer" unless positive_integer?(capacity["min_free_disk_gib_after_build"])
          errors << "capacity must preserve the #{MIN_FREE_DISK_GIB_AFTER_BUILD} GiB runtime admission minimum" if capacity["min_free_disk_gib_after_build"].to_i < MIN_FREE_DISK_GIB_AFTER_BUILD
          errors << "capacity must require more free disk before the build than after it" if capacity["min_free_disk_gib_before_build"].to_i <= capacity["min_free_disk_gib_after_build"].to_i
        end

        def validate_sanitizer!
          sanitizer = section("sanitizer")
          return unless sanitizer

          validate_sanitizer_paths!(sanitizer, "forbidden_paths") { |path| path.to_s.start_with?("/") }
          validate_sanitizer_paths!(sanitizer, "forbidden_home_paths") { |path| !path.to_s.start_with?("/") && !path.to_s.include?("..") }
        end

        def validate_sanitizer_paths!(sanitizer, key)
          paths = sanitizer[key]
          unless paths.is_a?(Array) && paths.any?
            errors << "sanitizer must declare #{key}"
            return
          end
          errors << "sanitizer #{key} must contain plain paths" unless paths.all? { |path| yield(path) }
        end

        def section(key)
          value = attributes[key]
          unless value.is_a?(Hash)
            errors << "#{key} must be a mapping"
            return nil
          end
          value
        end

        def require_keys!(value, name, keys)
          missing = keys.reject { |key| present?(value[key]) }
          errors << "#{name} is missing required fields: #{missing.join(', ')}" if missing.any?
        end

        def present?(value)
          !value.nil? && value != "" && !(value.is_a?(String) && value.strip.empty?)
        end

        def positive_integer?(value)
          value.is_a?(Integer) && value.positive?
        end
      end
    end
  end
end
