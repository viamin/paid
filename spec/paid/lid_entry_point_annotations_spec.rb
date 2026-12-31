# frozen_string_literal: true

require "rails_helper"

# QUALITY-LOOPS-014 names its implementation entry points in its *Code:* list.
# The coherence check proves that an annotation points at an existing spec ID,
# but not that a named entry point keeps its annotation, so a dropped
# annotation would otherwise go unnoticed until a review round.
RSpec.describe "QUALITY-LOOPS-014 implementation entry points", type: :model do # @spec QUALITY-LOOPS-014
  let(:entry_points) do
    {
      "MutationSweeps::Run" => [ "app/services/mutation_sweeps/run.rb", "class Run" ],
      "MutantResultsReader" => [ "app/services/mutant_results_reader.rb", "def self.scoring_rejection" ],
      "PreCommitRequirements::Evaluate" =>
        [ "app/services/pre_commit_requirements/evaluate.rb", "def container_mutation_feedback" ],
      "QualityMetrics::CollectMutationScore" =>
        [ "app/services/quality_metrics/collect_mutation_score.rb", "def call" ],
      "QualityFeedback::ParseMutant" => [ "app/services/quality_feedback/parse_mutant.rb", "def self.from_report" ],
      "Containers::Provision" => [ "app/services/containers/provision.rb", "def seed_runner_credentials!" ],
      "Containers::GitOperations" =>
        [ "app/services/containers/git_operations.rb", "def initialize(container_service:, agent_run:" ]
    }
  end

  let(:spec_document) { "docs/intent/quality-feedback-loops/quality-feedback-loops-specs.md" }

  def annotated_entry_point(path, anchor)
    lines = Rails.root.join(path).readlines
    index = lines.index { |line| line.include?(anchor) }
    return false unless index

    first = index.positive? ? index - 1 : index
    lines[first..index].join.include?("@spec QUALITY-LOOPS-014")
  end

  it "annotates every entry point named by QUALITY-LOOPS-014" do
    missing = entry_points.reject { |_name, (path, anchor)| annotated_entry_point(path, anchor) }.keys

    expect(missing).to be_empty, "#{missing.join(', ')} must carry @spec QUALITY-LOOPS-014"
  end

  it "names every annotated entry point in the spec document" do
    document = Rails.root.join(spec_document).read
    block = document[/^- \[x\] \*\*QUALITY-LOOPS-014\*\*.*?(?=^- \[[x ]\]\s\*\*)/m]
    expect(block).to be_present, "QUALITY-LOOPS-014 must stay defined in #{spec_document}"

    entry_points.each_key do |name|
      expect(block).to include(name), "#{name} must be listed in the QUALITY-LOOPS-014 *Code:* entry points"
    end
  end
end
