# frozen_string_literal: true

require "rails_helper"

RSpec.describe CapybaraTenantContext, :tenant_isolation do
  # @spec POSTGRESQL-PERSISTENCE-012
  it "restores the fixture baseline after a scoped controller clears its session" do
    account = TenantContext.with_system_access { create(:account) }
    TenantContext.clear!
    app = lambda do |_environment|
      TenantContext.apply!(account)
      expect(ActiveRecord::Base.connection.select_value("SELECT paid_current_account_id()")).to eq(account.id)
      expect(TenantContext.bypass_enabled?).to be(false)
      TenantContext.clear!
      [ 200, {}, [] ]
    end

    expect(described_class.new(app).call({})).to eq([ 200, {}, [] ])
    expect(TenantContext.bypass_enabled?).to be(true)
  end

  # @spec POSTGRESQL-PERSISTENCE-012
  it "restores the fixture baseline when a controller raises" do
    TenantContext.clear!
    app = ->(_environment) { TenantContext.clear!; raise "request failed" }

    expect { described_class.new(app).call({}) }.to raise_error("request failed")
    expect(TenantContext.bypass_enabled?).to be(true)
  end

  # A persistent browser-server thread that keeps this lease would keep using
  # the connection after fixture teardown unpins it, so a later example's
  # requests would miss that example's uncommitted fixture rows.
  # @spec POSTGRESQL-PERSISTENCE-012
  it "returns the serving thread's connection after the request" do
    app = ->(_environment) { [ 200, {}, [] ] }

    lease_retained = Thread.new do
      described_class.new(app).call({})
      ActiveRecord::Base.connection_pool.active_connection?
    end.value

    expect(lease_retained).to be_falsey
  end
end
