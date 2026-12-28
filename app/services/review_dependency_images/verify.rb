# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-068 NATIVE-CLOSEOUT-VALIDATION-003
  class Verify
    CLOSEOUT_ENV = {
      "BUNDLE_FROZEN" => "true", "BUNDLE_WITHOUT" => "", "BUNDLE_GEMFILE" => "Gemfile",
      "BUNDLE_PATH" => Manifest::BUNDLE_PATH, "BUNDLE_APP_CONFIG" => "/tmp/bundle-config"
    }.freeze
    NATIVE_LOAD = <<~RUBY.freeze
      abort "Native validation must be nonroot" if Process.uid.zero?
      abort "Frozen dependencies required" unless ENV["BUNDLE_FROZEN"] == "true"
      abort "SQL native parser unavailable" unless PgQuery.parse("SELECT 1").tables.empty?
      abort "Temporal native bridge unavailable" unless File.readlines("/proc/self/maps").any? { |line| line.include?("temporalio_bridge") }
    RUBY

    def self.call(run:, container_service:)
      checks = {}
      snapshot = Selection.current!(run)
      return unless snapshot

      info = container_service.container.info
      raise ArgumentError, "Actual prepared container image mismatch" unless info["Image"] == snapshot.fetch("local_image_id")
      raise ArgumentError, "Prepared environment must run as nonroot" unless %w[agent 1001 1001:1001].include?(info.dig("Config", "User"))
      native_closeout = snapshot["selection_mode"] == "closeout"
      environment = native_closeout ? { env: CLOSEOUT_ENV } : {}
      result = container_service.execute([ "ruby", "-e", Build.verifier(snapshot.fetch("manifest")) + "; exec('bundle', 'check')" ], timeout: 30, stream: false, **environment)
      checks["bundle_exit_code"] = result[:exit_code]
      raise ArgumentError, "Prepared checkout dependencies unavailable" unless result[:exit_code] == 0

      if native_closeout
        result = container_service.execute(
          [ "bundle", "exec", "ruby", "-rtemporalio/worker", "-rpg_query", "-ragent_harness", "-e", NATIVE_LOAD ],
          timeout: 30, stream: false, env: CLOSEOUT_ENV
        )
        checks["native_load_exit_code"] = result[:exit_code]
        raise ArgumentError, "Prepared native dependencies unavailable" unless result[:exit_code] == 0
      end

      run.with_lock do
        run.update!(external_metadata: run.external_metadata.merge("review_dependency_capability" => checks.merge("status" => "available", "checked_at" => Time.current.utc.iso8601, "exit_code" => 0)))
      end
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound, Containers::Provision::Error, Docker::Error::DockerError => error
      run.with_lock do
        run.update!(external_metadata: run.external_metadata.merge("review_dependency_capability" => checks.merge("status" => "unavailable", "checked_at" => Time.current.utc.iso8601)))
      end
      raise Selection::UnavailableError, error.message
    end
  end
end
