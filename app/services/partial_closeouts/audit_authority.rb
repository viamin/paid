# frozen_string_literal: true

module PartialCloseouts
  # Captured delegated Merge/issue-closure authority for report-only audits.
  # Without a captured signature, the caller retains Issue preparation policy.
  # Dequeue binds the captured signature; recovery needs current authority
  # for a fresh request instead of restarting the cancelled execution.
  # @spec AUTOMATION-PHASES-020 PROJECT-DELEGATION-009
  class AuditAuthority
    Decision = Data.define(:permitted, :reason) do
      def permitted? = permitted
    end

    def self.call(issue:, request: nil)
      new(issue:, request:).call
    end

    def self.authority_in_place?(issue:)
      current_signature(issue:).present?
    end

    def self.current_signature(issue:)
      issue.project&.reload
      Issues::AutoResolveCloseout.authority_signature(issue)
    end

    def initialize(issue:, request: nil)
      @issue = issue
      @request = request
    end

    def call
      # Only a captured delegated policy may override ordinary phase policy.
      return unless captured_signature.present?

      if captured_signature == self.class.current_signature(issue:)
        return Decision.new(permitted: true, reason: :delegated_closure_authority)
      end

      Decision.new(permitted: false, reason: :closure_authority_withdrawn)
    end

    private

    attr_reader :issue, :request

    # The authority the audit was admitted under.
    def captured_signature
      request&.evidence&.dig("closeout_policy_signature")
    end
  end
end
