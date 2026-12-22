# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261203023030_add_platform_defect_routing_to_exception_incidents")

RSpec.describe AddPlatformDefectRoutingToExceptionIncidents, :aggregate_failures do
  let(:migration) { described_class.new }

  # @spec EXCEPTION-NOTIFY-006, EXCEPTION-NOTIFY-007
  it "backfills filing projects and reconciles authorized Paid transfers under RLS" do
    records = create_records

    migration.down
    reset_column_information
    disable_tenant_bypass
    migration.up
    reset_column_information

    expect_reconciled_records(records)
    expect(filing_project_foreign_key.options[:on_delete]).to eq(:nullify)
  ensure
    enable_tenant_bypass
    migration.up unless ActiveRecord::Base.connection.column_exists?(:exception_incidents, :filing_project_id)
    reset_column_information
  end

  private

  def create_records
    account = create(:account)
    source = create(:project, account:, owner: "viamin", repo: "aidp")
    destination = create(:project, account:, owner: "viamin", repo: "paid")
    ordinary = create(:exception_incident, account:, project: source)
    transferred = create(:exception_incident, account:, project: source,
      github_issue_url: "https://github.com/viamin/aidp/issues/656", github_issue_number: 656)
    { account:, source:, destination:, ordinary:, transferred: }
  end

  def expect_reconciled_records(records)
    expect(records[:ordinary].reload.filing_project).to eq(records[:source])
    expect(records[:transferred].reload).to have_attributes(
      filing_project: records[:destination],
      github_issue_url: "https://github.com/viamin/paid/issues/6003",
      github_issue_number: 6003,
      action_taken: "issue_filed"
    )
    expect(records[:account].reload.platform_defect_project).to eq(records[:destination])
  end

  def filing_project_foreign_key
    ActiveRecord::Base.connection.foreign_keys(:exception_incidents)
      .find { |foreign_key| foreign_key.options[:column] == "filing_project_id" }
  end

  def reset_column_information
    Account.reset_column_information
    ExceptionIncident.reset_column_information
  end

  def disable_tenant_bypass
    ActiveRecord::Base.connection.execute("SET paid.bypass_tenant_rls = 'false'")
    TenantContext.clear!
  end

  def enable_tenant_bypass
    ActiveRecord::Base.connection.execute("SET paid.bypass_tenant_rls = 'true'")
  end
end
