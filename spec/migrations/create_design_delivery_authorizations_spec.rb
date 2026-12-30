# frozen_string_literal: true

require "rails_helper"
require "ostruct"
require Rails.root.join("db/migrate/20261229002043_create_design_delivery_authorizations")

RSpec.describe CreateDesignDeliveryAuthorizations do
  include_context "with design delivery"

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:table) { "design_delivery_authorizations" }
  let(:schema) { "design_delivery_migration_spec" }

  around do |example|
    previous_path = connection.schema_search_path
    connection.transaction(requires_new: true) do
      connection.execute("CREATE SCHEMA #{schema}")
      connection.schema_search_path = "#{schema}, public"
      migration.migrate(:up)
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    connection.schema_search_path = previous_path
    connection.schema_cache.clear!
  end

  # @spec AUTO-MERGE-022 POSTGRESQL-PERSISTENCE-009 POSTGRESQL-PERSISTENCE-012
  it "replays the migration with the same columns, indexes, foreign keys and RLS as the canonical schema" do
    expect(catalog(schema)).to eq(catalog("public"))
    # Rails index removal otherwise sees both copies of the table.
    connection.schema_search_path = schema
    migration.migrate(:down)
    expect(connection.data_source_exists?("#{schema}.#{table}")).to be(false)
    connection.schema_search_path = "#{schema}, public"
    migration.migrate(:up)
    expect(catalog(schema)).to eq(catalog("public"))
  end

  # @spec AUTO-MERGE-022
  it "permits a replacement after revocation but rejects competing active issue and PR grants" do
    original = authorization
    attributes = original.attributes.except("id")
    expect_constraint(ActiveRecord::RecordNotUnique) do
      DesignDeliveryAuthorization.insert_all!([ attributes.merge("pull_request_id" => create(:issue, :pull_request, project:).id) ])
    end
    expect_constraint(ActiveRecord::RecordNotUnique) do
      DesignDeliveryAuthorization.insert_all!([ attributes.merge("issue_id" => create(:issue, project:).id) ])
    end
    original.update!(revoked_at: Time.current)
    expect { DesignDeliveryAuthorization.insert_all!([ attributes ]) }.to change(DesignDeliveryAuthorization, :count).by(1)
  end

  # @spec AUTO-MERGE-022 POSTGRESQL-PERSISTENCE-001 POSTGRESQL-PERSISTENCE-006
  it "isolates tenant reads and rejects cross-account and cross-project references without model validation" do
    original = authorization
    other_owner = create(:user, :owner)
    other_project = create(:project, account: other_owner.account)
    other_issue = create(:issue, project: other_project)
    sibling_issue = create(:issue, project: create(:project, account: owner.account))

    restrict_database_role
    TenantContext.with(other_owner.account) { expect(DesignDeliveryAuthorization.all).to be_empty }
    TenantContext.with(owner.account) do
      expect(DesignDeliveryAuthorization.all).to contain_exactly(original)
      { account_id: other_owner.account_id, project_id: other_project.id,
        issue_id: other_issue.id, pull_request_id: sibling_issue.id, authorized_by_id: other_owner.id }.each do |column, value|
        expect_constraint(ActiveRecord::StatementInvalid, /row-level security/) do
          connection.execute("UPDATE #{schema}.#{table} SET #{column} = #{Integer(value)} WHERE id = #{original.id}")
        end
      end
    end
  ensure
    connection.execute("RESET ROLE")
  end

  private

  def restrict_database_role
    connection.execute("CREATE ROLE design_delivery_rls_spec NOLOGIN NOSUPERUSER NOBYPASSRLS")
    connection.execute("GRANT USAGE ON SCHEMA public, #{schema} TO design_delivery_rls_spec")
    connection.execute("GRANT SELECT ON ALL TABLES IN SCHEMA public TO design_delivery_rls_spec")
    connection.execute("GRANT SELECT, UPDATE ON #{schema}.#{table} TO design_delivery_rls_spec")
    connection.execute("GRANT design_delivery_rls_spec TO CURRENT_USER")
    connection.execute("SET LOCAL ROLE design_delivery_rls_spec")
  end

  def expect_constraint(error, message = nil, &block)
    expect do
      connection.transaction(requires_new: true, &block)
    end.to raise_error(error, message)
  end

  def catalog(namespace)
    name = "#{namespace}.#{table}"
    {
      columns: connection.columns(name).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort,
      indexes: connection.indexes(name).map { |index| [ index.name, index.columns, index.unique, index.where ] }.sort,
      foreign_keys: connection.foreign_keys(name).map { |key| [ key.column, key.to_table, key.on_delete ] }.sort,
      security: connection.select_one("SELECT relrowsecurity, relforcerowsecurity FROM pg_class WHERE oid = '#{name}'::regclass"),
      policies: connection.select_all("SELECT policyname, qual, with_check FROM pg_policies WHERE schemaname = '#{namespace}' AND tablename = '#{table}'").to_a
    }
  end
end
