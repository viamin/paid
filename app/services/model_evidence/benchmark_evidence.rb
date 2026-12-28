# frozen_string_literal: true

module ModelEvidence
  # Collects the comparable coding-benchmark rows for a model at an as-of
  # time and effort, and reports the verification outcomes that decide
  # whether the evidence is usable: conflicting benchmark versions,
  # unreviewed imports, stale observations, and whether the requested
  # effort is actually supported by the model (per the catalog contract or
  # the caller's agent-harness-derived supported efforts).
  #
  # @spec MODEL-EVIDENCE-007
  # @spec MODEL-EVIDENCE-008
  class BenchmarkEvidence
    STALENESS_WINDOW = 90.days

    Evidence = Data.define(:rows, :conflicting_versions, :stale, :unreviewed, :effort_status) do
      def flags
        flags = []
        flags << :benchmark_conflict if conflicting_versions
        flags << :benchmark_unreviewed if unreviewed
        flags << :benchmark_stale if stale
        flags << :"effort_#{effort_status}"
        flags
      end
    end

    def self.for(model:, effort:, as_of:, supported_efforts: nil)
      new(model:, effort:, as_of:, supported_efforts:).resolve
    end

    def initialize(model:, effort:, as_of:, supported_efforts:)
      @model = model
      @effort = effort
      @as_of = as_of
      @supported_efforts = supported_efforts
    end

    def resolve
      return Evidence.new(rows: [], conflicting_versions: false, stale: false, unreviewed: false, effort_status: "unspecified") unless @model

      rows = matching_rows
      Evidence.new(
        rows: rows,
        conflicting_versions: conflicting_versions?(rows),
        stale: stale?(rows),
        unreviewed: rows.any? { |row| !row.reviewed? },
        effort_status: effort_status
      )
    end

    private

    attr_reader :model, :effort, :as_of, :supported_efforts

    # A version conflict is two versions of the SAME benchmark; distinct
    # benchmarks each carry their own version line without conflicting.
    def conflicting_versions?(rows)
      rows.group_by(&:benchmark_name).any? { |_, group| group.map(&:benchmark_version).uniq.size > 1 }
    end

    def matching_rows
      scope = model.model_benchmark_results.for_as_of(as_of)
      scope = scope.for_effort(effort) if effort.present?
      scope.to_a
    end

    def stale?(rows)
      newest = rows.max_by(&:evaluated_at)
      newest.present? && newest.evaluated_at < as_of - STALENESS_WINDOW
    end

    def effort_status
      return "unspecified" if effort.blank?

      known_efforts = supported_efforts || model.reasoning_effort_values
      return "unverified" if known_efforts.blank?

      known_efforts.map(&:to_s).include?(effort.to_s) ? "supported" : "unsupported"
    end
  end
end
