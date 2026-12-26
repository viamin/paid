# frozen_string_literal: true

require "rails_helper"

RSpec.describe Project do
  include_context "with stable project"

  # @spec POSTGRESQL-PERSISTENCE-045
  it "omits history from ordinary reads and locked reloads while retaining business attributes" do
    project_id = project.id
    queries = capture_query_payloads do
      loaded = described_class.find(project_id)
      expect(loaded.name).to eq(project.name)
      expect(loaded.account_id).to eq(project.account_id)
      expect(loaded.log_data).to be_nil
      loaded.with_lock { expect(loaded.name).to eq(project.name) }
    end

    selects = queries.map { |query| query.fetch(:sql) }.select { |sql| sql.start_with?("SELECT") && sql.include?('FROM "projects"') }
    expect(selects.any? { |sql| sql.include?("FOR UPDATE") }).to be(true)
    expect(selects.join).not_to include('"projects"."log_data"')
  end

  # @spec POSTGRESQL-PERSISTENCE-045
  it "loads complete history explicitly and continues recording business changes" do
    project.update!(name: "Audited project")
    loaded = described_class.with_log_data.find(project.id)

    expect(loaded.log_data.versions.last.changes.fetch("name")).to eq("Audited project")
    expect(loaded.at(version: 1).name).not_to eq("Audited project")
  end

  # @spec POSTGRESQL-PERSISTENCE-045
  it "reloads history on demand without discarding pending business changes" do
    loaded = described_class.find(project.id)
    loaded.name = "Unsaved change"
    loaded.reload_log_data

    expect(loaded.log_data.versions).not_to be_empty
    expect(loaded.name).to eq("Unsaved change")
    expect(loaded.name_changed?).to be(true)
  end

  # @spec POSTGRESQL-PERSISTENCE-045
  it "keeps explicit history reads scoped to the current tenant" do
    other_account = create(:account)
    project_id = project.id
    loaded = described_class.find(project_id)

    TenantContext.with(other_account) do
      expect(described_class.with_log_data.find_by(id: project_id)).to be_nil
      expect(loaded.reload_log_data).to be_nil
      expect { described_class.find(project_id) }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
