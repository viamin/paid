# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ci::StagePolicy do
  # @spec STAGED-CI-003
  it "refreshes final merge policy after an external settings change within a query cache" do
    project = create(:project, :inactive, review_settings: {})
    settings = { "ci_stages" => { "ready_checks" => [ "Ready CI" ] } }

    Project.cache do
      expect(described_class.for_merge(project)).not_to be_active
      Project.connection_pool.with_connection do |connection|
        connection.raw_connection.exec_params("UPDATE projects SET review_settings = $1::jsonb WHERE id = $2",
          [ settings.to_json, project.id ])
      end

      expect(described_class.for_merge(project)).to be_active
      expect(described_class.for_merge(project).ready?(checks: [], head_sha: "a" * 40)).to be(false)
    end
  end
end
