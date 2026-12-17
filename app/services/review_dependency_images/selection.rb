# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-067
  class Selection
    class UnavailableError < ArgumentError; end

    KEY = "review_dependency_image"

    def self.for_review(project:, image_id:)
      raise ArgumentError, "Prepared dependency pilot is disabled" unless FeatureFlags.enabled?(:prepared_review_dependencies, project: project)
      snapshot(project: project, image_id: image_id)
    end

    def self.for_automatic_review(project:, image_id:)
      raise ArgumentError, "Automatic prepared review selection is disabled" unless FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project)

      snapshot(project: project, image_id: image_id).merge("selection_mode" => "automatic")
    end

    # @spec NATIVE-CLOSEOUT-VALIDATION-001 CONTAINER-RUNTIME-090
    def self.for_closeout(project:, image_id:)
      raise ArgumentError, "Prepared closeout dependencies are disabled" unless FeatureFlags.enabled?(:prepared_closeout_dependencies, project: project)

      snapshot(project: project, image_id: image_id).merge("selection_mode" => "closeout")
    end

    def self.snapshot(project:, image_id:)
      raise ArgumentError, "Prepared dependency pilot is development-only" if Rails.env.production?

      image = AgentImage.where(account_id: project.account_id).find(image_id)
      build = ReviewDependencyBuild.find_by!(project: project, agent_image: image, status: "succeeded")
      manifest = Manifest.new(image.provenance.fetch("review_dependencies"))
      raise ArgumentError, "Prepared image identity changed or revoked" unless image.active? && manifest.data == build.manifest && build.receipt["cleanup_verified"] == true && build.receipt["build_exit_code"] == 0 && image.architecture == manifest.data["architecture"] && manifest.data["project_id"] == project.id && manifest.data["repository"] == project.full_name

      { "agent_image_id" => image.id, "build_id" => build.id, "image" => image.digest_reference,
       "provenance" => image.provenance.deep_dup, "source_revision" => build.source_revision,
       "local_image_id" => build.receipt.fetch("local_image_id"), "host" => build.container_host, "manifest" => manifest.data }
    end

    # Read-only lookup shared by admission, selection and recovery.
    def self.compatible(project:, manifest:, backend:, mode: :automatic)
      raise ArgumentError, "Unknown prepared selection mode" unless %i[automatic closeout].include?(mode)

      build = ReviewDependencyBuild.find_by(project: project, dependency_key: manifest.key,
        container_host: backend.identifier, status: "succeeded")
      return unless build&.agent_image_id

      selected = mode == :closeout ? for_closeout(project: project, image_id: build.agent_image_id) :
        for_automatic_review(project: project, image_id: build.agent_image_id)
      raise UnavailableError, "Prepared image requirements changed" unless selected["build_id"] == build.id && selected["manifest"] == manifest.data

      verify_local!(selected, backend)
      selected
    end

    def self.verify_local!(snapshot, backend)
      raise UnavailableError, "Prepared image is unavailable on selected host" unless
        backend.is_a?(Containers::Backends::LocalDocker) && snapshot["host"] == backend.identifier

      image = backend.get_image(snapshot.fetch("image"))
      raise UnavailableError, "Prepared image content changed" unless
        image.id == snapshot.fetch("local_image_id") && image.info["Architecture"] == snapshot.dig("manifest", "architecture")
    end

    def self.current!(run)
      snapshot = run.external_metadata.to_h[KEY]
      return unless snapshot
      raise UnavailableError, "Prepared selection must be an object" unless snapshot.is_a?(Hash)

      current = if closeout_run?(run)
        raise ArgumentError, "Prepared closeout selection requires the closeout selection mode" unless snapshot["selection_mode"] == "closeout"
        CloseoutSelection.validate_current!(run, snapshot:)
        for_closeout(project: run.project, image_id: snapshot.fetch("agent_image_id"))
      elsif run.goal == "review" && run.source_pull_request_number.present?
        case snapshot["selection_mode"]
        when nil
          for_review(project: run.project, image_id: snapshot.fetch("agent_image_id"))
        when "automatic"
          for_automatic_review(project: run.project, image_id: snapshot.fetch("agent_image_id"))
        else
          raise ArgumentError, "Unknown prepared image selection mode"
        end
      else
        raise ArgumentError, "Prepared images are only available for PR review and reviewed native closeout"
      end
      raise ArgumentError, "Prepared image selection changed" unless current == snapshot

      current
    rescue ArgumentError, KeyError, ActiveRecord::RecordNotFound => error
      raise UnavailableError, error.message
    end

    # @spec NATIVE-CLOSEOUT-VALIDATION-001 CONTAINER-RUNTIME-090
    def self.closeout_run?(run)
      run.goal == AgentRun::CLOSEOUT_VERIFICATION_GOAL && run.synthetic? &&
        run.closeout_mapping_id.present? && run.closeout_target_revision.blank?
    end

    def self.provision_options(run, options)
      requested = run.external_metadata.to_h[KEY]
      snapshot = current!(run)
      return options unless snapshot

      host = options[:container_host].presence || run.container_host.presence || Containers.backend.identifier
      raise UnavailableError, "Prepared image is unavailable on selected host" unless snapshot["host"] == host
      raise UnavailableError, "Prepared image override is not permitted" if options[:image].present? && options[:image] != snapshot["image"]

      verify_local!(snapshot, Containers.backend_for(host))

      run.with_lock do
        raise UnavailableError, "Prepared image selection changed" unless current!(run) == snapshot

        run.clear_runtime_image_selection! if run.container_id.blank?
      end

      options.merge(image: snapshot.fetch("image"))
    rescue UnavailableError, Docker::Error::DockerError => error
      if run.trigger_type == "automatic" && run.goal == "review" && run.source_pull_request_number.present? &&
          options[:image].blank? && requested.is_a?(Hash) && requested["selection_mode"] == "automatic" &&
          AutomaticSelection.record_fallback!(run, reason: "image_validation_failed",
            state: run.external_metadata.to_h[AutomaticSelection::KEY].to_h, rejected_selection: requested)
        return options
      end

      raise UnavailableError, "Prepared image is unavailable on selected host" if error.is_a?(Docker::Error::NotFoundError)

      raise
    end
  end
end
