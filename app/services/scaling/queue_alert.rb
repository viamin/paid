# frozen_string_literal: true

module Scaling
  class QueueAlert
    def self.call(...)
      new(...).call
    end

    def initialize(account:, alerts:)
      @account = account
      @alerts = alerts
    end

    def call
      alerts.each { |alert| publish_notification(alert) }
      resolve_cleared_queues
    end

    private

    attr_reader :account, :alerts

    # @spec NOTIFICATION-SEVERITY-002 RAILS-CONTROL-PLANE-048
    def publish_notification(alert)
      latency = alert.target_latency_seconds.present?
      description = if latency
        "#{alert.queue_name} has waited #{alert.latency_seconds} seconds to start " \
          "(target: #{alert.target_latency_seconds} seconds; #{alert.depth} due items)."
      else
        "#{alert.queue_name} (#{alert.queue_type}) has #{alert.depth} pending items (threshold: #{alert.threshold})"
      end
      Notifications::Publish.call(
        account: account,
        source: "queue_monitor",
        subject: account,
        severity: :info,
        title: "Queue #{latency ? 'latency' : 'depth'} #{alert.severity}: #{alert.queue_name}",
        description: description,
        metadata: {
          queue_name: alert.queue_name,
          queue_type: alert.queue_type,
          depth: alert.depth,
          threshold: alert.threshold,
          latency_seconds: alert.latency_seconds,
          target_latency_seconds: alert.target_latency_seconds
        }.compact,
        action_url: "/dashboard",
        nav_section: "dashboard"
      )
    end

    def resolve_cleared_queues
      alerted_queue_names = alerts.map(&:queue_name)

      scope = Notification.where(
        account: account,
        source: "queue_monitor"
      ).active

      if alerted_queue_names.any?
        scope = scope.where.not("metadata->>'queue_name' IN (?)", alerted_queue_names.map(&:to_s))
      end

      scope.update_all(resolved_at: Time.current)
    end
  end
end
