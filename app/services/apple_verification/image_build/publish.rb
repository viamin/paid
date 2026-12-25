# frozen_string_literal: true

require "open3"

module AppleVerification
  module ImageBuild
    # Publishes the golden image to the approved private registry and records
    # it as a candidate Apple verification image. The registry artifact
    # identity is bound to the image identity contract explicitly, and the
    # recorded image stays a candidate: promotion and project rollout remain
    # their own approval gates.
    # @spec APPLE-IMAGE-007
    # @spec APPLE-IMAGE-008
    class Publish
      PublishError = Class.new(StandardError)

      class << self
        def call(account:, recipe:, report:, guest_executor_url:, shell: AppleVerification::Setup::Shell.new, identity: nil, runner: nil)
          new(
            account: account, recipe: recipe, report: report, guest_executor_url: guest_executor_url,
            shell: shell, identity: identity, runner: runner
          ).call
        end
      end

      def initialize(account:, recipe:, report:, guest_executor_url:, shell:, identity: nil, runner: nil)
        @account = account
        @recipe = recipe
        @report = report.deep_stringify_keys
        @guest_executor_url = guest_executor_url
        @shell = shell
        @identity = identity
        @runner = runner || method(:run_command)
      end

      def call
        push
        published_report = report.merge("registry" => registry_block)
        Publication.call(
          account: account, recipe: recipe, report: published_report, guest_executor_url: guest_executor_url
        )
      end

      private

      attr_reader :account, :recipe, :report, :guest_executor_url, :shell, :identity, :runner

      def push
        runner.call("tart", "push", recipe.name, remote_reference)
      end

      def remote_reference
        "#{recipe.registry.fetch('reference')}:#{recipe.registry.fetch('tag')}"
      end

      def registry_block
        resolved = identity || RegistryIdentity.call(reference: recipe.registry.fetch("reference"), tag: recipe.registry.fetch("tag"))
        {
          "reference" => resolved.reference,
          "tag" => resolved.tag,
          "digest" => resolved.digest,
          "digest_scheme" => Publication::REGISTRY_DIGEST_SCHEME
        }
      end

      def run_command(*argv)
        stdout, stderr, status = Open3.capture3({ "TART_NO_AUTO_PRUNE" => "1" }, *argv)
        raise PublishError, "#{argv.join(' ')} failed: #{stderr.to_s.strip}" unless status.success?

        stdout.to_s.strip
      end
    end
  end
end
