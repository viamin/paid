-- Synthetic, rollback-only audit-write experiment; not a migration.
-- Prototype derived from db/functions/logidze_logger_v05.sql.
-- Use the isolated acceptance database with a bounded 1 GiB memory limit.
-- Full audit payload/type/detached-history compatibility remains unverified.
BEGIN;
DO $guard$
BEGIN
  IF current_database() <> 'paid_test_pghero_combined' THEN
    RAISE EXCEPTION 'Run only in the isolated PgHero acceptance database';
  END IF;
  IF position('-- version: 5' IN pg_get_functiondef('public.logidze_logger()'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'Baseline must be Logidze logger v05';
  END IF;
END $guard$;
SET LOCAL client_min_messages=notice;
SET LOCAL statement_timeout='120s';
CREATE TEMP TABLE write_shape_probe (
 id integer PRIMARY KEY, business_state text, last_agent_run_at timestamptz,
 last_github_activity_at timestamptz, total_cost_cents integer, total_tokens_used integer,
 agent_runs_count integer,completed_agent_runs_count integer,readiness_evaluated_at timestamptz,
 updated_at timestamptz, log_data jsonb
);
CREATE OR REPLACE FUNCTION pg_temp.logidze_logger_optimized() RETURNS TRIGGER AS $body$
  -- version: 5
  DECLARE
    changes jsonb;
    new_row record;
    old_row record;
    new_json jsonb;
    old_json jsonb;
    version jsonb;
    full_snapshot boolean;
    log_data jsonb;
    new_v integer;
    size integer;
    history_limit integer;
    debounce_time integer;
    current_version integer;
    k text;
    iterator integer;
    item record;
    columns text[];
    include_columns boolean;
    detached_log_data jsonb;
    -- We use `detached_loggable_type` for:
    -- 1. Checking if current implementation is `--detached` (`log_data` is stored in a separated table)
    -- 2. If implementation is `--detached` then we use detached_loggable_type to determine
    --    to which table current `log_data` record belongs
    detached_loggable_type text;
    log_data_table_name text;
    log_data_is_empty boolean;
    log_data_ts_key_data text;
    ts timestamp with time zone;
    ts_column text;
    err_sqlstate text;
    err_message text;
    err_detail text;
    err_hint text;
    err_context text;
    err_table_name text;
    err_schema_name text;
    err_jsonb jsonb;
    err_captured boolean;
  BEGIN
    ts_column := NULLIF(TG_ARGV[1], 'null');
    columns := NULLIF(TG_ARGV[2], 'null');
    include_columns := NULLIF(TG_ARGV[3], 'null');
    detached_loggable_type := NULLIF(TG_ARGV[5], 'null');
    log_data_table_name := NULLIF(TG_ARGV[6], 'null');

    -- getting previous log_data if it exists for detached `log_data` storage variant
    IF detached_loggable_type IS NOT NULL
    THEN
      EXECUTE format(
        'SELECT ldtn.log_data ' ||
        'FROM %I ldtn ' ||
        'WHERE ldtn.loggable_type = $1 ' ||
          'AND ldtn.loggable_id = $2 '  ||
        'LIMIT 1',
        log_data_table_name
      ) USING detached_loggable_type, NEW.id INTO detached_log_data;
    END IF;

    IF detached_loggable_type IS NULL
    THEN
        log_data_is_empty = NEW.log_data is NULL OR NEW.log_data = '{}'::jsonb;
    ELSE
        log_data_is_empty = detached_log_data IS NULL OR detached_log_data = '{}'::jsonb;
    END IF;

    IF log_data_is_empty
    THEN
      IF columns IS NOT NULL THEN
        log_data = logidze_snapshot(to_jsonb(NEW.*), ts_column, columns, include_columns);
      ELSE
        log_data = logidze_snapshot(to_jsonb(NEW.*), ts_column);
      END IF;

      IF log_data#>>'{h, -1, c}' != '{}' THEN
        IF detached_loggable_type IS NULL
        THEN
          NEW.log_data := log_data;
        ELSE
          EXECUTE format(
            'INSERT INTO %I(log_data, loggable_type, loggable_id) ' ||
            'VALUES ($1, $2, $3);',
            log_data_table_name
          ) USING log_data, detached_loggable_type, NEW.id;
        END IF;
      END IF;

    ELSE

      IF detached_loggable_type IS NULL THEN
        new_row := jsonb_populate_record(NEW, '{"log_data":null}'::jsonb);
      ELSE
        new_row := NEW;
      END IF;
      new_json := to_jsonb(new_row);
      IF TG_OP = 'UPDATE' THEN
        IF detached_loggable_type IS NULL THEN
          old_row := jsonb_populate_record(OLD, '{"log_data":null}'::jsonb);
        ELSE
          old_row := OLD;
        END IF;
        old_json := to_jsonb(old_row);
        IF new_json = old_json THEN
          IF detached_loggable_type IS NOT NULL THEN
            RETURN NEW;
          END IF;
          IF NEW.log_data IS NOT DISTINCT FROM OLD.log_data THEN
            RETURN NEW;
          END IF;
        END IF;
      END IF;

      history_limit := NULLIF(TG_ARGV[0], 'null');
      debounce_time := NULLIF(TG_ARGV[4], 'null');

      IF detached_loggable_type IS NULL
      THEN
          log_data := NEW.log_data;
      ELSE
          log_data := detached_log_data;
      END IF;

      current_version := (log_data->>'v')::int;

      IF ts_column IS NULL THEN
        ts := statement_timestamp();
      ELSEIF TG_OP = 'UPDATE' THEN
        ts := (new_json ->> ts_column)::timestamp with time zone;
        IF ts IS NULL OR ts = (old_json ->> ts_column)::timestamp with time zone THEN
          ts := statement_timestamp();
        END IF;
      ELSEIF TG_OP = 'INSERT' THEN
        ts := (new_json ->> ts_column)::timestamp with time zone;

        IF detached_loggable_type IS NULL
        THEN
          log_data_ts_key_data = NEW.log_data #>> '{h,-1,ts}';
        ELSE
          log_data_ts_key_data = detached_log_data #>> '{h,-1,ts}';
        END IF;

        IF ts IS NULL OR (extract(epoch from ts) * 1000)::bigint = log_data_ts_key_data::bigint THEN
            ts := statement_timestamp();
        END IF;
      END IF;

      full_snapshot := (coalesce(current_setting('logidze.full_snapshot', true), '') = 'on') OR (TG_OP = 'INSERT');

      IF current_version < (log_data#>>'{h,-1,v}')::int THEN
        iterator := 0;
        FOR item in SELECT * FROM jsonb_array_elements(log_data->'h')
        LOOP
          IF (item.value->>'v')::int > current_version THEN
            log_data := jsonb_set(
              log_data,
              '{h}',
              (log_data->'h') - iterator
            );
          END IF;
          iterator := iterator + 1;
        END LOOP;
      END IF;

      changes := '{}';

      IF full_snapshot THEN
        BEGIN
          changes = hstore_to_jsonb_loose(hstore(new_row));
        EXCEPTION
          WHEN NUMERIC_VALUE_OUT_OF_RANGE THEN
            changes = row_to_json(new_row)::jsonb;
            FOR k IN (SELECT key FROM jsonb_each(changes))
            LOOP
              IF jsonb_typeof(changes->k) = 'object' THEN
                changes = jsonb_set(changes, ARRAY[k], to_jsonb(changes->>k));
              END IF;
            END LOOP;
        END;
      ELSE
        BEGIN
          changes = hstore_to_jsonb_loose(
                hstore(new_row) - hstore(old_row)
            );
        EXCEPTION
          WHEN NUMERIC_VALUE_OUT_OF_RANGE THEN
            changes = (SELECT
              COALESCE(json_object_agg(key, value), '{}')::jsonb
              FROM
              jsonb_each(row_to_json(new_row)::jsonb)
              WHERE NOT jsonb_build_object(key, value) <@ row_to_json(old_row)::jsonb);
            FOR k IN (SELECT key FROM jsonb_each(changes))
            LOOP
              IF jsonb_typeof(changes->k) = 'object' THEN
                changes = jsonb_set(changes, ARRAY[k], to_jsonb(changes->>k));
              END IF;
            END LOOP;
        END;
      END IF;

      -- We store `log_data` in a separate table for the `detached` mode
      -- So we remove `log_data` only when we store historic data in the record's origin table
      IF detached_loggable_type IS NULL
      THEN
          changes = changes - 'log_data';
      END IF;

      IF columns IS NOT NULL THEN
        changes = logidze_filter_keys(changes, columns, include_columns);
      END IF;

      IF changes = '{}' THEN
        RETURN NEW; -- pass
      END IF;

      new_v := (log_data#>>'{h,-1,v}')::int + 1;

      size := jsonb_array_length(log_data->'h');
      version := logidze_version(new_v, changes, ts);

      IF (
        debounce_time IS NOT NULL AND
        (version->>'ts')::bigint - (log_data#>'{h,-1,ts}')::text::bigint <= debounce_time
      ) THEN
        -- merge new version with the previous one
        new_v := (log_data#>>'{h,-1,v}')::int;
        version := logidze_version(new_v, (log_data#>'{h,-1,c}')::jsonb || changes, ts);
        -- remove the previous version from log
        log_data := jsonb_set(
          log_data,
          '{h}',
          (log_data->'h') - (size - 1)
        );
      END IF;

      log_data := jsonb_set(
        log_data,
        ARRAY['h', size::text],
        version,
        true
      );

      log_data := jsonb_set(
        log_data,
        '{v}',
        to_jsonb(new_v)
      );

      IF history_limit IS NOT NULL AND history_limit <= size THEN
        log_data := logidze_compact_history(log_data, size - history_limit + 1);
      END IF;

      IF detached_loggable_type IS NULL
      THEN
        NEW.log_data := log_data;
      ELSE
        detached_log_data = log_data;
        EXECUTE format(
          'UPDATE %I ' ||
          'SET log_data = $1 ' ||
          'WHERE %I.loggable_type = $2 ' ||
          'AND %I.loggable_id = $3',
          log_data_table_name,
          log_data_table_name,
          log_data_table_name
        ) USING detached_log_data, detached_loggable_type, NEW.id;
      END IF;
    END IF;

    RETURN NEW; -- result
  EXCEPTION
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS err_sqlstate = RETURNED_SQLSTATE,
                              err_message = MESSAGE_TEXT,
                              err_detail = PG_EXCEPTION_DETAIL,
                              err_hint = PG_EXCEPTION_HINT,
                              err_context = PG_EXCEPTION_CONTEXT,
                              err_schema_name = SCHEMA_NAME,
                              err_table_name = TABLE_NAME;
      err_jsonb := jsonb_build_object(
        'returned_sqlstate', err_sqlstate,
        'message_text', err_message,
        'pg_exception_detail', err_detail,
        'pg_exception_hint', err_hint,
        'pg_exception_context', err_context,
        'schema_name', err_schema_name,
        'table_name', err_table_name
      );
      err_captured = logidze_capture_exception(err_jsonb);
      IF err_captured THEN
        return NEW;
      ELSE
        RAISE;
      END IF;
  END;
$body$
LANGUAGE plpgsql;

INSERT INTO write_shape_probe VALUES (1,'initial',now(),now(),0,0,0,0,now(),now(),NULL);
CREATE TEMP TABLE write_shape_receipt (result jsonb);
DO $$
DECLARE
 seed jsonb; mode text; op text; excluded text; query text; started timestamptz;
 result jsonb='[]'::jsonb; bytes integer; text_bytes integer; versions integer; elapsed numeric;
BEGIN
 SELECT json_build_object('v',91286,'h',json_agg(
  json_build_object('v',n,'ts',1790000000000+n,'c',
   CASE WHEN n%5<3 THEN jsonb_build_object('updated_at','2026-11-01 12:00:00.'||lpad((n%1000000)::text,6,'0'))
   ELSE jsonb_build_object('business_state',md5(n::text)||md5((n+1)::text)) END) ORDER BY n))::jsonb
 INTO seed FROM generate_series(1,91286) n;
 FOREACH mode IN ARRAY ARRAY['v03','optimized_v03','disabled'] LOOP
  excluded='{last_polled_at,last_agent_run_at,last_github_activity_at,last_issue_sync_at,total_cost_cents,total_tokens_used';
  IF mode IN ('v03','optimized_v03') THEN excluded=excluded||',updated_at'; END IF;
  excluded=excluded||'}';
  EXECUTE 'DROP TRIGGER IF EXISTS write_shape_audit ON write_shape_probe';
  EXECUTE format('CREATE TRIGGER write_shape_audit BEFORE INSERT OR UPDATE ON write_shape_probe FOR EACH ROW WHEN (coalesce(current_setting(''logidze.disabled'',true),'''') <> ''on'') EXECUTE FUNCTION %s(null,''updated_at'',%L)',CASE WHEN mode='optimized_v03' THEN 'pg_temp.logidze_logger_optimized' ELSE 'public.logidze_logger' END,excluded);
  FOREACH op IN ARRAY ARRAY['last_agent_run_at','last_github_activity_at','cost_totals','agent_runs_count','completed_agent_runs_count','readiness_evaluated_at','no_op'] LOOP
   PERFORM set_config('logidze.disabled','on',true);
   UPDATE write_shape_probe SET log_data=seed,last_agent_run_at=now(),last_github_activity_at=now(),
    total_cost_cents=0,total_tokens_used=0,agent_runs_count=0,completed_agent_runs_count=0,
    readiness_evaluated_at=now(),updated_at=now();
   SELECT pg_column_size(log_data),octet_length(log_data::text) INTO bytes,text_bytes FROM write_shape_probe;
   IF mode<>'disabled' THEN PERFORM set_config('logidze.disabled','off',true); END IF;
   query=CASE op
    WHEN 'last_agent_run_at' THEN 'UPDATE write_shape_probe SET last_agent_run_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=1'
    WHEN 'last_github_activity_at' THEN 'UPDATE write_shape_probe SET last_github_activity_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=1'
    WHEN 'cost_totals' THEN 'UPDATE write_shape_probe SET total_cost_cents=total_cost_cents+1,total_tokens_used=total_tokens_used+1,updated_at=clock_timestamp() WHERE id=1'
    WHEN 'agent_runs_count' THEN 'UPDATE write_shape_probe SET agent_runs_count=agent_runs_count+1 WHERE id=1'
    WHEN 'completed_agent_runs_count' THEN 'UPDATE write_shape_probe SET completed_agent_runs_count=completed_agent_runs_count+1 WHERE id=1'
    WHEN 'readiness_evaluated_at' THEN 'UPDATE write_shape_probe SET readiness_evaluated_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=1'
    ELSE 'UPDATE write_shape_probe SET business_state=business_state WHERE id=1' END;
   started=clock_timestamp();
   FOR i IN 1..3 LOOP EXECUTE query; END LOOP;
   elapsed=extract(epoch FROM clock_timestamp()-started)*1000;
   SELECT jsonb_array_length(log_data->'h') INTO versions FROM write_shape_probe;
   IF mode='disabled' OR op='no_op' OR (mode IN ('v03','optimized_v03') AND op IN ('last_agent_run_at','last_github_activity_at','cost_totals')) THEN
    IF versions<>91286 THEN RAISE EXCEPTION 'Unexpected audit growth for %/%',mode,op; END IF;
   ELSE
    IF versions<>91289 THEN RAISE EXCEPTION 'Missing audit versions for %/%',mode,op; END IF;
   END IF;
   result=result||jsonb_build_array(jsonb_build_object('mode',mode,'operation',op,'updates',3,
    'elapsed_ms',elapsed,'mean_ms',elapsed/3,'history_versions',versions,
    'seed_physical_bytes',bytes,'seed_text_bytes',text_bytes));
  END LOOP;
 END LOOP;
 INSERT INTO write_shape_receipt VALUES (jsonb_build_object('passed',true,'rows',result));
 RAISE NOTICE 'PGHERO_WRITE_SHAPE_PROBE:%',jsonb_build_object('passed',true,'rows',result);
END $$;
SELECT result FROM write_shape_receipt;
ROLLBACK;
