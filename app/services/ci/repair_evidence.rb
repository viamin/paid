# frozen_string_literal: true

module Ci
  # Provider attempt IDs change on rerun without establishing a different failure.
  # @spec AUTO-MERGE-023
  module RepairEvidence
    KEY = "ci_repair_evidence"

    def self.call(checks)
      checks.map do |check|
        { "name" => check[:name], "app_slug" => check[:app_slug], "conclusion" => check[:conclusion],
          "output_digest" => Digest::SHA256.hexdigest(check[:output_text].to_s) }
      end.uniq.sort_by { |check| check.values.map(&:to_s) }
    end
  end
end
