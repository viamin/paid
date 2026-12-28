# frozen_string_literal: true

# @spec KNOWLEDGE-019
class CollectorContainerLease < ApplicationRecord
  belongs_to :collector_run

  validates :token, :host, :expires_at, presence: true
  validates :token, uniqueness: true
end
