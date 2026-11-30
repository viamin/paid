# frozen_string_literal: true

require "digest"
require "json"
require "time"

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-072
  class RecoverCommit
    BUILD_LABEL = "dev.paid.review-dependency-build"
    OWNER_LABEL = "dev.paid.review-dependency-owner"
    PHASES = %w[native_tools network_isolation dependencies].freeze
    IMAGE_ID = /\Asha256:[0-9a-f]{64}\z/

    def self.call(build:, user:, backend: Containers.backend)
      new(build, user, backend).call
    end

    def initialize(build, user, backend)
      @build, @user, @backend = build, user, backend
    end

    def call
      authorize!
      build.with_lock do
        return build if recovered?

        validate_receipt!
        verify_container_absent!
        image = unique_image
        created_at = validate_image!(image)
        recovery = { "previous_status" => build.status,
          "original_receipt_sha256" => Digest::SHA256.hexdigest(JSON.generate(build.receipt)),
          "original_completed_at" => build.completed_at.utc.iso8601(9),
          "image_id" => image.id, "image_created_at" => created_at.utc.iso8601(9),
          "actor_id" => user.id, "recovered_at" => Time.current.utc.iso8601(9) }
        build.update!(status: "succeeded", receipt: build.receipt.merge(
          "local_image_id" => image.id, "build_exit_code" => 0, "commit_recovery" => recovery))
        Accounts::RecordActivity.call(account: build.account, actor: user, subject: build,
          action: "review_dependencies.commit_recovered", metadata: { build_id: build.id,
            image_id: image.id, original_status: "failed", original_receipt_sha256: recovery["original_receipt_sha256"] })
        build
      end
    end

    private

    attr_reader :build, :user, :backend

    def authorize!
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, build.project).update?
      raise ArgumentError, "Commit recovery is development-only" unless Rails.env.development? || Rails.env.test?
      raise ArgumentError, "Prepared dependency preparation is disabled" unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: build.project)
      raise ArgumentError, "Build backend changed" unless backend.is_a?(Containers::Backends::LocalDocker) && backend.identifier == build.container_host
    end

    def recovered?
      return false unless build.receipt.is_a?(Hash)

      recovery = build.receipt["commit_recovery"]
      build.status == "succeeded" && recovery.is_a?(Hash) && recovery["previous_status"] == "failed" &&
        recovery["image_id"] == build.receipt["local_image_id"] && build.receipt["build_exit_code"] == 0 &&
        build.receipt["cleanup_verified"] == true
    end

    def validate_receipt!
      receipt = build.receipt
      raise ArgumentError, "Failed commit receipt is not recoverable" unless receipt.is_a?(Hash) && receipt["limits"].is_a?(Hash)

      timeout = receipt["limits"]["timeout_seconds"]
      valid = build.status == "failed" && build.agent_image_id.nil? && build.container_id.present? &&
        build.started_at && build.completed_at && build.completed_at >= build.started_at &&
        timeout.is_a?(Integer) && timeout.positive? && receipt["attempt_consumed"] == true &&
        receipt["cleanup_verified"] == true && receipt["error_class"] == "Docker::Error::TimeoutError" &&
        receipt["failure"] == "preparation_failed" && receipt["last_exit_code"] == 0 &&
        receipt["ownership_token"].is_a?(String) && receipt["ownership_token"].present? &&
        %w[local_image_id build_exit_code commit_recovery].none? { |key| receipt.key?(key) }
      raise ArgumentError, "Failed commit receipt is not recoverable" unless valid

      manifest = Manifest.new(build.manifest)
      raise ArgumentError, "Build receipt identity changed" unless manifest.key == build.dependency_key &&
        manifest.data["base_image"] == build.base_image && manifest.data["project_id"] == build.project_id &&
        manifest.data["repository"] == build.project.full_name

      phases = receipt["phases"]
      complete = phases.is_a?(Array) && phases.size == PHASES.size && phases.each_with_index.all? do |phase, index|
        phase.is_a?(Hash) && phase["phase"] == PHASES[index] && phase["exit_code"] == 0 &&
          phase["output_complete"] == true && phase["output_sha256"].to_s.match?(Manifest::HEX) &&
          phase["output_bytes"].is_a?(Integer) && phase["output_bytes"].between?(0, Build::MAX_OUTPUT_BYTES)
      end
      raise ArgumentError, "Complete successful preparation phases required" unless complete
    end

    def verify_container_absent!
      backend.get_container(build.container_id)
      raise ArgumentError, "Original build container still exists"
    rescue Docker::Error::NotFoundError
      nil
    end

    def unique_image
      filters = { label: [ "#{BUILD_LABEL}=#{build.id}", "#{OWNER_LABEL}=#{build.receipt.fetch('ownership_token')}" ] }
      images = backend.list_images(all: true, filters: JSON.generate(filters)).uniq(&:id)
      raise ArgumentError, "One unique existing image required" unless images.one? && IMAGE_ID.match?(images.first.id.to_s)

      image = backend.get_image(images.first.id)
      raise ArgumentError, "Image identity changed" unless image.id == images.first.id

      image
    end

    def validate_image!(image)
      info = image.info
      labels = info.dig("Config", "Labels")
      raise ArgumentError, "Image ownership mismatch" unless labels.is_a?(Hash) && labels[BUILD_LABEL] == build.id.to_s && labels[OWNER_LABEL] == build.receipt.fetch("ownership_token")
      base = backend.get_image(build.base_image)
      raise ArgumentError, "Image base mismatch" unless base.id == build.base_image && info["Parent"] == base.id
      raise ArgumentError, "Image architecture mismatch" unless info["Architecture"] == build.manifest["architecture"] && info["Architecture"] == base.info["Architecture"]
      layers = info.dig("RootFS", "Layers")
      base_layers = base.info.dig("RootFS", "Layers")
      raise ArgumentError, "Image layer chain mismatch" unless base_layers.is_a?(Array) && base_layers.any? && layers.is_a?(Array) && layers.size > base_layers.size && layers.first(base_layers.size) == base_layers
      config = info["Config"]
      raise ArgumentError, "Committed runtime mismatch" unless config["User"] == "agent" && config["WorkingDir"] == "/workspace" && config["Cmd"] == [ "/bin/bash" ] && config["Entrypoint"] == base.info.dig("Config", "Entrypoint")

      image_created_at(info)
    end

    def image_created_at(info)
      created = Time.iso8601(info.fetch("Created"))
      deadline = build.started_at + build.receipt.fetch("limits").fetch("timeout_seconds")
      raise ArgumentError, "Image time is outside the admitted window" unless created >= build.completed_at && created <= deadline && created <= Time.current

      created
    rescue KeyError, TypeError
      raise ArgumentError, "Image time proof is unavailable"
    end
  end
end
