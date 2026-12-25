# frozen_string_literal: true

require "open3"
require "tmpdir"

module AppleVerification
  module ImageBuild
    # Runs the toolchain smoke checks in a disposable clone of the golden
    # image and assembles the build report the publication step consumes.
    # The golden image is only read: its digest is compared before and after
    # the smoke so an unchanged golden image is part of the evidence.
    # @spec APPLE-IMAGE-006
    class Smoke
      SCRIPT_PATH = "apple/worker/smoke.sh"
      SCRATCH_VM_SUFFIX = "-smoke"
      # Each provided capability is proven by one observed guest fact.
      CAPABILITY_FACTS = {
        "macos_sdk" => "sdk_version",
        "xcode_build" => "xcode_version",
        "xcode_test" => "xcode_build",
        "macos_app_capture" => "sdk_version",
        "xcodegen" => "xcodegen_version",
        "guest_executor_rpc" => "executor_version"
      }.freeze
      REQUIRED_FACTS = %w[macos_version macos_build xcode_version xcode_build sdk_version xcodegen_version executor_version simulator_runtimes].freeze

      SmokeError = Class.new(StandardError)

      class << self
        def call(recipe:, shell: AppleVerification::Setup::Shell.new, runner: nil)
          new(recipe: recipe, shell: shell, runner: runner).call
        end
      end

      def initialize(recipe:, shell:, runner: nil)
        @recipe = recipe
        @shell = shell
        @runner = runner || method(:run_script)
      end

      def call
        digest_before = golden_digest
        facts = collect_facts
        digest_after = golden_digest
        unchanged = digest_before.present? && digest_before == digest_after
        capabilities, missing = classify_capabilities(facts)
        build_report(
          capabilities: capabilities, missing: missing, facts: facts,
          unchanged: unchanged, digest: digest_before
        )
      end

      private

      attr_reader :recipe, :shell, :runner

      def collect_facts
        Dir.mktmpdir("paid-apple-image-smoke") do |dir|
          facts_file = File.join(dir, "facts.tsv")
          runner.call(script_path, facts_file: facts_file)
          parse_facts(facts_file)
        end
      end

      def parse_facts(path)
        File.readlines(path).filter_map do |line|
          key, value = line.chomp.split("\t", 2)
          next nil if value.nil? || value.empty?

          [ key, value ]
        end.to_h
      end

      def classify_capabilities(facts)
        provided = recipe.capabilities.fetch("provided")
        unavailable = recipe.capabilities.fetch("unavailable")
        missing = unavailable.dup
        supported = provided.select do |capability|
          fact = CAPABILITY_FACTS[capability]
          if fact.nil? || facts[fact].blank?
            missing << capability
            false
          else
            true
          end
        end
        [ supported, missing.uniq ]
      end

      def build_report(capabilities:, missing:, facts:, unchanged:, digest:)
        scenarios = build_scenarios(facts: facts, unchanged: unchanged, capabilities: capabilities, missing: missing)
        {
          "recipe_sha256" => recipe.sha256,
          "golden_vm" => recipe.name,
          "golden_digest" => "sha256:#{digest}",
          "golden_digest_scheme" => Publication::IMAGE_DIGEST_SCHEME,
          "toolchain" => toolchain(facts),
          "capabilities" => capabilities,
          "missing_capabilities" => missing,
          "smoke_test" => {
            "passed" => scenarios.all? { |scenario| scenario["status"] == "passed" },
            "scenarios" => scenarios
          }
        }
      end

      def build_scenarios(facts:, unchanged:, capabilities:, missing:)
        [
          {
            "id" => "toolchain",
            "status" => REQUIRED_FACTS.all? { |fact| facts[fact].present? } ? "passed" : "failed",
            "detail" => "the disposable clone reported the pinned toolchain facts"
          },
          {
            "id" => "capabilities_provided",
            "status" => capabilities.size == recipe.capabilities.fetch("provided").size ? "passed" : "failed",
            "detail" => "capabilities: #{capabilities.join(', ')}"
          },
          {
            "id" => "capabilities_unavailable",
            "status" => macos_only?(facts) ? "passed" : "failed",
            "detail" => "unavailable capabilities: #{missing.join(', ')}"
          },
          {
            "id" => "golden_image_unchanged",
            "status" => unchanged ? "passed" : "failed",
            "detail" => "the golden image digest is unchanged after the smoke"
          },
          {
            "id" => "missing_capability_refused",
            "status" => generated_project_refused? ? "passed" : "failed",
            "detail" => "the closed guest protocol refuses an operation the image does not provide"
          }
        ]
      end

      # The generated-project operation belongs to the generated-project
      # operation work and is not admitted by the closed guest protocol. The
      # smoke proves the missing capability is refused instead of executed.
      def generated_project_refused?
        GuestProtocol.validate!(
          "version" => GuestProtocol::VERSION,
          "operations" => [ { "type" => "generate_xcode_project", "payload" => { "project" => "project.yml" } } ]
        )
        false
      rescue GuestProtocol::UnsupportedOperationError
        true
      end

      # The published variant is macOS-only: an iOS-family runtime in the image
      # means the image does not match the recipe.
      def macos_only?(facts)
        runtimes = facts.fetch("simulator_runtimes", "").split(",").map(&:strip)
        runtimes.any? && runtimes.all? { |runtime| runtime.start_with?("macOS ") }
      end

      def toolchain(facts)
        {
          "macos_version" => facts["macos_version"],
          "macos_build" => facts["macos_build"],
          "xcode_version" => facts["xcode_version"],
          "xcode_build" => facts["xcode_build"],
          "sdk_versions" => [ facts["sdk_version"] ].compact,
          "simulator_runtimes" => facts.fetch("simulator_runtimes", "").split(",").map(&:strip),
          "executor_version" => facts["executor_version"],
          "xcodegen_version" => facts["xcodegen_version"]
        }
      end

      def golden_digest
        shell.vm_dir_digest(recipe.name)
      end

      def script_path
        Rails.root.join(SCRIPT_PATH).to_s
      end

      def run_script(path, facts_file:)
        stdout, stderr, status = Open3.capture3(
          { "GOLDEN_VM" => recipe.name, "SCRATCH_VM" => "#{recipe.name}#{SCRATCH_VM_SUFFIX}", "FACTS_FILE" => facts_file },
          path
        )
        raise SmokeError, "#{path} failed: #{stderr.to_s.strip}" unless status.success?

        stdout.to_s.strip
      end
    end
  end
end
