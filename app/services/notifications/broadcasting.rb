# frozen_string_literal: true

module Notifications
  module Broadcasting
    private

    # @spec NOTIFICATION-SEVERITY-004 NOTIFICATION-SEVERITY-020
    def broadcast_notification_updates(account, user: nil)
      Turbo::StreamsChannel.broadcast_replace_to(
        user || account, :notification_updates,
        target: "notification_bell",
        partial: "notifications/bell_refresh"
      )
    end
  end
end
