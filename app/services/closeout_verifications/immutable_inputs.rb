# frozen_string_literal: true

module CloseoutVerifications
  # Retained provenance from the prepared environment's trusted verifier.
  # No container or provider operation belongs in evidence projection.
  # @spec STAGED-CLOSEOUT-ADOPTION-020
  class ImmutableInputs
    CONTRACT = "prepared_dependencies_v1".freeze
    IMAGE_FIELDS = %w[agent_image_id build_id image local_image_id host selection_mode].freeze
    Observation = Data.define(:id, :base_sha, :recipe_digest, :completed_at)

    def self.builds_for(rows, issues:)
      ids = rows.filter_map do |row|
        proof = row.verification_result.to_h.dig(Execute::EVIDENCE_KEY, "immutable_inputs")
        proof["build_id"] if proof.is_a?(Hash) && proof["build_id"].is_a?(Integer)
      end
      return {} if ids.empty?

      ReviewDependencyBuild.where(id: ids, project_id: issues.map(&:project_id))
        .includes(:agent_image).index_by(&:id)
    end

    def self.projects_with_auxiliary_inputs(project_ids)
      return [] if project_ids.empty?

      Project.uncached do
        services = ProjectServiceContainer.where(project_id: project_ids).distinct.pluck(:project_id)
        mcp = ProjectMcpServer.joins(:mcp_server_definition).where(project_id: project_ids,
          mcp_server_definitions: { enabled: true }).distinct.pluck(:project_id)
        (services + mcp).uniq
      end
    end

    def self.capture(agent_run:, evidence:)
      snapshot = agent_run.external_metadata.to_h[ReviewDependencyImages::Selection::KEY]
      prepared = evidence.dig("technical_evidence", "prepared_environment")
      return unless snapshot.is_a?(Hash) && prepared.is_a?(Hash) && snapshot["selection_mode"] == "closeout"
      return unless prepared.slice(*IMAGE_FIELDS) == snapshot.slice(*IMAGE_FIELDS)

      selection = prepared["selection"]
      capability = prepared["capability"]
      return unless selection.is_a?(Hash) && selection["status"] == "selected" &&
        capability == agent_run.external_metadata["review_dependency_capability"]

      mapping = StagedCloseoutMapping.find_by(id: agent_run.closeout_mapping_id,
        project_id: agent_run.project_id, issue_id: agent_run.issue_id)
      return unless mapping

      proof = snapshot.slice("agent_image_id", "build_id", "image", "local_image_id", "manifest").merge(
        selection.slice("run_id", "mapping_id", "mapping_revision", "recipe_digest", "target_revision", "dependency_key"),
        "version" => 1, "contract" => CONTRACT, "capability" => capability)
      return unless proof["build_id"].is_a?(Integer)

      build = ReviewDependencyBuild.where(project_id: agent_run.project_id, account_id: mapping.account_id)
        .includes(:agent_image).find_by(id: proof["build_id"])
      observation = Observation.new(agent_run.id, agent_run.base_commit_sha, agent_run.closeout_recipe_digest, Time.current)
      candidate = evidence.merge("immutable_inputs" => proof)
      proof if current?(row: observation, mapping:, evidence: candidate, build:)
    end

    def self.current?(row:, mapping:, evidence:, build:, auxiliary_project_ids: nil)
      proof = evidence["immutable_inputs"]
      return false unless proof.is_a?(Hash) && proof["version"] == 1 && proof["contract"] == CONTRACT
      expected = { "run_id" => row.id, "mapping_id" => mapping.id, "mapping_revision" => mapping.revision,
                   "recipe_digest" => row.recipe_digest, "target_revision" => row.base_sha }
      return false unless proof.slice(*expected.keys) == expected && evidence.dig("technical_evidence", "checkout") == row.base_sha
      return false unless build && build.project_id == mapping.project_id && build.account_id == mapping.account_id &&
        build.id == proof["build_id"] && build.status == "succeeded"

      image = build.agent_image
      return false unless image&.active? && image.account_id == mapping.account_id && image.id == proof["agent_image_id"]
      return false unless build.receipt.is_a?(Hash) && build.receipt["cleanup_verified"] == true &&
        build.receipt["build_exit_code"] == 0 && build.receipt["local_image_id"] == proof["local_image_id"]
      return false unless proof["local_image_id"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/) && image.digest_reference == proof["image"]

      manifest = ReviewDependencyImages::Manifest.new(proof.fetch("manifest"))
      return false unless manifest.data["project_id"] == mapping.project_id && manifest.data["repository"] == mapping.project.full_name &&
        manifest.data == build.manifest && image.provenance.is_a?(Hash) &&
        image.provenance["review_dependencies"] == manifest.data && image.architecture == manifest.data["architecture"] &&
        manifest.key == build.dependency_key && manifest.key == proof["dependency_key"]

      verified_capability?(proof["capability"], completed_at: row.completed_at) && auxiliary_input_free?(evidence) &&
        !(auxiliary_project_ids || projects_with_auxiliary_inputs([ mapping.project_id ])).include?(mapping.project_id)
    rescue ArgumentError, KeyError, TypeError
      false
    end

    def self.verified_capability?(capability, completed_at:)
      return false unless capability.is_a?(Hash) && completed_at &&
        capability.slice("status", "bundle_exit_code", "native_load_exit_code", "exit_code") ==
          { "status" => "available", "bundle_exit_code" => 0, "native_load_exit_code" => 0, "exit_code" => 0 }

      Time.iso8601(capability.fetch("checked_at")) <= completed_at
    end
    private_class_method :verified_capability?

    # This protocol proves the prepared runtime and its frozen dependencies.
    # Auxiliary environments need their own verified input identities.
    def self.auxiliary_input_free?(evidence)
      technical = evidence["technical_evidence"]
      technical.is_a?(Hash) && technical["services"].nil? && technical["browser"].nil? &&
        technical["performance_measurement"].nil? &&
        %w[tool_identity tool_endpoints tool_sidecars mcp_identity mcp_sidecars].all? do |key|
          value = technical[key]
          (value.is_a?(Array) || value.is_a?(Hash)) && value.empty?
        end
    end
    private_class_method :auxiliary_input_free?
  end
end
