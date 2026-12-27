# frozen_string_literal: true

module Projects
  class CloseoutRequirementWithdrawalsController < ApplicationController
    before_action :set_project

    # @spec PARTIAL-CLOSEOUT-072
    def create
      authorize @project, :update?
      notification = @project.account.notifications.find(params[:notification_id])
      raise ArgumentError, "notification does not belong to this project" unless notification.resolved_project == @project
      result = PartialCloseouts::WithdrawRequirement.call(notification:, actor: current_user,
        prerequisite_identity: params[:prerequisite_identity],
        expected_intent_revision: params[:expected_intent_revision],
        reason: params[:reason])
      redirect_to inbox_entry_redirect_target, **withdrawal_flash(result)
    rescue ArgumentError => error
      redirect_to inbox_entry_redirect_target, alert: error.message
    end

    private

    def set_project = @project = policy_scope(Project).find(params[:project_id])

    def withdrawal_flash(result)
      case result.outcome
      when :released then { notice: "Requirement withdrawn. Scheduling admission was rechecked." }
      when :still_blocked then { notice: "Requirement withdrawn; #{result.remaining_occurrences} requirement(s) still block scheduling." }
      when :already_withdrawn then { notice: "Requirement was already withdrawn. Scheduling admission was already rechecked." }
      when :already_released then { alert: "Requirement was not withdrawn because scheduling was already released." }
      end
    end

    def inbox_entry_redirect_target
      entry_id = params[:inbox_entry_id].presence
      entry_id ? inbox_entry_path(entry_id) : inbox_path
    end
  end
end
