# frozen_string_literal: true

class LlmModel < ApplicationRecord
  has_logidze
  CATEGORIES = %w[general coding planning review].freeze
  PROVIDERS = %w[anthropic openai google mistral meta cohere].freeze
  TIERS = %w[low mid high].freeze
  PRICING_TIERS = %w[paid free freemium].freeze
  DATA_TRAINING_RISKS = %w[none possible unknown].freeze
  # "sample" rows are dated worked-example evidence attachments imported by
  # ModelEvidence::Import. They are created inactive so selection and
  # dropdowns never pick them up.
  CATALOG_SOURCES = %w[seeded openrouter_sync openrouter_zdr_sync manual sample].freeze
  # Sentinel dropdown value when a direct-outbound provider (see
  # Runner::DIRECT_OUTBOUND_API_PROVIDERS) has no active catalog rows: render
  # only this entry (e.g. labeled "Custom") so the user can still type a model
  # id by hand instead of showing an empty select. Defined once here — not in
  # each dropdown-building call site — so #3663's Runners::ModelOptions
  # consumes this contract rather than reinventing the empty-provider case.
  # @spec DIRECT-OUTBOUND-CATALOG-005
  CUSTOM_MODEL_OPTION = "custom"

  belongs_to :free_variant_of, class_name: "LlmModel", optional: true
  has_many :model_selections, dependent: :restrict_with_error
  has_many :configuration_bundles, dependent: :nullify
  has_many :model_availability_checks, dependent: :destroy
  has_many :llm_model_prices, dependent: :destroy
  has_many :model_benchmark_results, dependent: :destroy
  has_many :llm_model_aliases, dependent: :destroy

  validates :model_id, presence: true, uniqueness: true
  validates :display_name, presence: true
  validates :provider, presence: true, length: { maximum: 50 }
  validates :category, presence: true, inclusion: { in: CATEGORIES }
  validates :tier, inclusion: { in: TIERS }, allow_nil: true
  validates :pricing_tier, inclusion: { in: PRICING_TIERS }
  validates :data_training_risk, inclusion: { in: DATA_TRAINING_RISKS }, allow_nil: true
  validates :catalog_source, inclusion: { in: CATALOG_SOURCES }
  validates :capability_score, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 10 }, allow_nil: true
  validates :input_cost_per_million, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :output_cost_per_million, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  scope :active, -> { where(active: true) }
  scope :by_provider, ->(provider) { where(provider: provider) }
  scope :by_category, ->(category) { where(category: category) }
  scope :by_capability, -> { order(Arel.sql("capability_score DESC NULLS LAST")) }
  scope :by_tier, ->(tier) { where(tier: tier) }
  scope :by_pricing_tier, ->(pricing_tier) { where(pricing_tier: pricing_tier) }
  scope :free, -> { by_pricing_tier("free") }
  scope :paid, -> { by_pricing_tier("paid") }
  scope :openrouter_synced, -> { where(catalog_source: "openrouter_sync") }
  scope :openrouter_synced_free, -> { free.openrouter_synced }
  # Endpoint-discovered rows are OpenRouter routes, not direct vendor catalog
  # entries. Ordinary runner catalogs must opt out unless explicitly querying ZDR.
  scope :excluding_openrouter_zdr_synced, -> { where.not(catalog_source: "openrouter_zdr_sync") }
  # Catalog rows that are NOT OpenRouter-synced free variants. First-party
  # drift detection compares the seeded catalog against the RubyLLM registry;
  # OpenRouter free models are sourced and lifecycle-managed by FreeModels::Sync
  # against the OpenRouter catalog, so excluding them avoids false-positive
  # retirement alerts.
  scope :excluding_openrouter_synced_free, -> {
    where("NOT (catalog_source = ? AND pricing_tier = ?)", "openrouter_sync", "free")
  }
  scope :affordable, ->(budget_cents, avg_tokens) {
    return active if budget_cents.nil?

    # Always filter to active models, then exclude unknown pricing
    active
      .where.not(input_cost_per_million: nil)
      .where.not(output_cost_per_million: nil)
      .where(
        "((input_cost_per_million + output_cost_per_million) / 2 * :tokens / 1000000 * 100) <= :budget",
        tokens: avg_tokens,
        budget: budget_cents
      )
  }

  def estimated_cost(input_tokens, output_tokens)
    input_cost = (input_cost_per_million || 0) * BigDecimal(input_tokens.to_s) / BigDecimal("1000000")
    output_cost = (output_cost_per_million || 0) * BigDecimal(output_tokens.to_s) / BigDecimal("1000000")
    ((input_cost + output_cost) * 100).round.to_i
  end

  def free?
    pricing_tier == "free"
  end

  def below_quality_bar?
    ActiveModel::Type::Boolean.new.cast(metadata["below_quality_bar"])
  end

  def reasoning_supported?
    ActiveModel::Type::Boolean.new.cast(metadata["supports_reasoning"]) ||
      Array(metadata["supported_parameters"]).map(&:to_s).include?("reasoning")
  end

  # Allowed reasoning/thinking-effort values for this model, most permissive
  # first. The catalog row must declare the values: a reasoning capability
  # without an effort-value contract is insufficient to expose a control.
  # This avoids assuming a Paid-wide provider enum for models whose supported
  # levels differ or are unknown.
  # @spec CHAT-THINKING-EFFORT-001
  def reasoning_effort_values
    return [] unless reasoning_supported?

    Array(metadata["reasoning_effort_values"]).map(&:to_s).presence || []
  end

  def expired?
    expires_at.present? && expires_at <= Time.current
  end

  # True when an operator has explicitly pinned this row's active state
  # (via #operator_disable! / #operator_enable!), rather than the value
  # simply reflecting the last catalog snapshot. Models::SeedKnownModels
  # consults this so a scheduled sync never silently overrides an explicit
  # operator decision.
  # @spec MODEL-AVAILABILITY-002
  def operator_managed_active?
    !operator_active_override.nil?
  end

  def operator_disable!
    update!(active: false, operator_active_override: false)
  end

  def operator_enable!
    update!(active: true, operator_active_override: true)
  end

  def clear_operator_override!
    update!(operator_active_override: nil)
  end

  def self.default_for_task(category)
    active.by_category(category).by_capability.first || active.by_capability.first
  end

  def self.find_by_model_id(model_id)
    find_by(model_id: model_id)
  end

  # Active catalog rows for a direct-outbound provider's model dropdown,
  # ordered for display. Empty when the provider has no seeded/synced rows —
  # callers should render CUSTOM_MODEL_OPTION alone in that case rather than
  # an empty select (see the constant above).
  # @spec DIRECT-OUTBOUND-CATALOG-005
  def self.dropdown_options_for(provider)
    active.by_provider(provider).order(:display_name)
  end

  # Idempotently registers a direct-outbound runner's user-entered model id in
  # the catalog with catalog_source: "manual". Used by Runner to keep the
  # seeded/synced catalog as the source of truth for automated selection while
  # still letting users point runners at newly released models before a seed
  # update lands. Returns the existing or newly-created LlmModel.
  #
  # The bare model_id is preferred (no provider prefix) so future lookups using
  # either the qualified or bare form resolve to the same row, matching how
  # Models::SeedKnownModels stores seeded entries.
  def self.upsert_manual_catalog_entry(model_id:, provider:)
    existing = find_by(model_id: model_id)
    return existing if existing

    create!(
      model_id: model_id,
      display_name: model_id.to_s.tr("_", " ").split.map(&:capitalize).join(" ").presence || model_id.to_s,
      provider: provider,
      category: "coding",
      tier: "mid",
      active: true,
      catalog_source: "manual",
      pricing_tier: "paid"
    )
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    find_by!(model_id: model_id)
  end
end
