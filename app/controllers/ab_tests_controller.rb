# frozen_string_literal: true

class AbTestsController < ApplicationController
  before_action :set_prompt
  before_action :set_ab_test, only: [ :show, :start, :cancel, :promote ]
  skip_after_action :verify_authorized, only: :index

  def index
    @cohort_counts = @prompt.ab_tests.joins(:ab_test_cohorts).group("ab_tests.id").count
    @ab_tests = policy_scope(AbTest).where(prompt: @prompt)
                                    .includes(:control_version, :winner_variant, :ab_test_variants)
                                    .order(created_at: :desc)
  end

  def show
    authorize @ab_test
    @variants = @ab_test.ab_test_variants.includes(:prompt_version).order(is_control: :desc)
    if @ab_test.issue_cohort?
      @delivery_report = AbTests::DeliveryReport.call(ab_test: @ab_test)
    else
      @analysis = analyze_if_available(@variants)
    end
    respond_to do |format|
      format.html
      format.json { render json: @delivery_report || @ab_test }
    end
  end

  def new
    @ab_test = @prompt.ab_tests.build
    authorize @ab_test
    @versions = available_versions
    @repair_versions = repair_versions
    @selected_repair_version_ids = {}
  end

  def create
    authorize @prompt.ab_tests.build, :create?

    create_options = {
      prompt: @prompt,
      name: ab_test_params[:name],
      description: ab_test_params[:description],
      variant_version_ids: selected_variant_ids,
      assignment_unit: ab_test_params[:assignment_unit].presence || "agent_run",
      repair_prompt_version_ids: ab_test_params[:repair_prompt_version_ids]&.to_h || {}
    }

    # Use strict parsing so invalid input (e.g. "abc") raises an error
    # instead of silently coercing to 0/0.0 via to_i/to_f.
    begin
      create_options[:min_samples_per_variant] = Integer(ab_test_params[:min_samples_per_variant]) if ab_test_params[:min_samples_per_variant].present?
      create_options[:observation_window_days] = Integer(ab_test_params[:observation_window_days]) if ab_test_params[:observation_window_days].present?
      create_options[:confidence_threshold] = Float(ab_test_params[:confidence_threshold]) if ab_test_params[:confidence_threshold].present?
    rescue ArgumentError
      raise ArgumentError, "Invalid numeric input: please enter valid numbers for samples, confidence and the observation window"
    end

    ab_test = AbTests::Create.call(**create_options)

    redirect_to prompt_ab_test_path(@prompt, ab_test), notice: "A/B test was successfully created."
  rescue ArgumentError, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    @ab_test = @prompt.ab_tests.build(
      name: ab_test_params[:name],
      description: ab_test_params[:description],
      assignment_unit: ab_test_params[:assignment_unit].presence || "agent_run",
      observation_window_days: ab_test_params[:observation_window_days].presence || 14,
      min_samples_per_variant: ab_test_params[:min_samples_per_variant],
      confidence_threshold: ab_test_params[:confidence_threshold]
    )
    message = case e
    when ActiveRecord::RecordInvalid then e.record.errors.full_messages.join(", ")
    when ArgumentError then e.message
    when ActiveRecord::RecordNotFound then "One or more selected variants could not be found"
    end
    Rails.logger.warn(message: "ab_tests.create_failed", error_class: e.class.name, error_message: e.message)
    @ab_test.errors.add(:base, message)
    @selected_repair_version_ids = ab_test_params[:repair_prompt_version_ids]&.to_h || {}
    @selected_variant_ids = Array(ab_test_params[:variant_version_ids]).reject(&:blank?).filter_map { |id| Integer(id, exception: false) }
    @versions = available_versions
    @repair_versions = repair_versions
    render :new, status: :unprocessable_content
  end

  def start
    authorize @ab_test, :update?
    @ab_test.start!
    redirect_to prompt_ab_test_path(@prompt, @ab_test), notice: "A/B test has been started."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to prompt_ab_test_path(@prompt, @ab_test), alert: e.record.errors.full_messages.join(", ")
  end

  def cancel
    authorize @ab_test, :update?
    @ab_test.cancel!
    redirect_to prompt_ab_test_path(@prompt, @ab_test), notice: "A/B test has been cancelled."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to prompt_ab_test_path(@prompt, @ab_test), alert: e.record.errors.full_messages.join(", ")
  end

  def promote
    authorize @ab_test, :update?
    promoter = AbTests::PromoteWinner.new(ab_test: @ab_test)
    promoter.promote
    redirect_to prompt_ab_test_path(@prompt, @ab_test),
                notice: promotion_notice(promoter)
  rescue ArgumentError, ActiveRecord::RecordInvalid => e
    message = e.is_a?(ActiveRecord::RecordInvalid) ? e.record.errors.full_messages.join(", ") : e.message
    redirect_to prompt_ab_test_path(@prompt, @ab_test), alert: message
  end

  private

  def set_prompt
    @prompt = policy_scope(Prompt).find(params[:prompt_id])
  end

  def set_ab_test
    @ab_test = @prompt.ab_tests.find(params[:id])
  end

  def ab_test_params
    params.require(:ab_test).permit(:name, :description, :min_samples_per_variant, :confidence_threshold,
                                    :assignment_unit, :observation_window_days,
                                    variant_version_ids: [], repair_prompt_version_ids: {})
  end

  def selected_variant_ids
    Array(ab_test_params[:variant_version_ids]).reject(&:blank?).map { |id| Integer(id) }
  rescue ArgumentError
    raise ArgumentError, "Invalid variant selection: please choose valid versions"
  end

  def repair_versions
    return PromptVersion.none unless @prompt.project_id && @prompt.slug == "coding.issue_implementation"

    Prompt.resolve("coding.pr_review_rebase", project: @prompt.project)&.prompt_versions&.activatable&.order(version: :desc) || PromptVersion.none
  end

  def available_versions
    @prompt.prompt_versions.order(version: :desc)
  end

  def analyze_if_available(variants)
    return unless variants.any? { |v| v.sample_count > 0 }

    # Completed tests always show analysis (final result).
    # Running tests only compute analysis once sufficient samples exist to avoid
    # expensive per-request score aggregation while data is still sparse.
    return unless @ab_test.completed? || (@ab_test.running? && @ab_test.sufficient_samples?)

    # First, try to use the last cached result (even if slightly stale) without
    # recomputing — keeps GET requests read-only for running tests and avoids
    # expensive score aggregation between write-path analysis intervals.
    analysis = @ab_test.cached_or_compute_analysis(persist: false)

    # For completed tests, if the cache is missing, compute and persist analysis
    # so that completed tests truly always show a final result.
    if analysis.nil? && @ab_test.completed?
      analysis = @ab_test.cached_or_compute_analysis(persist: true)
    end

    analysis
  end

  def promotion_notice(promoter)
    winning_version = @ab_test.winner_variant.prompt_version
    if promoter.gated?
      "Winner queued for review. v#{winning_version.version} must be approved before it can become active."
    else
      "Winner promoted! v#{winning_version.version} is now the current version."
    end
  end
end
