# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-068
  class Verify
    def self.call(run:, container_service:)
      snapshot = Selection.current!(run)
      return unless snapshot

      info = container_service.container.info
      raise ArgumentError, "Actual prepared container image mismatch" unless info["Image"] == snapshot.fetch("local_image_id")
      raise ArgumentError, "Prepared review must run as nonroot" unless %w[agent 1001 1001:1001].include?(info.dig("Config", "User"))
      result = container_service.execute([ "ruby", "-e", Build.verifier(snapshot.fetch("manifest")) + "; exec('bundle', 'check')" ], timeout: 30, stream: false)
      raise ArgumentError, "Prepared checkout dependencies unavailable" unless result[:exit_code] == 0

      run.with_lock do
        run.update!(external_metadata: run.external_metadata.merge("review_dependency_capability" => { "status" => "available", "checked_at" => Time.current.utc.iso8601, "exit_code" => 0 }))
      end
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, Containers::Provision::Error, Docker::Error::DockerError => error
      run.with_lock do
        run.update!(external_metadata: run.external_metadata.merge("review_dependency_capability" => { "status" => "unavailable", "checked_at" => Time.current.utc.iso8601 }))
      end
      raise Selection::UnavailableError, error.message
    end
  end
end
