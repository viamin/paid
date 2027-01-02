# frozen_string_literal: true

require "rails_helper"

# @spec OPERATOR-INBOX-010
RSpec.describe "Navigation" do
  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account: account) }

  before { sign_in user }

  # @spec NOTIFICATION-SEVERITY-020
  it "hides both badges across requests while preserving access and unread state" do
    alert = create(:notification, :error, account:, blocking: true)
    patch user_settings_path, params: { user_setting: { show_navigation_badges: "0" } }
    expect(response).to redirect_to(edit_user_settings_path)
    follow_redirect!

    page = Nokogiri::HTML(response.body)
    expect(page.at_css("input[type=checkbox][name='user_setting[show_navigation_badges]']")).to be_present
    expect(page.at_css("turbo-frame#inbox_nav_badge_desktop")).to be_nil
    expect(page.at_css("#notification_bell a[data-badge]")).to be_nil
    expect(page.at_css("a[href='#{inbox_path}']")).to be_present
    expect(page.at_css("#notification_bell button")).to be_present
    expect(alert.reload.read_at).to be_nil

    patch user_settings_path, params: { user_setting: { show_navigation_badges: "1" } }
    follow_redirect!
    page = Nokogiri::HTML(response.body)
    expect(page.at_css("turbo-frame#inbox_nav_badge_desktop")).to be_present
    expect(page.at_css("#notification_bell a[data-badge]")).to be_present
  end

  # @spec NOTIFICATION-SEVERITY-020
  it "keeps hidden counts out of independently refreshed frames" do
    user.settings.update!(show_navigation_badges: false)
    create(:notification, :error, account:, blocking: true)
    get notifications_path(bell: true), headers: { "Turbo-Frame" => "notification_bell" }
    expect(Nokogiri::HTML(response.body).at_css("#notification_bell a[data-badge]")).to be_nil
    expect(Inbox::Count).not_to receive(:call)
    get inbox_count_path
    expect(Nokogiri::HTML(response.body).at_css("a[data-badge]")).to be_nil
  end

  # @spec CONTAINER-RUNTIME-057
  it "lets an authorized account member reach Docker Hosts from Operations on desktop and mobile" do
    get dashboard_path

    document = Nokogiri::HTML(response.body)
    desktop_link = document.at_css("#operations-menu").at_css(%(a[href="#{docker_hosts_path}"]))
    mobile_link = document.at_css("#mobile-menu").at_css(%(a[href="#{docker_hosts_path}"]))

    expect(desktop_link.text.strip).to eq("Docker Hosts")
    expect(mobile_link.text.strip).to eq("Docker Hosts")
    expect(mobile_link["data-action"]).to eq("mobile-menu#close")
    expect(document.at_css("#operations-menu").at_css(%(a[href="#{runners_path}"]))).to be_present
    expect(document.at_css("#mobile-menu").at_css(%(a[href="#{runners_path}"]))).to be_present

    get docker_hosts_path

    expect(response).to have_http_status(:ok)
  end

  it "places Inbox as a top-level desktop nav item right after Dashboard and before Projects" do
    get dashboard_path

    expect(response).to have_http_status(:ok)
    document = Nokogiri::HTML(response.body)
    desktop_nav = document.at_css("div.hidden.lg\\:flex.lg\\:items-center")
    top_level_links = desktop_nav.css("a").map { |link| link.text.strip }

    dashboard_index = top_level_links.index("Dashboard")
    inbox_index = top_level_links.index("Inbox")
    projects_index = top_level_links.index("Projects")

    expect(inbox_index).to eq(dashboard_index + 1)
    expect(projects_index).to eq(inbox_index + 1)
  end

  it "places Inbox in the mobile menu right after Dashboard and before Projects" do
    get dashboard_path

    document = Nokogiri::HTML(response.body)
    mobile_menu = document.at_css("#mobile-menu")
    top_level_links = mobile_menu.css("a").map { |link| link.text.strip }

    dashboard_index = top_level_links.index("Dashboard")
    inbox_index = top_level_links.index("Inbox")
    projects_index = top_level_links.index("Projects")

    expect(inbox_index).to eq(dashboard_index + 1)
    expect(projects_index).to eq(inbox_index + 1)
  end

  it "removes Inbox from the Insights dropdown on desktop and mobile" do
    get dashboard_path

    document = Nokogiri::HTML(response.body)
    insights_menu = document.at_css("#insights-menu")
    mobile_menu = document.at_css("#mobile-menu")

    expect(insights_menu.css("a").map { |link| link.text.strip }).not_to include("Inbox")
    expect(insights_menu.at_css(%(a[href="#{inbox_path}"]))).to be_nil
    expect(mobile_menu.css(%(a[href="#{inbox_path}"])).size).to eq(1)
  end

  it "renders the Inbox nav badge as a lazy Turbo Frame pointing at the count endpoint, not an inline count" do
    get dashboard_path

    document = Nokogiri::HTML(response.body)
    desktop_frame = document.at_css("turbo-frame#inbox_nav_badge_desktop")
    mobile_frame = document.at_css("turbo-frame#inbox_nav_badge_mobile")

    expect(desktop_frame["loading"]).to eq("lazy")
    expect(desktop_frame["src"]).to eq(inbox_count_path)
    expect(mobile_frame["loading"]).to eq("lazy")
    expect(mobile_frame["src"]).to eq(inbox_count_path)
  end
end
