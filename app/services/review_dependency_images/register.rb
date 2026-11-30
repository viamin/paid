# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-066
  class Register
    def self.call(build:, user:, reference:, backend: Containers.backend)
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, build.project).update?
      raise ArgumentError, "Prepared dependency preparation is disabled" unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: build.project)
      raise ArgumentError, "Published OCI digest reference required" unless reference.match?(%r{\A([a-z0-9.-]+(?::[0-9]+)?)/([a-z0-9_./-]+)@(sha256:[0-9a-f]{64})\z})

      registry, repository, digest = reference.match(%r{\A([^/]+)/(.+)@(sha256:[0-9a-f]{64})\z}).captures
      build.with_lock do
        raise ArgumentError, "Successful cleaned-up build required" unless build.status == "succeeded" && build.receipt["cleanup_verified"] == true && build.receipt["build_exit_code"] == 0
        raise ArgumentError, "Build backend changed" unless backend.is_a?(Containers::Backends::LocalDocker) && backend.identifier == build.container_host

        image = backend.get_image(reference)
        raise ArgumentError, "Published image differs from built artifact" unless image.id == build.receipt.fetch("local_image_id") && Array(image.info["RepoDigests"]).include?(reference) && image.info["Architecture"] == build.manifest.fetch("architecture")
        return build.agent_image if build.agent_image

        record = AgentImage.create!(account: build.account, name: "review-dependencies-#{build.id}", tag: "build-#{build.id}", registry: registry, repository: repository, digest: digest,
          architecture: build.manifest.fetch("architecture"), built_at: build.receipt.dig("commit_recovery", "image_created_at").presence || build.completed_at,
          provenance: { "review_dependencies" => build.manifest, "review_dependency_build_id" => build.id })
        build.update!(agent_image: record)
        Accounts::RecordActivity.call(account: build.account, actor: user, subject: record, action: "review_dependencies.registered", metadata: { build_id: build.id })
        record
      end
    end
  end
end
