# frozen_string_literal: true

# @spec TENANT-ACCESS-001
# @spec EXECUTION-ISOLATION-005
class AgentRunPolicy < ApplicationPolicy
  def index?
    user_in_account?
  end

  def show?
    user_in_account?
  end

  def new?
    run_agent?
  end

  def create?
    run_agent?
  end

  def cancel?
    run_agent?
  end

  def retry?
    run_agent?
  end

  # Restricted to the account owner role: this delegates a bounded fresh
  # attempt that bypasses the time_limit guardrail's execution-budget
  # refusal, a narrower and more consequential action than the ordinary
  # run_agent? retry, so it does not extend to admin/member.
  # @spec TIME-LIMIT-RECOVERY-001
  def grant_time_limit_recovery?
    has_account_role?(:owner)
  end

  def refresh_auth?
    run_agent?
  end

  def diagnose_error?
    run_agent?
  end

  def resume?
    run_agent?
  end

  def terminate?
    run_agent?
  end

  def update?
    run_agent?
  end

  private

  def run_agent?
    project = record.is_a?(AgentRun) ? record.project : record
    return false unless project.is_a?(Project)

    ProjectPolicy.new(user, project).run_agent?
  end

  def account_for_record
    if record.is_a?(AgentRun)
      record.project.account
    else
      record.respond_to?(:account) ? record.account : record
    end
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      raise Pundit::NotAuthorizedError, "must be logged in" unless user

      scope.joins(:project).where(projects: { account_id: user.account_id })
    end
  end
end
