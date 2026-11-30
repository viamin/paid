# frozen_string_literal: true

# idx_knowledge_chunks_project_status_artifact_sequence covers both redundant indexes.
# @spec POSTGRESQL-PERSISTENCE-022
class RemoveRedundantIndexForPgHero5590 < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  COVERING_INDEX_NAME = "idx_knowledge_chunks_project_status_artifact_sequence"
  REDUNDANT_INDEXES = {
    "index_knowledge_chunks_on_project_id" => %w[project_id],
    "index_knowledge_chunks_on_project_id_and_status" => %w[project_id status]
  }.freeze

  def up
    unless covering_index_valid?
      raise ActiveRecord::MigrationError,
        "#{COVERING_INDEX_NAME} is missing or invalid; refusing to drop the covered indexes"
    end

    REDUNDANT_INDEXES.each do |name, columns|
      unless redundant_index_valid?(name, columns)
        raise ActiveRecord::MigrationError,
          "#{name} is missing or is not the expected non-unique, non-partial B-tree on " \
          "(#{columns.join(', ')}); refusing to drop it"
      end
    end

    REDUNDANT_INDEXES.each_key { |name| remove_index :knowledge_chunks, name: name, algorithm: :concurrently }
  end

  def down
    add_index :knowledge_chunks, [ :project_id ],
      name: "index_knowledge_chunks_on_project_id", algorithm: :concurrently
    add_index :knowledge_chunks, [ :project_id, :status ],
      name: "index_knowledge_chunks_on_project_id_and_status", algorithm: :concurrently
  end

  private

  # A same-named index only satisfies the covered-index contract (see
  # docs/intent/postgresql-persistence/postgresql-persistence-design.md:127-130)
  # when it is a valid, ready, non-partial B-tree on knowledge_chunks whose
  # leading key columns are (project_id, status) — schema drift could
  # otherwise leave a partial, non-B-tree, or differently-keyed index under
  # this name and still pass a name-only check.
  def covering_index_valid?
    select_value(<<~SQL.squish) == true
      SELECT
        indisvalid AND indisready AND indpred IS NULL AND amname = 'btree'
        AND leading_columns[1:2] = ARRAY['project_id', 'status']::name[]
      FROM (#{index_catalog_sql(COVERING_INDEX_NAME)}) covering
    SQL
  end

  # The design only authorizes removing *verified non-unique* redundant
  # indexes (docs/intent/postgresql-persistence/postgresql-persistence-design.md:127).
  # Checking the covering index alone is not enough: if a source index was
  # recreated under the same name as a unique index (or with different
  # columns), it would be dropped silently along with its constraint. Each
  # source index must independently prove it is still the exact non-unique,
  # non-partial B-tree we intend to remove.
  def redundant_index_valid?(name, columns)
    quoted_columns = columns.map { |column| connection.quote(column) }.join(", ")
    select_value(<<~SQL.squish) == true
      SELECT
        indisvalid AND indisready AND NOT indisunique AND indpred IS NULL
        AND amname = 'btree' AND leading_columns = ARRAY[#{quoted_columns}]::name[]
      FROM (#{index_catalog_sql(name)}) redundant
    SQL
  end

  def index_catalog_sql(name)
    <<~SQL
      SELECT
        i.indisvalid,
        i.indisready,
        i.indisunique,
        i.indpred,
        am.amname,
        ARRAY(
          SELECT a.attname
          FROM unnest((i.indkey::int2[])[0:i.indnkeyatts - 1]) WITH ORDINALITY AS k(attnum, ord)
          JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
          ORDER BY k.ord
        ) AS leading_columns
      FROM pg_index i
      JOIN pg_class ic ON ic.oid = i.indexrelid
      JOIN pg_am am ON am.oid = ic.relam
      WHERE i.indexrelid = to_regclass(#{connection.quote(name)})
        AND i.indrelid = 'knowledge_chunks'::regclass
    SQL
  end
end
