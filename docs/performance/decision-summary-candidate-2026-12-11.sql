-- Investigation prototype; not used by the application.
-- Establish normal tenant context first. $1 filters the account; it grants no access.
WITH decision_rows AS MATERIALIZED (
  SELECT d.agent_run_id, d.project_id, d.actor,
         COALESCE(d.context ->> 'decision_status', 'applied') AS decision_status
  FROM orchestration_decisions d
  INNER JOIN projects p ON p.id = d.project_id
  WHERE p.account_id = $1
)
SELECT COUNT(*) AS total_count,
       SUM(CASE WHEN d.decision_status IN ('applied', 'deferred', 'resolved') THEN 1 ELSE 0 END) AS successful_count,
       SUM(CASE WHEN d.decision_status = 'noop' THEN 1 ELSE 0 END) AS noop_count,
       SUM(CASE WHEN d.decision_status = 'failed' THEN 1 ELSE 0 END) AS failed_count,
       COUNT(DISTINCT d.agent_run_id) AS linked_agent_run_count,
       COUNT(DISTINCT ar.id) FILTER (WHERE ar.status = 'completed') AS completed_run_count,
       COUNT(DISTINCT ar.id) FILTER (
         WHERE ar.status IN ('failed', 'timeout', 'token_budget_exceeded', 'auth_expired', 'rate_limited', 'cancelled')
       ) AS failed_run_count,
       COUNT(DISTINCT d.project_id) AS project_count,
       COUNT(DISTINCT d.actor) AS actor_count
FROM decision_rows d
LEFT OUTER JOIN agent_runs ar ON ar.id = d.agent_run_id;
