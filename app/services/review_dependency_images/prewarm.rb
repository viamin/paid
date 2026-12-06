# frozen_string_literal: true

module ReviewDependencyImages
  # Proactively prepares the dependency environment for the project's current
  # base and dependency identity.
  #
  # The prewarm uses the same coordinated request path as review-time
  # admission, so it joins the single preparation for that fingerprint instead
  # of starting a second build. It is visible pending work: it never defers
  # the development-environment update that adopted the new identity, and it
  # never claims operating adoption or review readiness before the prepared
  # image is verified.
  #
  # A pull request with its own dependency change is prepared by review-time
  # admission instead; this path only prepares the identity the project
  # itself currently needs.
  # @spec CONTAINER-RUNTIME-083 DEVELOPMENT-ENVIRONMENT-UPDATE-022
  class Prewarm
    def self.call(project:, client: nil, backend: Containers.backend)
      new(project: project, client: client, backend: backend).call
    end

    def initialize(project:, client:, backend:)
      @project = project
      @client = client || project.client
      @backend = backend
    end

    def call
      revision = current_revision
      return nil unless revision

      Admission.call(project: @project, revision: revision, backend: @backend, client: @client)
    end

    private

    def current_revision
      head = @client.default_branch_head(@project.full_name)
      sha = head.is_a?(Hash) ? head[:sha] : nil
      return sha if sha.to_s.match?(/\A[0-9a-f]{40}\z/)

      latest_build&.source_revision
    rescue GithubClient::Error, Faraday::Error
      latest_build&.source_revision
    end

    def latest_build
      ReviewDependencyBuild.where(project: @project).order(id: :desc).first
    end
  end
end
