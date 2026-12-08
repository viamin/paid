CREATE TRIGGER "logidze_on_projects"
BEFORE UPDATE OR INSERT ON "projects" FOR EACH ROW
WHEN (coalesce(current_setting('logidze.disabled', true), '') <> 'on')
-- Version timestamp metadata preserves the time of substantive changes.
-- Excluding updated_at prevents otherwise excluded writes from growing history.
EXECUTE PROCEDURE logidze_logger(null, 'updated_at', '{last_polled_at,last_agent_run_at,last_github_activity_at,last_issue_sync_at,total_cost_cents,total_tokens_used,updated_at}');
