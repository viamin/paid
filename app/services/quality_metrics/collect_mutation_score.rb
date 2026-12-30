# frozen_string_literal: true

module QualityMetrics
  class CollectMutationScore
    def self.call(...)
      new(...).call
    end

    def initialize(agent_run:)
      @agent_run = agent_run
    end

    def call # @spec QUALITY-LOOPS-014
      results = if agent_run.worktree_path == Containers::Provision::WORKSPACE_MOUNT ||
          agent_run.external_metadata.key?("mutation_result")
        MutantResultsReader.parse(agent_run.external_metadata["mutation_result"], nil)
      else
        MutantResultsReader.read(agent_run.worktree_path)
      end
      return nil unless results && results[:errored].to_i.zero?

      total = results.fetch(:total_mutations)
      killed = results.fetch(:killed_mutations)
      return nil if total.zero?

      (killed.to_f / total).round(4)
    end

    private

    attr_reader :agent_run
  end
end
