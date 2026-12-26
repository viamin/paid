# frozen_string_literal: true

require "delegate"

# Keep schema output independent of PostgreSQL's physical column order without
# changing the connection used by application queries or fx's schema extensions.
module SchemaColumnOrder
  class Connection < SimpleDelegator
    def columns(table_name)
      super.sort_by(&:name)
    end

    def extensions
      super - [ "pg_stat_statements" ]
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-009
  def initialize(connection, options = {})
    super(Connection.new(connection), options)
  end
end

ActiveRecord::SchemaDumper.prepend(SchemaColumnOrder)

# fx groups triggers by table OID. Tables with more than one trigger need a
# stable secondary key so a schema load/dump round trip does not depend on
# PostgreSQL catalog insertion order.
# @spec POSTGRESQL-PERSISTENCE-009
fx_triggers = Fx::Adapters::Postgres::Triggers
fx_trigger_query = fx_triggers::TRIGGERS_WITH_DEFINITIONS_QUERY.sub(
  "ORDER BY pc.oid;",
  "ORDER BY pc.oid, pt.tgname;"
).freeze
if fx_trigger_query == fx_triggers::TRIGGERS_WITH_DEFINITIONS_QUERY
  raise "fx trigger query changed; update the ORDER BY substitution in #{__FILE__}"
end
fx_triggers.send(:remove_const, :TRIGGERS_WITH_DEFINITIONS_QUERY)
fx_triggers.const_set(:TRIGGERS_WITH_DEFINITIONS_QUERY, fx_trigger_query)
