# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProjectPublicationToken do
  let(:project) { create(:project) }
  let(:creator) { project.created_by }

  # @spec PROJECT-PUBLICATION-001 PROJECT-PUBLICATION-002
  it "shows a scoped bearer once and persists only its digest and repository snapshot" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: %w[issues pull_requests])

    expect(token.plaintext_token).to start_with("paid_pub_")
    expect(token.token_digest).to eq(described_class.digest(token.plaintext_token))
    expect(token.repository_full_name).to eq(project.full_name)
    expect(described_class.resolve(token.plaintext_token)).to eq(token)
  end

  # @spec PROJECT-PUBLICATION-002
  it "does not silently retarget authority after the project repository changes" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    project.update!(owner: "new-owner", repo: "new-repo")

    expect(token.reload.repository_full_name).not_to eq(project.full_name)
    expect(token.allows?("issues")).to be(true)
    expect(token.allows?("pull_requests")).to be(false)
  end

  # @spec PROJECT-PUBLICATION-003
  it "rejects revoked and expired credentials and rotates without restoring the old secret" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    replacement = token.rotate!

    expect(described_class.resolve(token.plaintext_token)).to be_nil
    expect(described_class.resolve(replacement.plaintext_token)).to eq(replacement)

    replacement.update!(expires_at: 1.minute.ago)
    expect(described_class.resolve(replacement.plaintext_token)).to be_nil
  end

  # @spec PROJECT-PUBLICATION-001 PROJECT-PUBLICATION-002
  it "rejects missing scopes without raising and checks authorization safely" do
    token = described_class.build_for(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    token.scopes = nil

    expect { token.valid? }.not_to raise_error
    expect(token.errors[:scopes]).to be_present
    expect(token.allows?("issues")).to be(false)
  end

  # @spec POSTGRESQL-PERSISTENCE-001 PROJECT-PUBLICATION-002
  it "resolves a bearer before tenant context exists and restores tenant isolation" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    TenantContext.clear!

    expect(described_class.resolve(token.plaintext_token)).to eq(token)
    expect(ActiveRecord::Base.connection.select_value("SELECT current_setting('paid.bypass_tenant_rls')")).to eq("false")
  end

  # @spec PROJECT-PUBLICATION-001
  it "removes issued tokens when their project is deleted" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])

    expect { project.destroy! }.to change(described_class, :count).from(1).to(0)
    expect(described_class.exists?(token.id)).to be(false)
  end
end
