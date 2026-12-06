# frozen_string_literal: true

module ReviewDependencyImages
  # The immutable environment identity a review needs: project, base image
  # content, runtime, dependency inputs and build recipe, hashed into one
  # fingerprint.
  #
  # Preparation, automatic admission and review selection all derive the
  # identity here so that one fingerprint means one image and one build.
  # @spec CONTAINER-RUNTIME-083
  class Requirements
    INPUT_CACHE_VERSION = "review-dependency-inputs-v1"
    SUPPORTED_ARCHITECTURES = %w[arm64 amd64].freeze

    def self.call(project:, revision:, backend:, client: nil, base: nil)
      base ||= backend.get_image(Containers::ImageResolver::BASE_IMAGE)
      architecture = base.info.fetch("Architecture")
      raise ArgumentError, "Unsupported prepared review architecture" unless SUPPORTED_ARCHITECTURES.include?(architecture)

      Manifest.new(
        "version" => 1, "project_id" => project.id, "repository" => project.full_name,
        "inputs" => inputs(project: project, revision: revision, client: client),
        "base_image" => base.id, "ruby_version" => RUBY_VERSION,
        "ruby_abi" => RbConfig::CONFIG.fetch("ruby_version"),
        "platform" => (architecture == "arm64" ? "aarch64-linux" : "x86_64-linux"),
        "architecture" => architecture, "recipe" => Build.recipe_digest
      )
    end

    # Dependency inputs are content addressed by revision, so the same
    # revision always yields the same hashes. Only immutable, project-scoped
    # hashes are cached.
    def self.inputs(project:, revision:, client: nil)
      Rails.cache.fetch([ INPUT_CACHE_VERSION, project.account_id, project.id, revision ], expires_in: 1.hour) do
        ReadInputs.call(project: project, revision: revision, client: client || project.client)
      end
    end
  end
end
