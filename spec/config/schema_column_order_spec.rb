# frozen_string_literal: true

require "rails_helper"

RSpec.describe SchemaColumnOrder do
  # @spec POSTGRESQL-PERSISTENCE-009
  it "omits the development-only query statistics extension from schema dumps" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter,
      extensions: %w[hstore pg_stat_statements pg_trgm])

    expect(described_class::Connection.new(connection).extensions).to eq(%w[hstore pg_trgm])
  end

  # @spec POSTGRESQL-PERSISTENCE-009
  it "dumps columns alphabetically with their definitions and indexes intact" do
    connection = ActiveRecord::Base.connection
    connection.create_table :schema_order_probe do |table|
      table.string :zebra, default: "striped", null: false, comment: "Last alphabetically"
      table.integer :alpha
      table.index :zebra
    end

    dump = -> do
      stream = StringIO.new
      connection.create_schema_dumper({}).send(:table, "schema_order_probe", stream)
      stream.string
    end
    schema = dump.call

    expect(schema.index('t.integer "alpha"')).to be < schema.index('t.string "zebra"')
    expect(schema).to include('default: "striped", null: false, comment: "Last alphabetically"')
    expect(schema).to include('t.index ["zebra"]')
    expect(dump.call).to eq(schema)
  ensure
    connection&.drop_table(:schema_order_probe, if_exists: true)
  end

  # @spec POSTGRESQL-PERSISTENCE-009
  it "preserves fx functions and triggers in repeatable full dumps" do
    dump = -> do
      stream = StringIO.new
      ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, stream)
      stream.string
    end
    schema = dump.call

    expect(schema).to include('create_function :paid_current_account_id, sql_definition:')
    expect(schema).to include('create_trigger :logidze_on_projects, sql_definition:')
    expect(dump.call).to eq(schema)
  end

  # @spec POSTGRESQL-PERSISTENCE-009
  it "orders fx triggers by table and trigger name without changing their definitions" do
    connection = ActiveRecord::Base.connection
    create_schema_trigger_order_probe(connection)
    triggers = schema_trigger_order_probe_triggers(connection)

    expect(triggers.map(&:name)).to contain_exactly(
      "schema_trigger_order_alpha",
      "schema_trigger_order_alpha_table",
      "schema_trigger_order_zeta",
      "schema_trigger_order_zeta_table"
    )
    expect(triggers.map(&:definition)).to all(include("schema_trigger_order_"))
    schema = dump_schema
    expect_schema_trigger_order(schema)
    expect(dump_schema).to eq(schema)
  ensure
    connection&.execute "DROP FUNCTION IF EXISTS schema_trigger_order_probe_function() CASCADE"
    connection&.drop_table(:schema_trigger_order_probe, if_exists: true)
    connection&.drop_table(:schema_trigger_order_zeta_table, if_exists: true)
    connection&.drop_table(:schema_trigger_order_alpha_table, if_exists: true)
  end

  # @spec POSTGRESQL-PERSISTENCE-009
  it "keeps changed fx trigger definitions visible in schema dumps" do
    connection = ActiveRecord::Base.connection
    create_schema_trigger_order_probe(connection)
    schema = dump_schema
    connection.execute "DROP TRIGGER schema_trigger_order_alpha ON schema_trigger_order_probe"
    connection.execute <<~SQL
      CREATE TRIGGER schema_trigger_order_alpha
      AFTER UPDATE ON schema_trigger_order_probe
      FOR EACH ROW EXECUTE FUNCTION schema_trigger_order_probe_function();
    SQL

    expect(dump_schema).not_to eq(schema)
  ensure
    connection&.execute "DROP FUNCTION IF EXISTS schema_trigger_order_probe_function() CASCADE"
    connection&.drop_table(:schema_trigger_order_probe, if_exists: true)
    connection&.drop_table(:schema_trigger_order_zeta_table, if_exists: true)
    connection&.drop_table(:schema_trigger_order_alpha_table, if_exists: true)
  end

  # @spec POSTGRESQL-PERSISTENCE-012
  it "preserves row-level security flags and policies in repeatable full dumps" do
    connection = ActiveRecord::Base.connection
    create_schema_rls_probe(connection)
    schema = dump_schema

    expect(schema).to include("ALTER TABLE \"public\".\"schema_rls_probe_enabled\" ENABLE ROW LEVEL SECURITY;")
    expect(schema).to include("ALTER TABLE \"public\".\"schema_rls_probe_enabled\" FORCE ROW LEVEL SECURITY;")
    expect(schema).to include("CREATE POLICY \"tenant_isolation\" ON \"public\".\"schema_rls_probe_enabled\"")
    expect(schema).to include("CREATE POLICY \"staged_policy\" ON \"public\".\"schema_rls_probe_staged\"")
    expect(schema).not_to include("schema_rls_probe_staged\" ENABLE ROW LEVEL SECURITY;")
    expect(schema).to include("ALTER TABLE \"public\".\"schema_rls_probe_default_deny\" ENABLE ROW LEVEL SECURITY;")
    expect(schema).not_to include("schema_rls_probe_default_deny\" FORCE ROW LEVEL SECURITY;")
    expect(schema).to include("USING ((account_id = paid_current_account_id()))")
    expect(schema.index("create_function :paid_current_account_id")).to be < schema.index("schema_rls_probe_enabled\" ENABLE")
    expect(dump_schema).to eq(schema)
  ensure
    %i[schema_rls_probe_enabled schema_rls_probe_staged schema_rls_probe_default_deny].each do |table|
      connection&.drop_table(table, if_exists: true)
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-012
  it "includes every later tenant policy group required by a fresh schema load" do
    schema = dump_schema

    %w[
      chat_sessions
      execution_usages
      personal_access_tokens
      layered_verification_obligations
      layered_verification_review_packages
      maintenance_reports
      maintenance_findings
      maintenance_finding_occurrences
    ].each do |table|
      expect(schema).to include("ALTER TABLE \"public\".\"#{table}\" ENABLE ROW LEVEL SECURITY;")
      expect(schema).to include("CREATE POLICY \"tenant_isolation\" ON \"public\".\"#{table}\"")
    end
  end

  def create_schema_rls_probe(connection)
    create_schema_rls_probe_table(connection, :schema_rls_probe_enabled)
    connection.execute "ALTER TABLE schema_rls_probe_enabled ENABLE ROW LEVEL SECURITY"
    connection.execute "ALTER TABLE schema_rls_probe_enabled FORCE ROW LEVEL SECURITY"
    connection.execute <<~SQL
      CREATE POLICY tenant_isolation ON schema_rls_probe_enabled
        AS PERMISSIVE FOR ALL
        USING (account_id = paid_current_account_id())
        WITH CHECK (account_id = paid_current_account_id())
    SQL
    create_schema_rls_probe_table(connection, :schema_rls_probe_staged)
    connection.execute "CREATE POLICY staged_policy ON schema_rls_probe_staged USING (account_id = paid_current_account_id())"
    create_schema_rls_probe_table(connection, :schema_rls_probe_default_deny)
    connection.execute "ALTER TABLE schema_rls_probe_default_deny ENABLE ROW LEVEL SECURITY"
  end

  def create_schema_rls_probe_table(connection, table)
    connection.create_table(table) { |definition| definition.bigint :account_id, null: false }
  end

  def create_schema_trigger_order_probe(connection)
    connection.create_table(:schema_trigger_order_probe) { |table| table.integer :value }
    connection.create_table(:schema_trigger_order_zeta_table) { |table| table.integer :value }
    connection.create_table(:schema_trigger_order_alpha_table) { |table| table.integer :value }
    connection.execute <<~SQL
      CREATE FUNCTION schema_trigger_order_probe_function() RETURNS trigger
      LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END; $$;
    SQL
    # Create zeta first: the unfixed fx query orders same-table triggers by
    # table OID only, so catalog order decides their relative position and the
    # reversed creation order is what makes the ordering assertion fail
    # without the ORDER BY fix.
    %w[zeta alpha].each do |name|
      connection.execute <<~SQL
        CREATE TRIGGER schema_trigger_order_#{name}
        BEFORE INSERT ON schema_trigger_order_probe
        FOR EACH ROW EXECUTE FUNCTION schema_trigger_order_probe_function();
      SQL
    end
    %w[zeta alpha].each do |name|
      connection.execute <<~SQL
        CREATE TRIGGER schema_trigger_order_#{name}_table
        BEFORE INSERT ON schema_trigger_order_#{name}_table
        FOR EACH ROW EXECUTE FUNCTION schema_trigger_order_probe_function();
      SQL
    end
  end

  def schema_trigger_order_probe_triggers(connection)
    Fx::Adapters::Postgres::Triggers.all(connection).select do |trigger|
      trigger.name.start_with?("schema_trigger_order_")
    end
  end

  def expect_schema_trigger_order(schema)
    expect(schema.index("create_trigger :schema_trigger_order_alpha")).to be <
      schema.index("create_trigger :schema_trigger_order_zeta")
    expect(schema.index("create_trigger :schema_trigger_order_alpha_table")).to be <
      schema.index("create_trigger :schema_trigger_order_zeta_table")
  end

  def dump_schema
    stream = StringIO.new
    ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, stream)
    stream.string
  end
end
