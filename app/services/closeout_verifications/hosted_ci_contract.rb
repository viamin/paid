# frozen_string_literal: true

require "digest"
require "json"

module CloseoutVerifications
  # Immutable target fields bind a reviewed workflow and verifier implementation.
  class HostedCiContract
    IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    class Error < StandardError; end

    PROFILE = "paid_rspec_full_v1"
    IMPLEMENTATION_FILES = %w[
      app/services/github_client.rb
      app/services/closeout_verifications/collect_hosted_ci.rb
      app/services/closeout_verifications/hosted_ci_artifact.rb
      app/services/closeout_verifications/hosted_ci_contract.rb
      app/services/closeout_verifications/hosted_ci_evidence.rb
      scripts/lib/rspec_impact.rb
      scripts/lib/rspec_impact/results.rb
      scripts/lib/rspec_shards.rb
    ].freeze

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
    def self.resolve(client:, repository:, workflow_path:)
      validate_scope!(repository:, workflow_path:)
      implementation = implementation_digest(client:)
      head = client.default_branch_head(repository, fresh: true)
      unless head.is_a?(Hash) && head[:sha].is_a?(String) && head[:sha].match?(/\A[0-9a-f]{40}\z/)
        raise Error, "hosted_workflow_identity_invalid"
      end
      definition = client.workflow_definition(repository, path: workflow_path, ref: head.fetch(:sha))
      unless definition.is_a?(Hash) && definition[:path] == workflow_path && definition[:source_sha] == head.fetch(:sha)
        raise Error, "hosted_workflow_identity_invalid"
      end

      build(repository:, workflow_path:, workflow_id: definition[:workflow_id], definition_sha: definition[:definition_sha],
        implementation_digest: implementation)
    end

    def self.implementation_digest(client: nil, collector_digest: nil)
      require_relative "../github_client"
      require_relative "hosted_ci_artifact"
      require_relative "collect_hosted_ci"
      require_relative "hosted_ci_evidence"
      require_relative "../../../scripts/lib/rspec_impact/results"
      root = File.expand_path("../../..", __dir__)
      client_digest = client ? client.hosted_ci_implementation_sha256 : GithubClient::IMPLEMENTATION_SHA256
      loaded = [ client_digest, collector_digest || CollectHostedCi::IMPLEMENTATION_SHA256, HostedCiArtifact::IMPLEMENTATION_SHA256, IMPLEMENTATION_SHA256, HostedCiEvidence::IMPLEMENTATION_SHA256,
        Paid::RspecImpact::CORE_IMPLEMENTATION_SHA256, Paid::RspecImpact::RESULTS_IMPLEMENTATION_SHA256,
        Paid::RspecShards::IMPLEMENTATION_SHA256 ]
      identities = IMPLEMENTATION_FILES.zip(loaded)
      unless identities.all? { |path, digest| Digest::SHA256.file(File.join(root, path)).hexdigest == digest }
        raise Error, "hosted_proof_reload_required"
      end
      Digest::SHA256.hexdigest(JSON.generate([ PROFILE, Zip::VERSION, identities ]))
    rescue NameError, LoadError
      raise Error, "hosted_proof_reload_required"
    rescue SystemCallError
      raise Error, "hosted_proof_implementation_unavailable"
    end

    # @spec HOSTED-CI-EVIDENCE-001 @spec HOSTED-CI-EVIDENCE-007
    def self.build(repository:, workflow_path:, workflow_id:, definition_sha:, implementation_digest:)
      validate_scope!(repository:, workflow_path:)
      unless workflow_id.is_a?(Integer) && workflow_id.between?(1, (2**63) - 1) &&
          definition_sha.is_a?(String) && definition_sha.match?(/\A[0-9a-f]{40}\z/) &&
          implementation_digest.is_a?(String) && implementation_digest.match?(/\A[0-9a-f]{64}\z/)
        raise Error, "hosted_workflow_identity_invalid"
      end

      version = [ PROFILE, workflow_id, definition_sha ].join(":")
      digest = Digest::SHA256.hexdigest(JSON.generate([ repository.downcase, workflow_path, version, implementation_digest ]))
      { key: workflow_path, version: version, digest: digest }
    end

    def self.validate_scope!(repository:, workflow_path:)
      unless repository.is_a?(String) && repository.match?(/\A[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]+\z/) &&
          !%w[. ..].include?(repository.split("/").last)
        raise Error, "hosted_repository_invalid"
      end
      unless workflow_path.is_a?(String) && workflow_path.match?(%r{\A\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml\z})
        raise Error, "hosted_workflow_path_invalid"
      end
    end
    private_class_method :validate_scope!
  end
end
