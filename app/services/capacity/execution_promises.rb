# frozen_string_literal: true

module Capacity
  # Waiting claims reserve future growth, not already-observed usage.
  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
  class ExecutionPromises
    def self.capture(now: Time.current)
      reservations = TenantContext.with_system_access do
        ExecutionReservation.promised.where(started_at: nil).where("request_expires_at > ?", now).to_a
      end
      new(reservations)
    end

    def initialize(reservations)
      @reservations = reservations
    end

    def excluding(reservation)
      return self unless reservation

      self.class.new(@reservations.reject { |entry| entry.id == reservation.id })
    end

    def count(**filters)
      matching(filters).sum(&:concurrency_units)
    end

    def requested_resources(**filters)
      matching(filters).each_with_object(RequestedResources.zero) do |entry, totals|
        totals.each_key { |resource| totals[resource] += entry.public_send(resource) }
      end
    end

    private

    def matching(filters)
      @reservations.select do |entry|
        filters.all? { |field, values| Array(values).include?(entry.public_send(field)) }
      end
    end
  end
end
