# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212093659_create_project_publication_tokens")

RSpec.describe CreateProjectPublicationTokens, :aggregate_failures do
  let(:connection) { ActiveRecord::Base.connection }

  # @spec POSTGRESQL-PERSISTENCE-001 PROJECT-PUBLICATION-001
  it "protects publication tokens with tenant RLS and cascading ownership references" do
    expect(tenant_policy.fetch("qual")).to include("account_id = paid_current_account_id()")
    expect(tenant_policy.fetch("with_check")).to include("account_id = paid_current_account_id()")
    expect(tenant_policy.fetch("qual")).to include("projects.id = project_publication_tokens.project_id")
    expect(tenant_policy.fetch("with_check")).to include("projects.id = project_publication_tokens.project_id")
    expect(tenant_policy.fetch("qual")).to include("users.id = project_publication_tokens.created_by_id")
    expect(tenant_policy.fetch("with_check")).to include("users.id = project_publication_tokens.created_by_id")
    expect(row_security).to include("relrowsecurity" => true, "relforcerowsecurity" => true)
    expect(delete_actions).to include(
      "account_id" => :cascade,
      "project_id" => :cascade,
      "created_by_id" => :cascade
    )
  end

  private

  def tenant_policy
    connection.select_one(<<~SQL.squish)
      SELECT qual, with_check
      FROM pg_policies
      WHERE schemaname = 'public'
        AND tablename = 'project_publication_tokens'
        AND policyname = 'tenant_isolation'
    SQL
  end

  def row_security
    connection.select_one(<<~SQL.squish)
      SELECT relrowsecurity, relforcerowsecurity
      FROM pg_class
      WHERE oid = 'public.project_publication_tokens'::regclass
    SQL
  end

  def delete_actions
    connection.foreign_keys(:project_publication_tokens).to_h do |foreign_key|
      [ foreign_key.options.fetch(:column).to_s, foreign_key.on_delete ]
    end
  end
end
