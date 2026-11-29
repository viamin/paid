# frozen_string_literal: true

# @spec AUTO-MERGE-011, POSTGRESQL-PERSISTENCE-014
#
# SecureConflictRepairScopeEvidences bound the tenant_isolation policy to the
# account, project, issue, producer run, and optional requester, but not to the
# producer revision. A raw-SQL writer could therefore persist evidence attached
# to the right run yet carrying the wrong pre-run revision, bypassing the
# model's scope_matches_producer validation. This recreates the policy so the
# write boundary also enforces pre_run_sha against the producer run's recorded
# pre_run_head_sha.
class EnforceConflictRepairScopeEvidenceRevision < ActiveRecord::Migration[8.1]
  def up
    install_policy(enforce_revision: true)
  end

  def down
    install_policy(enforce_revision: false)
  end

  def install_policy(enforce_revision: true)
    condition = evidence_scope_condition(enforce_revision:)
    safety_assured do
      execute "ALTER TABLE conflict_repair_scope_evidences ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE conflict_repair_scope_evidences FORCE ROW LEVEL SECURITY"
      execute "DROP POLICY IF EXISTS tenant_isolation ON conflict_repair_scope_evidences"
      execute <<~SQL
        CREATE POLICY tenant_isolation ON conflict_repair_scope_evidences
        FOR ALL USING (paid_tenant_bypass() OR (#{condition}))
        WITH CHECK (paid_tenant_bypass() OR (#{condition}))
      SQL
    end
  end

  private

  def evidence_scope_condition(enforce_revision:)
    <<~SQL.squish
      conflict_repair_scope_evidences.account_id = paid_current_account_id()
      AND EXISTS (
        SELECT 1 FROM projects
        WHERE projects.id = conflict_repair_scope_evidences.project_id
          AND projects.account_id = paid_current_account_id()
      )
      AND EXISTS (
        SELECT 1 FROM issues
        WHERE issues.id = conflict_repair_scope_evidences.issue_id
          AND issues.project_id = conflict_repair_scope_evidences.project_id
      )
      AND EXISTS (
        SELECT 1 FROM agent_runs
        WHERE agent_runs.id = conflict_repair_scope_evidences.agent_run_id
          AND agent_runs.project_id = conflict_repair_scope_evidences.project_id
          AND agent_runs.issue_id = conflict_repair_scope_evidences.issue_id
          #{revision_condition if enforce_revision}
      )
      AND (
        conflict_repair_scope_evidences.requested_by_id IS NULL
        OR EXISTS (
          SELECT 1 FROM users
          WHERE users.id = conflict_repair_scope_evidences.requested_by_id
            AND users.account_id = paid_current_account_id()
        )
      )
    SQL
  end

  def revision_condition
    "AND agent_runs.external_metadata->>'pre_run_head_sha' = conflict_repair_scope_evidences.pre_run_sha"
  end
end
