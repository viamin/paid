# frozen_string_literal: true

class OnboardingController < ApplicationController
  before_action :ensure_onboarding_needed
  before_action :set_onboarding_steps
  skip_after_action :verify_authorized

  # @spec ONBOARD-CHAT-003
  def show
    @current_step = current_account.current_onboarding_step
    redirect_to dashboard_path if @current_step.nil?
    flash.now[:alert] = Onboarding::ConfigureChatRunner::ASYNC_RETRY_MESSAGE if params[:onboarding_retry] == "invalid"
    prepare_default_posture if @current_step&.step == "configure_defaults"
  end

  def update
    step_name = params[:step]
    onboarding_step = current_account.onboarding_steps.find_by!(step: step_name)

    case step_name
    when "account_profile"
      complete_account_profile
    when "chat_api_key"
      complete_chat_api_key
    when "github_token"
      complete_github_connection
    when "first_project"
      complete_first_project
    when "integrations"
      complete_integrations
    when "configure_defaults"
      complete_configure_defaults
    end
  rescue ActiveRecord::RecordInvalid => e
    @current_step = onboarding_step
    prepare_default_posture if @current_step&.step == "configure_defaults"
    flash.now[:alert] = e.record.errors.full_messages.join(", ")
    render :show, status: :unprocessable_content
  rescue ArgumentError => e
    @current_step = onboarding_step
    prepare_default_posture if @current_step&.step == "configure_defaults"
    flash.now[:alert] = e.message
    render :show, status: :unprocessable_content
  end

  def skip
    step_name = params[:step]
    Onboarding::SkipStep.call(account: current_account, step: step_name)
    redirect_to_next_step
  rescue ArgumentError => e
    redirect_to onboarding_path, alert: e.message
  end

  private

  def ensure_onboarding_needed
    return unless current_account.onboarding_completed?

    redirect_to dashboard_path
  end

  def set_onboarding_steps
    @steps = current_account.onboarding_steps.ordered
    @progress = current_account.onboarding_progress
  end

  def complete_account_profile
    current_account.update!(
      name: params.dig(:account, :name)
    )
    Onboarding::CompleteStep.call(account: current_account, step: "account_profile")
    redirect_to_next_step
  end

  # @spec ONBOARD-CHAT-001 ONBOARD-CHAT-002 ONBOARD-CHAT-003
  def complete_chat_api_key
    result = Onboarding::ConfigureChatRunner.call(
      account: current_account,
      user: current_user,
      api_service_type: params.dig(:chat_api_key, :api_service_type),
      api_key: params.dig(:chat_api_key, :api_key)
    )
    redirect_to chat_session_path(result.chat_session), notice: "Welcome! Ask anything while we finish setting up Paid."
  end

  # @spec ONBOARD-CHAT-018
  def complete_github_connection
    if params[:github_installation_id].present?
      installation = active_installation(params[:github_installation_id])
      Onboarding::CompleteStep.call(
        account: current_account,
        step: "github_token",
        metadata: { github_installation_id: installation.id }
      )
      return redirect_to_next_step
    end

    token = current_account.github_tokens.build(
      name: params.dig(:github_token, :name),
      token: params.dig(:github_token, :token)
    )
    token.created_by = current_user
    token.save!
    GithubTokenValidationJob.perform_later(token.id)
    Onboarding::CompleteStep.call(
      account: current_account,
      step: "github_token",
      metadata: { github_token_id: token.id }
    )
    redirect_to_next_step
  end

  def complete_first_project
    attributes = params.require(:project).permit(:name, :owner, :repo, :github_token_id, :github_installation_id)
    @first_project = project = current_account.projects.build(attributes.slice(:name, :owner, :repo))
    assign_project_credential(project, attributes)
    project.created_by = current_user
    project.allowed_github_usernames = [ project.owner ] if project.allowed_github_usernames.blank?

    fetch_and_save_project(project)
  end

  def complete_integrations
    Onboarding::CompleteStep.call(account: current_account, step: "integrations")
    redirect_to_next_step
  end

  def complete_configure_defaults
    Onboarding::ApplyDefaultPosture.call(
      account: current_account,
      actor: current_user,
      choice: params[:operating_posture].to_s,
      overrides: posture_overrides
    )
    Onboarding::ProvisionDefaults.call(account: current_account)
    Onboarding::CompleteStep.call(
      account: current_account,
      step: "configure_defaults",
      metadata: { operating_posture: params[:operating_posture].presence || "standard" }
    )
    redirect_to dashboard_path, notice: "Welcome to Paid! Your workspace is ready."
  end

  def posture_overrides
    {
      "auto_merge_mode" => params[:auto_merge_mode],
      "tdd_mode" => params[:tdd_mode]
    }.compact_blank
  end

  def prepare_default_posture
    project = Onboarding::DefaultPosture.first_project(current_account)
    return if project.blank?

    @posture_project = project
    @posture_plan = Onboarding::DefaultPosture.plan_for(project: project, actor: current_user)
  end

  def active_installation(id)
    current_account.github_installations.active.find_by(id:) ||
      raise(ArgumentError, "Choose an active GitHub App installation for this workspace.")
  end

  # @spec ONBOARD-CHAT-018
  def assign_project_credential(project, attributes)
    installation_id = attributes[:github_installation_id].presence
    token_id = attributes[:github_token_id].presence
    unless [ installation_id, token_id ].compact.one?
      raise ArgumentError, "Select one GitHub App installation or personal access token."
    end

    if installation_id
      installation = active_installation(installation_id)
      project.github_installation = installation
      refresh_installation_repositories(installation) unless installation.repository_selection == "all"
      unless installation.covers_repository?(project.full_name)
        raise ArgumentError, "Grant the GitHub App access to #{project.full_name} and try again."
      end
    else
      project.github_token = current_account.github_tokens.active.find_by(id: token_id)
      raise ArgumentError, "Choose an active GitHub token for this workspace." unless project.github_token
    end
  end

  # The coverage check below must answer from GitHub rather than from the
  # repository list the browser already had, so the installation's list is
  # refreshed here. A failed refresh keeps the step retryable.
  def refresh_installation_repositories(installation)
    installation.cached_repositories
  rescue Github::InstallationRepositories::Error, Github::AppJwt::Error => e
    raise ArgumentError, "GitHub App repository access could not be refreshed. #{e.message}"
  end

  def fetch_and_save_project(project)
    client = project.client
    repo_data = client.repository("#{project.owner}/#{project.repo}")

    project.github_id = repo_data.id
    project.name = project.name.presence || repo_data.name
    project.default_branch = repo_data.default_branch
    project.primary_language = repo_data.language
    project.save!

    Onboarding::CompleteStep.call(
      account: current_account,
      step: "first_project",
      metadata: { project_id: project.id }
    )
    redirect_to_next_step
  rescue GithubClient::Error, Github::AppInstallation::Error, Github::AppJwt::Error => e
    @current_step = current_account.onboarding_steps.find_by(step: "first_project")
    flash.now[:alert] = "GitHub error: #{e.message}"
    render :show, status: :unprocessable_content
  end

  def redirect_to_next_step
    next_step = current_account.current_onboarding_step
    if next_step
      redirect_to onboarding_path
    else
      redirect_to dashboard_path, notice: "Welcome to Paid! Your workspace is ready."
    end
  end
end
