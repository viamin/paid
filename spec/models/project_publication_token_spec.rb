# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProjectPublicationToken do
  let(:project) { create(:project) }
  let(:creator) { project.created_by }

  # @spec PROJECT-PUBLICATION-001 PROJECT-PUBLICATION-002
  it "shows a scoped bearer once and persists only its digest and publication-target snapshot" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: %w[issues pull_requests])

    expect(token.plaintext_token).to start_with("paid_pub_")
    expect(token.token_digest).to eq(described_class.digest(token.plaintext_token))
    expect(token.repository_full_name).to eq(project.pr_target_repository)
    expect(described_class.resolve(token.plaintext_token)).to eq(token)
  end

  # @spec PROJECT-PUBLICATION-001
  it "keeps the bearer secret out of persisted state and #inspect" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: %w[issues pull_requests])

    expect(described_class.column_names).not_to include("plaintext_token", "token")
    expect(described_class.find(token.id).plaintext_token).to be_nil
    expect(token.inspect).not_to include(token.plaintext_token)
  end

  # @spec PROJECT-PUBLICATION-002
  it "binds the snapshot to the project's publication target at issuance" do
    token = described_class.build_for(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    token.repository_full_name = "attacker/repo"

    expect(token).not_to be_valid
    expect(token.errors[:repository_full_name]).to be_present
  end

  # @spec PROJECT-PUBLICATION-005
  it "refuses issuance while the project's PRs target the upstream repository" do
    upstream_project = create(:project, :upstream_pr_target, account: project.account)

    token = described_class.build_for(project: upstream_project, created_by: upstream_project.created_by, name: "Harness", scopes: [ "issues" ])

    expect(token).not_to be_valid
    expect(token.errors[:project]).to be_present
    expect { described_class.create_for!(project: upstream_project, created_by: upstream_project.created_by, name: "Harness", scopes: [ "issues" ]) }
      .to raise_error(ActiveRecord::RecordInvalid)
    expect(described_class.count).to eq(0)
  end

  # @spec PROJECT-PUBLICATION-006
  it "refuses creation of a credential that is already expired" do
    token = described_class.build_for(project:, created_by: creator, name: "Harness", scopes: [ "issues" ], expires_at: 1.day.ago)

    expect(token).not_to be_valid
    expect(token.errors[:expires_at]).to include("must be in the future")
    expect { described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ], expires_at: 1.day.ago) }
      .to raise_error(ActiveRecord::RecordInvalid)
    expect(described_class.count).to eq(0)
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

  # @spec PROJECT-PUBLICATION-003 PROJECT-PUBLICATION-007
  it "rejects revoked and expired credentials and rotates without restoring the old secret" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    operator = create(:user, account: project.account)
    replacement = token.rotate!(created_by: operator)

    expect(described_class.resolve(token.plaintext_token)).to be_nil
    expect(described_class.resolve(replacement.plaintext_token)).to eq(replacement)
    expect(replacement.created_by).to eq(operator)

    replacement.update!(expires_at: 1.minute.ago)
    expect(described_class.resolve(replacement.plaintext_token)).to be_nil
  end

  # @spec PROJECT-PUBLICATION-003
  it "rejects the bearer secret once the credential is revoked" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])

    token.revoke!

    expect(described_class.resolve(token.plaintext_token)).to be_nil
    expect(token.allows?("issues")).to be(false)
  end

  # @spec PROJECT-PUBLICATION-003
  it "refuses to rotate a revoked credential so withdrawn authority is never restored" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    token.revoke!

    expect { token.rotate! }.to raise_error(ArgumentError, "cannot rotate a revoked token")
    expect(described_class.count).to eq(1)
    expect(token.reload).to be_revoked
  end

  # @spec PROJECT-PUBLICATION-007
  it "attributes the replacement to the original issuer when no actor is given" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])

    expect(token.rotate!.created_by).to eq(creator)
  end

  # @spec PROJECT-PUBLICATION-005
  it "refuses rotation after the project switches to an upstream target" do
    token = described_class.create_for!(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    project.update!(pr_target: "upstream", upstream_full_name: "upstream-owner/upstream-repo")

    expect { token.rotate! }.to raise_error(ActiveRecord::RecordInvalid)
    expect(token.reload).not_to be_revoked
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

  # @spec PROJECT-PUBLICATION-001
  it "rejects scopes outside the publication vocabulary" do
    token = described_class.build_for(project:, created_by: creator, name: "Harness", scopes: [ "issues" ])
    token.scopes = [ "issues", "merge" ]

    expect(token).not_to be_valid
    expect(token.errors[:scopes]).to include("must contain only publication scopes")
  end

  # @spec PROJECT-PUBLICATION-001
  it "requires a name the stored column can hold" do
    token = described_class.build_for(project:, created_by: creator, name: "", scopes: [ "issues" ])

    expect(token).not_to be_valid
    expect(token.errors[:name]).to include("can't be blank")

    token.name = "H" * 121

    expect(token).not_to be_valid
    expect(token.errors[:name]).to include("is too long (maximum is 120 characters)")
  end

  # @spec PROJECT-PUBLICATION-002
  it "rejects a token bound to an account other than the project's" do
    foreign_account = TenantContext.with_system_access { create(:account) }
    token = described_class.new(
      account: foreign_account,
      project:,
      created_by: creator,
      name: "Harness",
      scopes: [ "issues" ],
      public_id: SecureRandom.uuid,
      repository_full_name: project.pr_target_repository,
      token_digest: described_class.digest(SecureRandom.hex)
    )

    expect(token).not_to be_valid
    expect(token.errors[:project]).to include("must belong to the same account")
  end

  # @spec PROJECT-PUBLICATION-001
  it "rejects a creator that belongs to another account" do
    foreign_creator = TenantContext.with_system_access { create(:user, account: create(:account)) }
    token = described_class.build_for(project:, created_by: foreign_creator, name: "Harness", scopes: [ "issues" ])

    expect(token).not_to be_valid
    expect(token.errors[:created_by]).to include("must belong to the same account")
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
