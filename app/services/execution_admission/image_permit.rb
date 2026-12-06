# frozen_string_literal: true

module ExecutionAdmission
  # The persisted delivery identity is checked again at each external boundary.
  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-009
  class ImagePermit
    attr_reader :reservation, :deadline

    def self.authorize_create!(backend:, config:, permit:, deadline:)
      build, converted = image_owner(config.dig("Labels", "dev.paid.review-dependency-build"))
      return deadline unless converted || permit

      require_permit!(permit)
      permit.verify_create!(build, backend, config)
      [ deadline || permit.remaining, permit.remaining ].min
    end

    def self.authorize_start!(backend:, container:, info:, permit:, deadline:)
      build, converted = image_owner(info.dig("Config", "Labels", "dev.paid.review-dependency-build"))
      matching_resource = build && ((build.container_id.present? && build.container_id == container.id) ||
        (build.receipt["container_name"].present? && info["Name"].to_s.delete_prefix("/") == build.receipt["container_name"]))
      return deadline unless (converted && matching_resource) || permit

      require_permit!(permit)
      raise ArgumentError, "Image permit resource differs" unless matching_resource && build.container_id.present? && build.container_id == container.id

      permit.verify!(build, backend)
      unless info.dig("Config", "Labels", "dev.paid.review-dependency-owner") == build.receipt["ownership_token"]
        raise ArgumentError, "Image permit owner differs"
      end
      [ deadline || permit.remaining, permit.remaining ].min
    end

    def self.image_owner(identifier)
      return [ nil, false ] if identifier.blank?

      TenantContext.with_system_access do
        build = ReviewDependencyBuild.find_by(id: identifier)
        [ build, build&.execution_reservations&.exists? == true ]
      end
    end
    private_class_method :image_owner

    def self.require_permit!(permit)
      raise ArgumentError, "A current image execution permit is required" unless permit.instance_of?(self)
    end
    private_class_method :require_permit!

    def self.for_delivery(build:, reservation_id:, generation:, job_id:)
      reservation = build.execution_reservations.find_by(id: reservation_id,
        kind: "review_dependency_image", state: "admitted", generation: generation,
        dispatch_job_id: job_id, started_at: nil)
      return unless reservation && !reservation.request_expired?

      new(reservation, job_id)
    end

    def initialize(reservation, job_id)
      @reservation = reservation
      @job_id = job_id
      @nonce = reservation.permit_nonce
      @generation = reservation.generation
    end

    def claim!(build, backend)
      @reservation.with_lock do
        return false unless @reservation.state == "admitted" && !@reservation.request_expired?

        build.with_lock do
          return false unless build.status == "queued" && build.receipt["attempt_consumed"] == false &&
            build.container_id.nil? && build.receipt["container_name"].blank?

          validate!(build, backend, starting: true)
          begin
            ReviewDependencyImages::Prepare.ensure_capacity!(project: build.project, user: build.user,
              backend: backend, already_admitted: true, execution_reservation: @reservation)
          rescue ReviewDependencyImages::Prepare::DeferredError
            @reservation.update!(state: "requested", admitted_at: nil, dispatch_job_id: nil,
              last_dispatched_at: nil, defer_reason: "prestart_capacity_unavailable")
            build.update!(status: "pending_admission")
            return false
          end
          now = Time.current
          @reservation.update!(state: "running", started_at: now,
            execution_deadline_at: now + @reservation.execution_timeout_seconds)
          @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + remaining
          build.update!(status: "running", started_at: now,
            receipt: build.receipt.merge("ownership_token" => SecureRandom.hex(16),
              "network_intent" => "explicit_internet"))
          true
        end
      end
    end

    def verify!(build, backend)
      raise ArgumentError, "Image execution permit has not been claimed" unless @deadline

      current = ExecutionReservation.find(@reservation.id)
      build.reload
      raise ArgumentError, "Image execution ownership is no longer current" unless current.state == "running" && build.status == "running"
      raise ArgumentError, "Image execution deadline expired" unless remaining.positive?

      validate!(build, backend, reservation: current)
    end

    def verify_create!(build, backend, config)
      raise ArgumentError, "Image permit source differs" unless build

      verify!(build, backend)
      network = NetworkPolicy.contract_for_policy(ExecutionRunners::NetworkingPolicy.explicit_internet).network
      expected = { "Image" => build.base_image, "User" => "0", "Env" => [ "HOME=/home/agent" ],
        "Labels" => { "dev.paid.review-dependency-build" => build.id.to_s,
          "dev.paid.review-dependency-owner" => build.receipt["ownership_token"] },
        "HostConfig" => ReviewDependencyImages::Build.host_config(network: network) }
      command = config["Cmd"]
      end_time = command.is_a?(Array) ? Float(command.last, exception: false) : nil
      unless config.except("Cmd", "name") == expected && build.receipt["container_name"].present? &&
          config["name"] == build.receipt["container_name"] && command.is_a?(Array) && command.first(3) == [ "ruby", "-e", ReviewDependencyImages::Build::SUPERVISOR ] &&
          command.size == 4 && end_time && end_time > Process.clock_gettime(Process::CLOCK_MONOTONIC) && end_time <= @deadline
        raise ArgumentError, "Image configuration differs from its approved profile envelope"
      end
    end

    def remaining
      [ @reservation.execution_deadline_at - Time.current, @reservation.execution_timeout_seconds ].min
    end

    def settle!(build)
      @reservation.with_lock do
        build.with_lock do
          yield @reservation if block_given?
          return unless %w[running cleanup_pending].include?(@reservation.state)

          verified = build.receipt["cleanup_verified"] == true
          terminal = @reservation.defer_reason == "operator_cancelled" ? "cancelled" : "released"
          attributes = { state: verified ? terminal : "cleanup_pending" }
          attributes.merge!(completed_at: Time.current, cleanup_verified_at: Time.current) if verified
          @reservation.update!(attributes)
        end
      end
    end

    private

    def validate!(build, backend, starting: false, reservation: @reservation)
      unless reservation.review_dependency_build_id == build.id &&
          reservation.dispatch_job_id == @job_id && reservation.permit_nonce == @nonce && reservation.generation == @generation &&
          reservation.source_identity == build.dependency_key &&
          ReviewDependencyImages::Manifest.new(build.manifest).key == build.dependency_key &&
          build.manifest.values_at("project_id", "repository", "base_image") ==
            [ build.project_id, build.project.full_name, build.base_image ] &&
          build.manifest["recipe"] == ReviewDependencyImages::Build.recipe_digest &&
          build.receipt["execution_identity"] == build.execution_identity &&
          reservation.user_id == build.user_id && reservation.container_host == backend.identifier &&
          reservation.capacity_class == "background" && build.receipt["limits"] == ReviewDependencyBuild::LIMITS &&
          AdmitImage::PROFILE.all? { |key, value| reservation.public_send(key) == value }
        raise ArgumentError, "Image execution permit does not match its source and profile"
      end
      raise Pundit::NotAuthorizedError unless build.user && ProjectPolicy.new(build.user, build.project).update?
      if starting
        if build.project.scheduler_paused_at || build.account.scheduler_paused_at
          raise ArgumentError, "Image scheduling paused"
        end
        unless FeatureFlags.enabled?(:central_execution_admission, project: build.project) &&
            FeatureFlags.enabled?(:prepared_review_dependency_builds, project: build.project)
          raise ArgumentError, "Image execution disabled"
        end
      end
    end
  end
end
