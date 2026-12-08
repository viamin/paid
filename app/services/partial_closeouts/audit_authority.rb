# frozen_string_literal: true

module PartialCloseouts
  # Captured delegated Merge/issue-closure authority for report-only audits.
  # Without a captured signature, the caller retains Issue preparation policy.
  # Dequeue and recovery require the captured authority to remain current.
  # @spec AUTOMATION-PHASES-020 PROJECT-DELEGATION-009
  class AuditAuthority
    Decision = Data.define(:permitted, :reason) do
      def permitted? = permitted
    end

    def self.call(issue:, request: nil)
      new(issue:, request:).call
    end

    def initialize(issue:, request: nil)
      @issue = issue
      @request = request
    end

    def call
      # Only a captured delegated policy may override ordinary phase policy.
      return unless captured_signature.present?

      return Decision.new(permitted: true, reason: :delegated_closure_authority) if captured_signature == current_signature

      Decision.new(permitted: false, reason: :closure_authority_withdrawn)
    end

    private

    attr_reader :issue, :request

    # The authority the audit was admitted under.
    def captured_signature
      request&.evidence&.dig("closeout_policy_signature")
    end

    # The authority in force now: nil when the project delegates no issue
    # closure, or when the delegated policy no longer permits it.
    def current_signature
      issue.project&.reload
      Issues::AutoResolveCloseout.authority_signature(issue)
    end
  end
end
