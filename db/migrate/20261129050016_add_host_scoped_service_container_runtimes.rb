# frozen_string_literal: true

class AddHostScopedServiceContainerRuntimes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_column :service_containers, :source_service_container_id, :bigint
    add_column :service_containers, :runtime_host, :string, limit: 64
    add_index :service_containers, [ :account_id, :id ], unique: true,
      name: "idx_service_containers_account_identity", algorithm: :concurrently
    add_index :service_containers, [ :source_service_container_id, :runtime_host ], unique: true,
      name: "idx_service_containers_source_runtime_host", algorithm: :concurrently
    add_foreign_key :service_containers, :service_containers,
      column: [ :account_id, :source_service_container_id ], primary_key: [ :account_id, :id ],
      name: "fk_service_containers_runtime_source", validate: false
    validate_foreign_key :service_containers, name: "fk_service_containers_runtime_source"
    add_check_constraint :service_containers,
      "(source_service_container_id IS NULL AND runtime_host IS NULL) OR " \
        "(source_service_container_id IS NOT NULL AND runtime_host IS NOT NULL AND " \
        "runtime_host <> '' AND source_service_container_id <> id)",
      name: "service_containers_runtime_identity", validate: false
    validate_check_constraint :service_containers, name: "service_containers_runtime_identity"
  end
end
