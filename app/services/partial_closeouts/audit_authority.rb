# frozen_string_literal: true

module PartialCloseouts
  # The executing authority for a report-only acceptance audit.
  #
  # An acceptance audit is not issue preparation: it is the closeout report
  # whose result may authorize the delegated GitHub closure. Its authority is
  # the delegated Merge/issue-closure policy captured when the audit was
  # admitted, and that captured authority must still be current when the
  # queued audit starts. A project that delegates no issue closure captured
  # no authority to withdraw, so its report-only audit stays under the
  # ordinary continuation guards.
  #
  # Dequeue and recovery read the same decision, so an audit never starts and
  # is never re-seeded under an authority that has been withdrawn.
  #
  # @spec PARTIAL-CLOSEOUT-066 @spec PROJECT-DELEGATION-010
  class AuditAuthority
    Decision = Data.define(:permitted, :reason) do
      def permitted? = permitted
    end

    def self.call(issue:, request: nil)
      new(issue:, request:).call
    end

    # Whether the delegated closeout authority is in force now. A withdrawn
    # authority is an operator decision, so recovery must not revive the
    # audit it withdrew.
    def self.authority_in_place?(issue:)
      Issues::AutoResolveCloseout.authority_signature(issue).present?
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
