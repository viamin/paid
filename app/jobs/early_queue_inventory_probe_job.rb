# frozen_string_literal: true

# @spec TEST-SUITE-050
# Temporary draft-PR acceptance probe; remove before marking the PR ready.
class EarlyQueueInventoryProbeJob < ApplicationJob
  queue_as :maintenance
end
