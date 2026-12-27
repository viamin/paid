# frozen_string_literal: true

require "delegate"

# Keep schema output independent of PostgreSQL's physical column order without
# changing the connection used by application queries or fx's schema extensions.
module SchemaColumnOrder
  FX_TRIGGER_ORDER = [ "ORDER BY pc.oid;", "ORDER BY pc.relname, pt.tgname;" ].freeze
  FX_TRIGGER_ORDER_MUTEX = Mutex.new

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

  # @spec POSTGRESQL-PERSISTENCE-009
  def dump(stream)
    # fx does not expose this query as a supported extension point; validate its
    # shape only when a schema dump uses it so routine application boots remain available.
    SchemaColumnOrder.order_fx_triggers!
    super
  end

  def self.order_fx_triggers!
    FX_TRIGGER_ORDER_MUTEX.synchronize do
      triggers = Fx::Adapters::Postgres::Triggers
      query = triggers::TRIGGERS_WITH_DEFINITIONS_QUERY
      return if query.include?(FX_TRIGGER_ORDER.last)

      ordered_query = query.sub(*FX_TRIGGER_ORDER).freeze
      raise "fx trigger query changed; update the ORDER BY substitution in #{__FILE__}" if ordered_query == query

      triggers.send(:remove_const, :TRIGGERS_WITH_DEFINITIONS_QUERY)
      triggers.const_set(:TRIGGERS_WITH_DEFINITIONS_QUERY, ordered_query)
    end
  end
end

ActiveRecord::SchemaDumper.prepend(SchemaColumnOrder)
