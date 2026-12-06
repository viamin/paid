# frozen_string_literal: true

# @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-007
class ReconcileImageExecutionsJob < ApplicationJob
  queue_as :maintenance

  def perform
  end
end
