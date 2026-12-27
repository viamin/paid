# frozen_string_literal: true

module PullRequests
  # Publishes the authoritative lifecycle surface for a reconciled empty repair.
  # @spec FOCUSED-RUN-008 PARTIAL-CLOSEOUT-029
  class EmptyRepairCloseoutBody
    HEADING = "## Delivery closeout"

    def self.call(...) = new(...).call

    def initialize(body:, issue:, project:, outcome:)
      @body = body.to_s
      @issue = issue
      @project = project
      @outcome = outcome.to_sym
    end

    def call
      replace_section(source_closure_body, section)
    end

    private

    attr_reader :body, :issue, :outcome, :project

    def source_closure_body
      SourceClosureBody.call(body:, issue:, project:, disposition: source_disposition)
    end

    def source_disposition
      outcome == :already_represented ? PartialCloseouts::SourceClosureDisposition::CLOSE : PartialCloseouts::SourceClosureDisposition::TRACK
    end

    def section
      [ HEADING, "", "- Delivery: #{delivery}", "- Source association: #{source_reference}",
        "- Technical outcome: #{technical_outcome}", "- Next action: #{next_action}" ].join("\n")
    end

    def delivery
      outcome == :already_represented ? "Source acceptance is already represented at the current base." : "Repair withdrawn; the current range is empty and source acceptance remains unmet."
    end

    def source_reference
      "#{source_disposition == PartialCloseouts::SourceClosureDisposition::CLOSE ? "Closes" : "Tracks"} ##{issue.github_number}"
    end

    def technical_outcome
      outcome == :already_represented ? "The current source assessment authorizes acceptance." : "The current source assessment does not authorize acceptance."
    end

    def next_action
      outcome == :already_represented ? "Continue the existing pull request lifecycle." : "Continue repair on this pull request."
    end

    def replace_section(markdown, replacement)
      pattern = /^#{Regexp.escape(HEADING)}\n.*?(?=^## |\z)/m
      return markdown.sub(pattern) { "#{replacement}\n\n" } if markdown.match?(pattern)

      "#{markdown.rstrip}\n\n#{replacement}\n"
    end
  end
end
