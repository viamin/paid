# frozen_string_literal: true

require "open3"
require "rbconfig"

module AppleVerification
  module ImageBuild
    # Builds the golden macOS worker image with Packer and the pinned Tart
    # plugin. The build refuses to start when the host cannot satisfy the
    # recipe's disk requirements, when an operator input is missing, or when
    # the host is not the Apple Silicon macOS the recipe targets.
    # @spec APPLE-IMAGE-005
    class Build
      TEMPLATE_PATH = "apple/worker/template.pkr.hcl"
      Result = Data.define(:status, :detail, :vm_name)

      BuildError = Class.new(StandardError)

      class << self
        def call(recipe:, shell: AppleVerification::Setup::Shell.new, env: ENV, runner: nil)
          new(recipe: recipe, shell: shell, env: env, runner: runner).call
        end
      end

      def initialize(recipe:, shell:, env:, runner: nil)
        @recipe = recipe
        @shell = shell
        @env = env
        @runner = runner || method(:run_command)
      end

      def call
        return Result.new(status: :gap, detail: "the build recipe is incomplete: #{recipe.gaps.join('; ')}", vm_name: nil) unless recipe.complete?

        missing = missing_operator_inputs
        unless missing.empty?
          return Result.new(status: :gap, detail: "missing operator inputs: #{missing.join(', ')}", vm_name: nil)
        end
        return Result.new(status: :gap, detail: "the image build runs on an Apple Silicon macOS host", vm_name: nil) unless macos_host?

        capacity = Capacity.call(recipe: recipe, shell: shell)
        return Result.new(status: :gap, detail: capacity.detail, vm_name: nil) unless capacity.satisfied?

        detail = runner.call("packer", "build", "-force", template_path)
        Result.new(status: :built, detail: detail, vm_name: recipe.name)
      end

      private

      attr_reader :recipe, :shell, :env

      def macos_host?
        !!(RbConfig::CONFIG["host_os"] =~ /darwin/)
      end

      def missing_operator_inputs
        operator_inputs.reject { |name| env[name].to_s.strip != "" }
      end

      def operator_inputs
        [
          recipe.builder.dig("console", "user_env"),
          recipe.builder.dig("console", "credential_env"),
          recipe.xcode.dig("artifact", "path_env")
        ].compact
      end

      def template_path
        Rails.root.join(TEMPLATE_PATH).to_s
      end

      def run_command(*argv)
        # Tart prunes other images to make room unless this is set. The build
        # never reclaims another image to satisfy its own disk requirement.
        stdout, stderr, status = Open3.capture3({ "TART_NO_AUTO_PRUNE" => "1" }, *argv)
        raise BuildError, "#{argv.join(' ')} failed: #{stderr.to_s.strip}" unless status.success?

        stdout.to_s.strip
      end
    end
  end
end
