# frozen_string_literal: true

class QdrantCollectionCleanupJob < ApplicationJob
  ProjectStub = Struct.new(:id, :account_id)

queue_as :within_5_minutes
  retry_on QdrantClient::ConnectionError, wait: :polynomially_longer, attempts: 5

  def perform(project_id, account_id)
    # Build a minimal struct since the project record is already destroyed
    project_stub = ProjectStub.new(project_id, account_id)
    Knowledge::Qdrant::CollectionManager.drop_collection!(project_stub)
  end
end
