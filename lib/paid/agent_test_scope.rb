# frozen_string_literal: true

module Paid
  module AgentTestScope
    # @spec QUALITY-LOOPS-012
    def self.check!(agent_run_id:, selected_files:, suite_files:)
      return if agent_run_id.to_s.empty? || suite_files.empty?

      selected = selected_files.map { |file| File.expand_path(file) }
      return unless (suite_files.map { |file| File.expand_path(file) } - selected).empty?

      raise ArgumentError, "Full-suite tests are reserved for CI. Run explicit affected spec files or an impact-selected subset inside agent runs."
    end
  end
end
