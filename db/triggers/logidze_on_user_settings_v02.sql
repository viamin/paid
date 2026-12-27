CREATE TRIGGER "logidze_on_user_settings"
BEFORE UPDATE OR INSERT ON "user_settings" FOR EACH ROW
WHEN (coalesce(current_setting('logidze.disabled', true), '') <> 'on')
-- Scheduling cursors are operational state; preference changes retain timestamps.
EXECUTE PROCEDURE logidze_logger(null, 'updated_at', '{runner_round_robin_state,updated_at}');
