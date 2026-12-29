# frozen_string_literal: true

module ModelEvidence
  # Resolves an alias to the target model effective at an as-of time.
  # Later mappings never rewrite earlier ones, so resolving the same alias
  # at a past time keeps returning the same target.
  #
  # @spec MODEL-EVIDENCE-005
  class ResolveAlias
    def self.call(alias_name:, as_of: Time.current)
      return nil if alias_name.blank?

      LlmModelAlias.by_name(alias_name).effective_at(as_of).first
    end
  end
end
