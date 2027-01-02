# frozen_string_literal: true

module Ci
  # Provider attempt IDs change on rerun without establishing a different failure.
  # @spec AUTO-MERGE-025
  module RepairEvidence
    KEY = "ci_repair_evidence"

    EMPTY_OUTPUT_DIGEST = Digest::SHA256.hexdigest("")

    # @spec FOCUSED-RUN-023 AUTO-MERGE-026
    def self.call(checks)
      checks.map do |check|
        evidence = { "name" => check[:name], "app_slug" => check[:app_slug], "conclusion" => check[:conclusion],
          "output_digest" => check[:output_text].presence && Digest::SHA256.hexdigest(check[:output_text]) }
        command = command_for(check)
        evidence["verification_command"] = command if bounded_command?(command)
        evidence
      end.uniq { |evidence| evidence.except("verification_command") }
        .sort_by { |evidence| evidence.except("verification_command").values.map(&:to_s) }
    end

    def self.verification_command(checks)
      commands = Array(checks).filter_map do |check|
        command = command_for(check)
        command if bounded_command?(command)
      end.uniq
      commands.one? ? commands.first : nil
    end

    # The provider names the command for a check under this key. The GitHub
    # checks REST API exposes no per-check command, so the production scanner
    # path never populates it, and no current caller sets it. Choosing which
    # workflow run-step is the failing check's command is a semantic judgment
    # the repair agent makes: when the provider records no command, the prompt
    # derives the failing check's own job commands from the repository's CI
    # workflow file (Ci::WorkflowCommands) and uses the labeled repository
    # test-command fallback only when that source is unavailable.
    def self.command_for(check)
      check[:verification_command]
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

    def self.bounded_command?(command)
      command.is_a?(String) && command.present? && command.length <= 500 && !command.match?(/[\r\n\x00]/)
    end
  end
end
