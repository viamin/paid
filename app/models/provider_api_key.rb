# frozen_string_literal: true

require "set"

class ProviderApiKey < ApplicationRecord
  has_logidze
  belongs_to :user
  has_many :runners, -> { kept }, dependent: :restrict_with_error
  has_many :providers, -> { kept }, class_name: "Provider", dependent: :restrict_with_error

  encrypts :api_key

  validates :name, presence: true, length: { maximum: 100 }
  validates :name, uniqueness: { scope: :user_id }
  validates :api_key, presence: true
  validates :api_service_type, presence: true, length: { maximum: 50 }

  validate :api_service_type_must_be_valid
  validate :retired_secret_must_not_move_to_another_provider

  scope :ordered, -> { order(:name) }
  scope :for_api_service_type, ->(service_type) {
    where(api_service_type: service_type)
  }
  # @spec DIRECT-OUTBOUND-CATALOG-012
  scope :without_retired_providers, -> { where.not(api_service_type: RunnerSupport::RETIRED_API_SERVICE_TYPES.keys) }

  # Returns true when this API key's service type is compatible with the
  # given provider. Providers with a fixed service type (claude → anthropic)
  # are checked against ProviderSupport::PROVIDER_API_SERVICE_TYPE. Providers
  # that support multiple upstream API providers (opencode, kilocode, pi)
  # resolve compatibility from their provider-specific service-type sets.
  DYNAMIC_API_PROVIDER_KEYS = %w[opencode kilocode pi].to_set.freeze

  def compatible_with?(provider_key)
    if DYNAMIC_API_PROVIDER_KEYS.include?(provider_key.to_s)
      compatible_dynamic_service_type?(provider_key)
    else
      static_type = ProviderSupport.api_service_type_for(provider_key)
      return api_service_type == static_type if static_type

      static_type = RunnerSupport.api_service_type_for(provider_key)
      static_type.present? && api_service_type == static_type
    end
  end

  def self.api_service_type_options
    RunnerSupport.api_service_types.map { |key, label| [ label, key ] }
  end

  def display_api_service_type
    RunnerSupport.api_service_type_label(api_service_type)
  end

  # True when this key targets a provider whose direct API Paid retired. The
  # record stays in the database so historical runs and usage records keep
  # resolving, but the key can no longer back a new runner configuration.
  def retired_provider?
    RunnerSupport.retired_api_service_type?(api_service_type)
  end

  def masked_api_key
    raw = api_key.to_s
    if raw.length > 12
      "#{raw[0..7]}****#{raw[-4..]}"
    else
      "****"
    end
  end

  private

  def compatible_dynamic_service_type?(provider_key)
    case provider_key.to_s
    when "pi"
      Provider::PI_API_PROVIDERS.values.any? { |config| config[:service_type] == api_service_type }
    else
      Provider::DIRECT_OUTBOUND_SERVICE_TYPES.include?(api_service_type)
    end
  end

  def api_service_type_must_be_valid
    return if api_service_type.blank?

    normalized = api_service_type.to_s.strip.downcase
    self.api_service_type = normalized

    if RunnerSupport.retired_api_service_type?(normalized)
      # A stored key that already targets a retired provider may still be
      # renamed or have its secret rotated; creating one, or pointing an
      # existing key at a retired provider, is refused.
      return if persisted? && !will_save_change_to_api_service_type?

      errors.add(:api_service_type, RunnerSupport.retired_api_service_type_rejection(normalized))
      return
    end

    return if RunnerSupport.api_service_types.key?(normalized)

    errors.add(:api_service_type, "is not a supported API service type")
  end

  # Moving a retired key to a supported provider replaces it, so it needs a
  # new secret: the retired provider's secret is never sent to another one.
  # @spec DIRECT-OUTBOUND-CATALOG-012
  def retired_secret_must_not_move_to_another_provider
    return unless persisted? && will_save_change_to_api_service_type?
    return unless RunnerSupport.retired_api_service_type?(api_service_type_in_database)
    return if will_save_change_to_api_key?

    errors.add(:api_key, "must be replaced with a key for the new provider")
  end
end
