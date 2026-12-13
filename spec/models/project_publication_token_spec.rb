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

  # @spec PROJECT-PUBLICATION-002
  it "keeps issuance identity immutable after persistence" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    other_project = create(:project, account: project.account)
    issuance_identity = token.attributes.slice("project_id", "repository_full_name", "public_id", "token_digest")

    expect { token.update!(project: other_project) }
      .to raise_error(ActiveRecord::ReadonlyAttributeError, "project_id")
    expect { token.update!(repository_full_name: other_project.full_name) }
      .to raise_error(ActiveRecord::ReadonlyAttributeError, "repository_full_name")

    expect(token.reload).to have_attributes(issuance_identity)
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

  # @spec PROJECT-PUBLICATION-003
  it "rejects rotation to an expired credential before revoking the current secret" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    token.update!(expires_at: 1.minute.ago)

    expect { token.rotate! }.to raise_error(ArgumentError, "expires_at must be in the future")
    expect(token.reload).not_to be_revoked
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
    resolved = described_class.resolve(token.plaintext_token)

    expect(resolved).to eq(token)
    expect(resolved.association(:account)).to be_loaded
    expect(resolved.association(:project)).to be_loaded
    expect(ActiveRecord::Base.connection.select_value("SELECT current_setting('paid.bypass_tenant_rls')")).to eq("false")
  end

  # @spec PROJECT-PUBLICATION-001
  it "removes issued tokens when their project is deleted" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])

    expect { project.destroy! }.to change(described_class, :count).from(1).to(0)
    expect(described_class.exists?(token.id)).to be(false)
  end

  # @spec PROJECT-PUBLICATION-001
  it "preserves issued token history when its creator is deleted" do
    issuer = create(:user, account: project.account)
    token = described_class.create_for!(project:, created_by: issuer, name: "Harness", scopes: [ "issues" ])

    issuer.destroy!

    expect(token.reload.created_by).to be_nil
  end

  # @spec PROJECT-PUBLICATION-001
  it "requires creator attribution when issuing a token" do
    token = described_class.build_for(project:, created_by: nil, name: "Harness", scopes: [ "issues" ])

    expect(token).not_to be_valid
    expect(token.errors[:created_by]).to include("can't be blank")
  end

  # @spec POSTGRESQL-PERSISTENCE-006 PROJECT-PUBLICATION-002
  describe "tenant row-level scoping", :tenant_isolation do
    around do |example|
      skip "requires CREATE ROLE privilege for RLS policy checks" unless can_manage_roles?

      setup_restricted_role
      example.run
    ensure
      ActiveRecord::Base.connection.execute("RESET ROLE")
      cleanup_restricted_role
    end

    it "exposes only the current account's tokens and rejects a cross-tenant project binding" do
      fixture = create_cross_tenant_fixture

      as_restricted_role do
        TenantContext.with(fixture.fetch(:account)) do
          expect(described_class.all).to contain_exactly(fixture.fetch(:token))
          expect {
            described_class.transaction(requires_new: true) do
              insert_cross_tenant_token(fixture.fetch(:account), fixture.fetch(:foreign_project), fixture.fetch(:creator))
            end
          }
            .to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
        end
      end
    end

    private

    def create_cross_tenant_fixture
      TenantContext.with_system_access do
        account = create(:account)
        project = create(:project, account:)
        foreign_project = create(:project, account: create(:account))
        token = described_class.create_for!(project:, created_by: project.created_by, name: "Account A", scopes: [ "issues" ])
        described_class.create_for!(project: foreign_project, created_by: foreign_project.created_by, name: "Account B", scopes: [ "issues" ])
        { account:, creator: project.created_by, foreign_project:, token: }
      end
    end

    def setup_restricted_role
      cleanup_restricted_role
      connection = ActiveRecord::Base.connection
      connection.execute("CREATE ROLE paid_publication_token_spec NOLOGIN")
      connection.execute("GRANT USAGE ON SCHEMA public TO paid_publication_token_spec")
      connection.execute("GRANT SELECT ON ALL TABLES IN SCHEMA public TO paid_publication_token_spec")
      connection.execute("GRANT INSERT ON project_publication_tokens TO paid_publication_token_spec")
      connection.execute("GRANT USAGE ON SEQUENCE project_publication_tokens_id_seq TO paid_publication_token_spec")
      connection.execute("GRANT paid_publication_token_spec TO current_user")
    end

    def as_restricted_role
      ActiveRecord::Base.connection.execute("SET ROLE paid_publication_token_spec")
      yield
    ensure
      ActiveRecord::Base.connection.execute("RESET ROLE")
    end

    def insert_cross_tenant_token(account, foreign_project, creator)
      described_class.insert_all!([ {
        account_id: account.id,
        project_id: foreign_project.id,
        created_by_id: creator.id,
        public_id: SecureRandom.uuid,
        token_digest: described_class.digest(SecureRandom.hex),
        repository_full_name: foreign_project.full_name,
        name: "Invalid binding",
        scopes: [ "issues" ],
        created_at: Time.current,
        updated_at: Time.current
      } ])
    end

    def cleanup_restricted_role
      role = "paid_publication_token_spec"
      return unless ActiveRecord::Base.connection.select_value("SELECT 1 FROM pg_roles WHERE rolname = '#{role}'")

      connection = ActiveRecord::Base.connection
      connection.execute("GRANT #{role} TO current_user")
      connection.execute("DROP OWNED BY #{role}")
      connection.execute("DROP ROLE IF EXISTS #{role}")
    end

    def can_manage_roles?
      ActiveModel::Type::Boolean.new.cast(
        ActiveRecord::Base.connection.select_value("SELECT rolcreaterole FROM pg_roles WHERE rolname = current_user")
      )
    end
  end
end
