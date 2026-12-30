# frozen_string_literal: true

# @spec AUTO-MERGE-023
class DesignDeliverySweepJob < ApplicationJob
  PAGE_SIZE = 100

  def perform(after_id: 0, through_id: nil)
    through_id ||= DesignDeliveryAuthorization.unfinished.maximum(:id)
    return unless through_id

    records = DesignDeliveryAuthorization.unfinished.where(id: (after_id + 1)..through_id).order(:id).limit(PAGE_SIZE)
    records.each { |record| DesignDeliveryJob.perform_later(record.project_id, record.id) }
    self.class.perform_later(after_id: records.last.id, through_id:) if records.size == PAGE_SIZE
  end
end
