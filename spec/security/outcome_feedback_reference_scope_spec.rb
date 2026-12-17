# frozen_string_literal: true

require "rails_helper"

RSpec.describe OutcomeFeedback, :tenant_isolation do
  let(:connection) { ActiveRecord::Base.connection }
  let(:records) do
    TenantContext.with_system_access do
      account = create(:account)
      author = create(:user, account:)
      project = create(:project, account:, created_by: author)
      other_project = create(:project, account:, created_by: author)
      foreign_account = create(:account)
      foreign_author = create(:user, account: foreign_account)
      foreign_project = create(:project, account: foreign_account, created_by: foreign_author)
      projects = [ project, other_project, foreign_project ]
      projects.each { |entry| FeatureFlags.enable!(:outcome_feedback, project: entry) }
      feedbacks = projects.map do |entry|
        OutcomeFeedbacks::Record.call(account: entry.account, project: entry, author: entry.created_by,
          vote: "positive", target_kind: "project")
      end
      { account:, author:, project:, other_project:, foreign_author:, foreign_project:,
        feature: create(:feature_intent, project:), other_feature: create(:feature_intent, project: other_project),
        foreign_feature: create(:feature_intent, project: foreign_project),
        feedback: feedbacks[0], other_feedback: feedbacks[1], foreign_feedback: feedbacks[2] }
    end
  end

  around do |example|
    account = records.fetch(:account)
    role = "paid_outcome_scope_#{Process.pid}_#{SecureRandom.hex(4)}"
    quoted_role = connection.quote_table_name(role)
    connection.transaction(requires_new: true) do
      connection.execute("CREATE ROLE #{quoted_role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("GRANT USAGE ON SCHEMA public TO #{quoted_role}")
      connection.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO #{quoted_role}")
      connection.execute("GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO #{quoted_role}")
      connection.execute("GRANT #{quoted_role} TO current_user")
      connection.execute("SET LOCAL ROLE #{quoted_role}")
      TenantContext.with(account) do
        normal_role = connection.select_value("SELECT NOT (rolsuper OR rolbypassrls) FROM pg_roles WHERE rolname = current_user")
        bypass = connection.select_value("SELECT paid_tenant_bypass()")
        raise "Raw-write fixture requires an ordinary tenant role" unless normal_role.equal?(true) && bypass.equal?(false)
        example.run
      end
      raise ActiveRecord::Rollback
    end
  end

  %i[project author feature other_feature].each do |reference|
    # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
    it "rejects feedback with a mismatched #{reference} reference under a real tenant role" do
      changed = case reference
      when :project then { project_id: records.fetch(:foreign_project).id }
      when :author then { author_id: records.fetch(:foreign_author).id }
      when :feature then { feature_intent_id: records.fetch(:foreign_feature).id }
      when :other_feature then { feature_intent_id: records.fetch(:other_feature).id }
      end
      expect { raw_insert(:outcome_feedbacks, feedback_attributes.merge(changed)) }
        .to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end

  %i[project parent other_parent actor].each do |reference|
    # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
    it "rejects history with a mismatched #{reference} reference under a real tenant role" do
      changed = case reference
      when :project then { project_id: records.fetch(:foreign_project).id }
      when :parent then { outcome_feedback_id: records.fetch(:foreign_feedback).id }
      when :other_parent then { outcome_feedback_id: records.fetch(:other_feedback).id }
      when :actor then { actor_id: records.fetch(:foreign_author).id }
      end
      expect { raw_insert(:outcome_feedback_histories, history_attributes.merge(changed)) }
        .to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "accepts own-scope raw feedback and history including an optional feature" do
    feedback_id = raw_insert(:outcome_feedbacks, feedback_attributes.merge(feature_intent_id: records.fetch(:feature).id))
    expect(raw_insert(:outcome_feedback_histories, history_attributes.merge(outcome_feedback_id: feedback_id))).to be_present
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "keeps ordinary account RLS active for raw writes" do
    attributes = feedback_attributes.merge(account_id: records.fetch(:foreign_project).account_id,
      project_id: records.fetch(:foreign_project).id, author_id: records.fetch(:foreign_author).id)
    expect { raw_insert(:outcome_feedbacks, attributes) }
      .to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "retains optional-feature nulling on feature deletion" do
    feedback_id = raw_insert(:outcome_feedbacks, feedback_attributes.merge(feature_intent_id: records.fetch(:feature).id))
    raw_write { connection.execute("DELETE FROM feature_intents WHERE id = #{records.fetch(:feature).id}") }
    expect(connection.select_value("SELECT feature_intent_id FROM outcome_feedbacks WHERE id = #{feedback_id}")).to be_nil
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "rejects moving a referenced feature to another project" do
    raw_insert(:outcome_feedbacks, feedback_attributes.merge(feature_intent_id: records.fetch(:feature).id))
    expect do
      raw_write do
        connection.execute("UPDATE feature_intents SET project_id = #{records.fetch(:other_project).id} WHERE id = #{records.fetch(:feature).id}")
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "rejects moving a feedback parent away from its retained history" do
    feedback_id = raw_insert(:outcome_feedbacks, feedback_attributes)
    raw_insert(:outcome_feedback_histories, history_attributes.merge(outcome_feedback_id: feedback_id))
    expect do
      raw_write do
        connection.execute("UPDATE outcome_feedbacks SET project_id = #{records.fetch(:other_project).id} WHERE id = #{feedback_id}")
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  private

  def feedback_attributes
    { account_id: records.fetch(:account).id, project_id: records.fetch(:project).id,
      author_id: records.fetch(:author).id, target_kind: "project", target_key: "raw-#{SecureRandom.uuid}",
      vote: "positive", submitted_at: Time.current, created_at: Time.current, updated_at: Time.current }
  end

  def history_attributes
    { account_id: records.fetch(:account).id, project_id: records.fetch(:project).id,
      outcome_feedback_id: records.fetch(:feedback).id, actor_id: records.fetch(:author).id,
      event: "submitted", vote: "positive", occurred_at: Time.current, created_at: Time.current, updated_at: Time.current }
  end

  def raw_insert(table, attributes)
    raw_write do
      columns = attributes.keys.map { |key| connection.quote_column_name(key) }.join(", ")
      values = attributes.values.map { |value| connection.quote(value) }.join(", ")
      connection.select_value("INSERT INTO #{connection.quote_table_name(table)} (#{columns}) VALUES (#{values}) RETURNING id")
    end
  end

  def raw_write
    result = nil
    connection.transaction(requires_new: true) do
      result = yield
      connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
      connection.execute("SET CONSTRAINTS ALL DEFERRED")
    end
    result
  end
end
