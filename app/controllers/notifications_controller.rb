# frozen_string_literal: true

class NotificationsController < ApplicationController
  include Notifications::Broadcasting

  def index
    authorize Notification

    if params[:bell] == "true"
      @visible_notifications = policy_scope(Notification)
      render partial: "notifications/bell"
      return
    end

    if params[:dropdown] == "true"
      @dropdown_notifications = policy_scope(Notification).active.unread.recent.limit(10)
      render partial: "notifications/dropdown_content", locals: { notifications: @dropdown_notifications }
      return
    end

    scope = policy_scope(Notification).visible.recent

    scope = scope.badging if params[:filter] == "blocking"
    scope = scope.unread if params[:filter] == "unread"
    if params[:filter] != "blocking"
      scope = scope.where(severity: params[:severity]) if params[:severity].present? && params[:severity].in?(Notification.severities.keys)
      scope = scope.where(source: params[:source]) if params[:source].present?
    end

    @pagy, @notifications = pagy(scope, limit: 25)
  end

  def read
    @notification = policy_scope(Notification).find(params[:id])
    authorize @notification
    @notification.update!(read_at: Time.current)
    broadcast_notification_updates(current_account, user: @notification.user)

    respond_to do |format|
      format.turbo_stream do
        render turbo_stream: [
          turbo_stream.replace(@notification, partial: "notifications/notification", locals: { notification: @notification }),
          turbo_stream.replace("notification_bell", partial: "notifications/bell", locals: { account: current_account })
        ]
      end
      format.html { redirect_back(fallback_location: notifications_path) }
    end
  end

  def dismiss
    @notification = policy_scope(Notification).find(params[:id])
    authorize @notification
    @notification.update!(dismissed_at: Time.current)
    broadcast_notification_updates(current_account, user: @notification.user)

    respond_to do |format|
      format.turbo_stream do
        render turbo_stream: [
          turbo_stream.remove(@notification),
          turbo_stream.replace("notification_bell", partial: "notifications/bell", locals: { account: current_account })
        ]
      end
      format.html { redirect_back(fallback_location: notifications_path) }
    end
  end

  def mark_all_read
    authorize Notification
    scope = policy_scope(Notification).active.unread
    scope = scope.badging if params[:filter] == "blocking"
    mark_visible_notifications_read(scope)

    respond_to do |format|
      format.turbo_stream do
        @notifications = policy_scope(Notification).visible.recent.limit(25)
        render turbo_stream: [
          turbo_stream.replace("notification_bell", partial: "notifications/bell", locals: { account: current_account }),
          turbo_stream.update("notifications_list") {
            render_to_string(partial: "notifications/notification", collection: @notifications, as: :notification)
          }
        ]
      end
      format.html do
        redirect_params = { filter: params[:filter], severity: params[:severity], source: params[:source] }.compact_blank
        notice = params[:filter] == "blocking" ? "Blocking notifications marked as read." : "All notifications marked as read."
        redirect_to notifications_path(**redirect_params), notice:
      end
    end
  end

  private

  # @spec NOTIFICATION-SEVERITY-004
  def mark_visible_notifications_read(scope)
    time = Time.current
    shared, personal = Notification.transaction do
      [ scope.where(user_id: nil).update_all(read_at: time),
        scope.where(user_id: current_user.id).update_all(read_at: time) ]
    end
    if shared.positive?
      broadcast_notification_updates(current_account)
    elsif personal.positive?
      broadcast_notification_updates(current_account, user: current_user)
    end
  end
end
