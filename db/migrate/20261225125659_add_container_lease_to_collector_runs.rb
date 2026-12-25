# frozen_string_literal: true

class AddContainerLeaseToCollectorRuns < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_column :collector_runs, :container_lease_token, :string, comment: "Opaque owner token for a collector container"
    add_column :collector_runs, :container_lease_expires_at, :datetime, comment: "Bounded ownership lease expiry for a collector container"
    add_column :collector_runs, :container_lease_host, :string, comment: "Docker backend that owns the collector container"

    add_index :collector_runs, :container_lease_token, unique: true, where: "container_lease_token IS NOT NULL",
      algorithm: :concurrently
  end
end
