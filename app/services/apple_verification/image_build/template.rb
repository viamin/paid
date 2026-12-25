# frozen_string_literal: true

module AppleVerification
  module ImageBuild
    # Renders the Packer template for the worker image from the committed
    # recipe. The rendered template is committed next to the recipe, and the
    # two are compared in the specs so the pinned inputs cannot drift from the
    # template that actually runs.
    # @spec APPLE-IMAGE-003
    class Template
      DEFAULT_PATH = "apple/worker/template.pkr.hcl"
      PROVISION_SCRIPTS = %w[
        00-verify-inputs.sh
        10-install-xcode.sh
        20-install-xcodegen.sh
        30-install-guest-executor.sh
        40-configure-guest-account.sh
        50-sanitize-image.sh
      ].freeze
      XCODE_ARTIFACT_DESTINATION = "/tmp/paid-xcode-artifact.xip"

      def self.call(recipe:)
        new(recipe: recipe).call
      end

      def initialize(recipe:)
        @recipe = recipe
      end

      def call
        <<~HCL
          packer {
            required_plugins {
              tart = {
                version = "#{plugin_version}"
                source  = "#{plugin_source}"
              }
            }
          }

          variable "console_user" {
            type        = string
            default     = env("#{console_user_env}")
            description = "Console login of the vanilla source image."
          }

          variable "console_credential" {
            type        = string
            default     = env("#{console_credential_env}")
            description = "Console credential of the vanilla source image."
          }

          variable "xcode_artifact_path" {
            type        = string
            default     = env("#{xcode_artifact_path_env}")
            description = "Local path to the operator-provided Xcode artifact."
          }

          source "tart-cli" "worker" {
            vm_base_name       = "#{source_reference}"
            vm_name            = "#{vm_name}"
            cpu_count          = #{cpu_count}
            memory_gb          = #{memory_gib}
            disk_size_gb       = #{disk_size_gib}
            recovery_partition = "#{recovery_partition}"
            ssh_username       = var.console_user
            ssh_password       = var.console_credential
            ssh_timeout        = "900s"
            headless           = true
            always_pull        = true
            run_extra_args     = ["--net-softnet"]
          }

          build {
            sources = ["source.tart-cli.worker"]

            provisioner "file" {
              source      = "${var.xcode_artifact_path}"
              destination = "#{XCODE_ARTIFACT_DESTINATION}"
            }

            provisioner "shell" {
              environment_vars = [#{environment_vars.map { |entry| "\"#{entry}\"" }.join(", ")}]
              scripts         = [#{provision_script_list}]
            }
          }
        HCL
      end

      private

      attr_reader :recipe

      def plugin_source
        recipe.builder.dig("packer_plugin", "source")
      end

      def plugin_version
        recipe.builder.dig("packer_plugin", "version")
      end

      def source_reference
        "#{recipe.source.fetch('image')}@#{recipe.source.fetch('digest')}"
      end

      def vm_name
        recipe.name
      end

      def cpu_count
        recipe.resources.fetch("cpu_count")
      end

      def memory_gib
        recipe.resources.fetch("memory_gib")
      end

      def disk_size_gib
        recipe.disk.fetch("size_gib")
      end

      def recovery_partition
        recipe.disk.fetch("recovery_partition")
      end

      def console_user_env
        recipe.builder.dig("console", "user_env")
      end

      def console_credential_env
        recipe.builder.dig("console", "credential_env")
      end

      def xcode_artifact_path_env
        recipe.xcode.dig("artifact", "path_env")
      end

      def environment_vars
        [
          "RECIPE_SHA256=#{recipe.sha256}",
          "SOURCE_MACOS_VERSION=#{recipe.source.fetch('guest_macos_version')}",
          "SOURCE_MACOS_BUILD=#{recipe.source.fetch('guest_macos_build')}",
          "XCODE_VERSION=#{recipe.xcode.fetch('version')}",
          "XCODE_BUILD=#{recipe.xcode.fetch('build')}",
          "XCODE_SDK_VERSION=#{recipe.xcode.fetch('sdk_version')}",
          "XCODE_ARTIFACT_PATH=#{XCODE_ARTIFACT_DESTINATION}",
          "XCODE_ARTIFACT_SHA256=#{recipe.xcode.dig('artifact', 'sha256')}",
          "XCODEGEN_VERSION=#{recipe.xcodegen.fetch('version')}",
          "XCODEGEN_URL=#{recipe.xcodegen.dig('artifact', 'url')}",
          "XCODEGEN_SHA256=#{recipe.xcodegen.dig('artifact', 'sha256')}",
          "GUEST_EXECUTOR_NAME=#{recipe.guest_executor.fetch('name')}",
          "GUEST_EXECUTOR_VERSION=#{recipe.guest_executor.fetch('version')}",
          "GUEST_EXECUTOR_URL=#{recipe.guest_executor.dig('artifact', 'url')}",
          "GUEST_EXECUTOR_SHA256=#{recipe.guest_executor.dig('artifact', 'sha256')}",
          "GUEST_EXECUTOR_PROTOCOL_VERSION=#{recipe.guest_executor.fetch('protocol_version')}",
          "GUEST_ACCOUNT_NAME=#{recipe.guest_account.fetch('name')}",
          "GUEST_ACCOUNT_UID=#{recipe.guest_account.fetch('uid')}",
          "DISK_SIZE_GIB=#{recipe.disk.fetch('size_gib')}",
          "RECOVERY_PARTITION=#{recipe.disk.fetch('recovery_partition')}",
          "SANITIZER_PATHS=#{recipe.sanitizer.fetch('forbidden_paths').join(',')}",
          "SANITIZER_HOME_PATHS=#{recipe.sanitizer.fetch('forbidden_home_paths').join(',')}"
        ]
      end

      def provision_script_list
        PROVISION_SCRIPTS.map { |script| "\"${path.root}/provision/#{script}\"" }.join(", ")
      end
    end
  end
end
