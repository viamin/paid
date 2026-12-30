# frozen_string_literal: true

module Api
  module V1
    module Projects
      # Bearer-token API parity for the operator staged-closeout surface.
      # @spec STAGED-CLOSEOUT-ADOPTION-001 STAGED-CLOSEOUT-ADOPTION-002 STAGED-CLOSEOUT-ADOPTION-004 STAGED-CLOSEOUT-ADOPTION-014
      class StagedCloseoutAdoptionsController < BaseController
        before_action -> { require_scope!(:inbox) }
        before_action :set_project

        def show
          authorize @project, :update?
          render json: payload
        end

        def update
          authorize @project, :update?
          StagedCloseoutAdoption::Enroll.call(project: @project, actor: current_user, enabled: params.require(:enabled))
          render json: payload
        rescue StagedCloseoutAdoption::Error => error
          invalid_request(error)
        end

        def create_mapping
          authorize @project, :update?
          issue = @project.issues.find(params.require(:issue_id))
          if params.key?(:mappings)
            records = StagedCloseoutAdoption::Mappings.approve_batch(
              project: @project, actor: current_user, issue:, attributes: mapping_batch_params
            )
            return render json: { mappings: records.map { |record| record.slice(*mapping_fields) } }, status: :created
          end
          mapping = StagedCloseoutAdoption::Mappings.approve(
            project: @project, actor: current_user, issue:, attributes: mapping_params
          )
          render json: { mapping: mapping.slice(*mapping_fields) }, status: :created
        rescue StagedCloseoutAdoption::Error, ActiveRecord::RecordInvalid => error
          invalid_request(error)
        end

        def revoke_mapping
          authorize @project, :update?
          mapping = @project.staged_closeout_mappings.find(params[:id])
          record = StagedCloseoutAdoption::Mappings.revoke(
            mapping:, project: @project, actor: current_user, issue: mapping.issue, attributes: {}
          )
          render json: { mapping: record.slice(*mapping_fields) }
        rescue StagedCloseoutAdoption::Error => error
          invalid_request(error)
        end

        # @spec STAGED-CLOSEOUT-ADOPTION-021
        def preview_policy_amendment
          authorize @project, :update?
          mapping = @project.staged_closeout_mappings.find(params[:id])
          preview = StagedCloseoutAdoption::PolicyAmendments.preview(mapping:, project: @project, actor: current_user,
            retry_policy: retry_policy_params)
          render json: { mapping: mapping.slice(*mapping_fields), preview: preview.summary }
        rescue StagedCloseoutAdoption::Error => error
          invalid_request(error)
        end

        # @spec STAGED-CLOSEOUT-ADOPTION-021
        def amend_policy
          authorize @project, :update?
          mapping = @project.staged_closeout_mappings.find(params[:id])
          result = StagedCloseoutAdoption::PolicyAmendments.amend(mapping:, project: @project, actor: current_user,
            retry_policy: retry_policy_params)
          render json: { mapping: mapping.slice(*mapping_fields),
                         policy_amendment: result.amendment.slice(:id, :retry_policy, :reviewed_at),
                         preview: result.preview.summary }
        rescue StagedCloseoutAdoption::Error, ActiveRecord::RecordInvalid => error
          invalid_request(error)
        end

        private

        def set_project
          @project = policy_scope(Project).find(params[:project_id])
        end

        def payload
          data = StagedCloseoutAdoption::Projection.for_project(@project)
          return data if params[:issue_id].blank?

          issue = @project.issues.issues_only.find(params.expect(:issue_id))
          data.merge(progress: Inbox::StagedCloseoutProgress.call(issue:).map(&:to_h))
        end

        def mapping_fields
          StagedCloseoutAdoption::Projection::MAPPING_FIELDS
        end

        def mapping_batch_params
          raise StagedCloseoutAdoption::Error, "provide either mapping or mappings" if params.key?(:mapping)
          values = params.require(:mappings)
          unless values.is_a?(Array) && values.all? { |value| value.is_a?(ActionController::Parameters) }
            raise StagedCloseoutAdoption::Error, "mappings must be an array of reviewed entries"
          end

          values.map { |value| mapping_params(value) }
        end

        def mapping_params(value = params.require(:mapping))
          value.permit(:criterion_key, :stage, :phase, :target_shape, :execution_path,
            :target_key, :environment_class, :freshness_seconds, retry_policy: {}).to_h
        end

        def retry_policy_params
          value = params.require(:retry_policy)
          unless value.is_a?(ActionController::Parameters)
            raise StagedCloseoutAdoption::Error, "retry_policy must be an object"
          end

          value.permit(:max_attempts, :max_renewals, retryable_outcomes: []).to_h
        end
      end
    end
  end
end
