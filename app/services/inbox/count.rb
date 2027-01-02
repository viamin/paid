# frozen_string_literal: true

module Inbox
  class Count
    # @spec OPERATOR-INBOX-010 INBOX-PHASE-RELEVANCE-005 INBOX-PHASE-RELEVANCE-009
    def self.call(user:)
      Availability.call(user:).total_count
    end
  end
end
