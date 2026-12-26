# frozen_string_literal: true

module Lid
  # Formats the "## LID Coherence Soft-Block" markdown section surfaced in
  # PR bodies and PR update comments when an agent run's coherence check
  # failed. Shared by CreatePullRequestActivity and
  # CompleteExistingPrRunActivity so the two callers stay in sync.
  class CoherenceSection
    MAX_DETAIL_LINES = 12

    # @spec LID-RUNS-018
    def self.render(agent_run, closing_note:)
      coherence = agent_run.external_metadata["lid_coherence"]
      return if coherence.blank? || coherence["status"] != "failed"

      [
        "## LID Coherence Soft-Block",
        "",
        coherence["summary_line"],
        *detail_lines(coherence),
        "",
        closing_note
      ].join("\n")
    end

    # Actionable file/ID/base/head evidence lines (spec-ID collisions and
    # duplicate declarations), bounded so a large report cannot flood the
    # PR body. The revision line ties that evidence to the compared
    # base/head/target SHAs, and any advisory notes (e.g. a skipped or
    # degraded sub-check) travel with it so a "0 collisions" count is never
    # mistaken for a verified absence.
    def self.detail_lines(coherence)
      details = Array(coherence["collision_details"]) + Array(coherence["duplicate_details"])
      notes = Array(coherence["collision_notes"]).map { |note| "Note: #{note}." }
      revision_line = coherence["collision_revision_line"]

      evidence = [ *Array(revision_line), *details, *notes ]
      return [] if evidence.empty?

      lines = evidence.first(MAX_DETAIL_LINES)
      remainder = evidence.size - lines.size
      lines << "… and #{remainder} more findings in the full report." if remainder.positive?
      [ "", *lines ]
    end
  end
end
