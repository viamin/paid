# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261225230000_create_time_limit_recovery_grants")

RSpec.describe CreateTimeLimitRecoveryGrants, :aggregate_failures do
  let(:connection) { ActiveRecord::Base.connection }

  # @spec TIME-LIMIT-RECOVERY-001 TIME-LIMIT-RECOVERY-005 POSTGRESQL-PERSISTENCE-001 POSTGRESQL-PERSISTENCE-055
  it "protects time-limit recovery grants with tenant RLS" do
    expect(tenant_policy.fetch("qual")).to include("paid_tenant_bypass()", "account_id = paid_current_account_id()")
    expect(tenant_policy.fetch("with_check")).to include("paid_tenant_bypass()", "account_id = paid_current_account_id()")
    expect(row_security).to eq("relrowsecurity" => true, "relforcerowsecurity" => true)
  end

  private

  def tenant_policy
    connection.select_one(<<~SQL.squish)
      SELECT qual, with_check
      FROM pg_policies
      WHERE schemaname = 'public'
        AND tablename = 'time_limit_recovery_grants'
        AND policyname = 'tenant_isolation'
    SQL
  end

  def row_security
    connection.select_one(<<~SQL.squish)
      SELECT relrowsecurity, relforcerowsecurity
      FROM pg_class
      WHERE oid = 'public.time_limit_recovery_grants'::regclass
    SQL
  end
end
