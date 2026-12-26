# frozen_string_literal: true

class CreateCollectorContainerLeases < ActiveRecord::Migration[8.1]
  def change
    create_table :collector_container_leases do |t|
      t.references :collector_run, null: false, foreign_key: true, comment: "Collector lifecycle record that owned the container"
      t.string :token, null: false, comment: "Opaque owner token copied to the collector container label"
      t.string :host, null: false, comment: "Docker backend that owned the collector container"
      t.datetime :expires_at, null: false, comment: "Lease expiry after which the labeled container may be recovered"

      t.timestamps
    end

    add_index :collector_container_leases, :token, unique: true
  end
end
