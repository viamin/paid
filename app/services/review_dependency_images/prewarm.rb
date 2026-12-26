# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-083 DEVELOPMENT-ENVIRONMENT-UPDATE-022
  class Prewarm
    def self.call(project:, client: project.client, backend: Containers.backend)
      head = client.default_branch_head(project.full_name)
      revision = head[:sha] if head.is_a?(Hash)
      raise ArgumentError, "Unknown current default-branch revision" unless revision.to_s.match?(/\A[0-9a-f]{40}\z/)

      Admission.call(project: project, revision: revision, backend: backend, client: client)
    end
  end
end
