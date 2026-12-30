# frozen_string_literal: true

module Ci
  # Provider attempt IDs change on rerun without establishing a different failure.
  # @spec AUTO-MERGE-025
  module RepairEvidence
    KEY = "ci_repair_evidence"

    EMPTY_OUTPUT_DIGEST = Digest::SHA256.hexdigest("")

    def self.call(checks)
      checks.map do |check|
        { "name" => check[:name], "app_slug" => check[:app_slug], "conclusion" => check[:conclusion],
          "output_digest" => check[:output_text].presence && Digest::SHA256.hexdigest(check[:output_text]) }
      end.uniq.sort_by { |check| check.values.map(&:to_s) }
    end

    # An absent summary cannot establish a change. Older receipts used the
    # digest of the empty string for absent output.
    def self.matches?(recorded, observed)
      return false unless recorded.is_a?(Array) && recorded.size == observed.size

      recorded.zip(observed).all? do |previous, current|
        next false unless previous.is_a?(Hash) && current.is_a?(Hash)
        next false unless previous.except("output_digest") == current.except("output_digest")

        digest = current["output_digest"]
        digest.blank? || digest == EMPTY_OUTPUT_DIGEST || digest == previous["output_digest"]
      end
    end
  end
end
