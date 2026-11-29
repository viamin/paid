# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyBuild do # @spec CONTAINER-RUNTIME-064
  it "retains a queued build's full concurrency and resource reservation" do
    record = create(:review_dependency_build)
    expect(described_class.active_count(user_id: record.user_id)).to eq(1)
    expect(described_class.requested_resources(container_host: record.container_host)).to eq(cpu_quota: 100_000, memory_bytes: 3.gigabytes, disk_bytes: 3.gigabytes)
    record.update!(status: "failed")
    expect(described_class.active_count).to eq(0)
  end

  it "includes a started build in normal provisioning-rate history" do
    record = create(:review_dependency_build, started_at: 1.minute.ago, status: "failed")
    window = Capacity::ProvisioningRateWindow.call(account: record.account, project: record.project, window_seconds: 600)
    expect(window).to include(global_count: 1, account_count: 1, project_count: 1)
  end

  it "reserves each admitted memory envelope when old and new budgets coexist" do
    older = create(:review_dependency_build, receipt: { "limits" => { "memory_bytes" => 2.gigabytes } })
    create(:review_dependency_build, project: older.project, user: older.user,
      receipt: { "limits" => { "memory_bytes" => 3.gigabytes } })

    expect(described_class.reserved_memory_for("local")).to eq(5.gigabytes)
    expect(described_class.requested_resources(user_id: older.user_id)).to eq(
      cpu_quota: 200_000, memory_bytes: 5.gigabytes, disk_bytes: 6.gigabytes)
  end

  it "retains the configured reserve when historical memory limits are unavailable" do
    create(:review_dependency_build, receipt: { "limits" => { "memory_bytes" => 0 } })
    expect(described_class.reserved_memory_for("local")).to eq(3.gigabytes)
  end

  it "deducts verified observed usage per running build without releasing another build's reserve" do
    running = create(:review_dependency_build, status: "running", container_id: "owned",
      receipt: { "ownership_token" => "token", "limits" => { "memory_bytes" => 2.gigabytes } })
    create(:review_dependency_build, project: running.project, user: running.user)
    sample = { build_id: running.id.to_s, ownership_token: "token", memory_bytes: 1.gigabyte }

    expect(described_class.reserved_memory_for("local", observed_builds: { "owned" => sample })).to eq(4.gigabytes)
    expect(described_class.reserved_memory_for([ "local", "local-alias" ], observed_builds: { "owned" => sample })).to eq(4.gigabytes)
    sample[:memory_bytes] = 4.gigabytes
    expect(described_class.reserved_memory_for("local", observed_builds: { "owned" => sample })).to eq(3.gigabytes)
    expect(described_class.requested_resources(container_host: "local")[:memory_bytes]).to eq(5.gigabytes)
  end

  it "retains full reserve for missing, stale, unowned, or invalid samples" do
    running = create(:review_dependency_build, status: "running", container_id: "owned",
      receipt: { "ownership_token" => "token" })
    sample = { build_id: running.id.to_s, ownership_token: "token", memory_bytes: 1.gigabyte }
    invalid_observations = [ {}, { "stale" => sample },
      { "owned" => sample.merge(build_id: "other") },
      { "owned" => sample.merge(ownership_token: "other") },
      { "owned" => sample.merge(memory_bytes: -1) },
      { "owned" => sample.merge(memory_bytes: "1") } ]

    invalid_observations.each do |observed_builds|
      expect(described_class.reserved_memory_for("local", observed_builds:)).to eq(3.gigabytes)
    end
    running.update!(receipt: {})
    expect(described_class.reserved_memory_for("local", observed_builds: { "owned" => sample })).to eq(3.gigabytes)
  end

  it "keeps queued and cleanup-unverified failed builds fully reserved despite matching samples" do
    record = create(:review_dependency_build, container_id: "owned", receipt: { "ownership_token" => "token" })
    observed_builds = { "owned" => { build_id: record.id.to_s, ownership_token: "token", memory_bytes: 1.gigabyte } }
    expect(described_class.reserved_memory_for("local", observed_builds:)).to eq(3.gigabytes)
    record.update!(status: "failed")
    expect(described_class.reserved_memory_for("local", observed_builds:)).to eq(3.gigabytes)
    expect(described_class.reserved_memory_for("remote", observed_builds:)).to eq(0)
  end

  it "enforces the tenant boundary on ordinary reads" do
    record = create(:review_dependency_build)
    other = create(:account)
    TenantContext.with(other) { expect(described_class.find_by(id: record.id)).to be_nil }
    TenantContext.with(record.account) { expect(described_class.find(record.id)).to eq(record) }
  end

  it "retains historical receipts when their actor is deleted" do
    record = create(:review_dependency_build, status: "failed")
    create(:user, :owner, account: record.account)
    record.user.destroy!
    expect(record.reload.user).to be_nil
  end

  it "does not delete an owned active preparation while it may execute" do
    record = create(:review_dependency_build, status: "running")
    expect(record.destroy).to be(false)
    expect(record.reload.status).to eq("running")
  end

  it "keeps capacity reserved until failed work has independent cleanup evidence" do
    record = create(:review_dependency_build, status: "failed", container_id: "owned", receipt: { "cleanup_verified" => false })
    expect(described_class.active_count).to eq(1)
    record.update!(receipt: { "cleanup_verified" => true })
    expect(described_class.active_count).to eq(0)
  end

  it "reserves a provisioning-rate permit while queued without claiming execution started" do
    record = create(:review_dependency_build, created_at: 1.day.ago, receipt: { "attempt_consumed" => false })
    now = Time.current
    window = Capacity::ProvisioningRateWindow.call(account: record.account, project: record.project, window_seconds: 600, now: now)
    expect(window).to include(global_count: 1, account_count: 1, project_count: 1, next_available_at: now + 600)
    expect(record.reload.started_at).to be_nil
    snapshot = Capacity::AdmissionSnapshot.capture(window_seconds: 600, now: now)
    expect(snapshot.provisioning_window(account: record.account, project: record.project)).to eq(window)
    record.update!(status: "deferred")
    expect(Capacity::ProvisioningRateWindow.call(account: record.account, project: record.project, window_seconds: 600)[:global_count]).to eq(0)
  end

  it "keeps the rate permit when execution begins during a capacity sample" do
    record = create(:review_dependency_build, receipt: { "attempt_consumed" => false })
    transitioned = false
    observer = lambda do |*event|
      sql = event.last[:sql]
      next unless !transitioned && sql.start_with?("SELECT") && sql.include?("review_dependency_builds")
      transitioned = true
      record.update!(status: "running", started_at: Time.current, receipt: record.receipt.merge("attempt_consumed" => true))
    end
    window = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      window = Capacity::ProvisioningRateWindow.call(account: record.account, project: record.project, window_seconds: 600)
    end
    expect(transitioned).to be(true)
    expect(window).to include(global_count: 1, account_count: 1, project_count: 1)
  end
end
