-- Rolled back by the migration spec transaction.
SET LOCAL client_min_messages=notice;
SET LOCAL statement_timeout='60s';
CREATE TEMP TABLE compat_template (
 id bigint PRIMARY KEY,label text,payload jsonb,tags text[],counter bigint,amount numeric(30,10),flag boolean,
 bytes bytea,uuid_value uuid,day_value date,duration interval,at_value timestamptz,scientific text,
 updated_at timestamptz,log_data jsonb
);
-- ORIGINAL_LOGGER_FUNCTION

CREATE TEMP TABLE compat_receipt (result jsonb);
DO $test$
DECLARE
 mode text; detached boolean; tab text; history_table text; fn text; argv text;
 old_log jsonb;new_log jsonb;payload text;seed text;checks integer=0;results jsonb='[]'::jsonb;
BEGIN
 BEGIN
  PERFORM hstore_to_jsonb_loose(hstore('scientific','1e10000000'));
  RAISE EXCEPTION 'Overflow fallback fixture did not trigger';
 EXCEPTION WHEN numeric_value_out_of_range THEN NULL;
 END;
 FOREACH detached IN ARRAY ARRAY[false,true] LOOP
  FOREACH mode IN ARRAY ARRAY['default','exclude','include','limited','debounce','full_snapshot','manual_history','seeded_insert','disabled'] LOOP
   PERFORM set_config('logidze.disabled','off',true);
   PERFORM set_config('logidze.full_snapshot','off',true);
   DROP TABLE IF EXISTS compat_old,compat_new,compat_old_history,compat_new_history;
   CREATE TEMP TABLE compat_old (LIKE compat_template INCLUDING ALL);
   CREATE TEMP TABLE compat_new (LIKE compat_template INCLUDING ALL);
   CREATE TEMP TABLE compat_old_history (loggable_type text,loggable_id bigint,log_data jsonb);
   CREATE TEMP TABLE compat_new_history (LIKE compat_old_history);
   IF detached THEN
    ALTER TABLE compat_old DROP COLUMN log_data;
    ALTER TABLE compat_new DROP COLUMN log_data;
   END IF;
   seed='{"v":1,"h":[{"v":1,"ts":1,"c":{"label":"seed","counter":2147484000}}]}';
   FOREACH tab IN ARRAY ARRAY['compat_old','compat_new'] LOOP
    fn=CASE WHEN tab='compat_old' THEN 'pg_temp.logidze_logger_original' ELSE 'public.logidze_logger' END;
    history_table=tab||'_history';
    argv=CASE mode
      WHEN 'limited' THEN '2,''updated_at'',null,false,null'
      WHEN 'debounce' THEN 'null,''updated_at'',null,false,1000'
      WHEN 'exclude' THEN 'null,''updated_at'',''{updated_at,label}'',false,null'
      WHEN 'include' THEN 'null,''updated_at'',''{label,payload,tags,counter,amount,flag,bytes,uuid_value,day_value,duration,at_value,scientific}'',true,null'
      ELSE 'null,''updated_at'',null,false,null' END;
    IF detached THEN argv=argv||format(',''Fixture'',%L',history_table); END IF;
    EXECUTE format('CREATE TRIGGER audit BEFORE INSERT OR UPDATE ON %I FOR EACH ROW WHEN (coalesce(current_setting(''logidze.disabled'',true),'''')<>''on'') EXECUTE FUNCTION %s(%s)',tab,fn,argv);
    IF mode='seeded_insert' AND detached THEN
     EXECUTE format('INSERT INTO %I VALUES (''Fixture'',1,%L::jsonb)',history_table,seed);
    END IF;
    EXECUTE format('INSERT INTO %I (id,label,payload,tags,counter,amount,flag,bytes,uuid_value,day_value,duration,at_value,scientific,updated_at%s) VALUES (1,''initial'',''{"nested":{"x":1},"unicode":"λ"}'',ARRAY[''a'',''b''],2147484000,12345678901234567890.1234567890,true,decode(''0001ff'',''hex''),''00000000-0000-0000-0000-000000000001'',''2026-11-01'',''1 day 2 hours'',''2026-11-01T12:00:00Z'',''normal'',''2026-11-01T12:00:00Z''%s)',tab,
     CASE WHEN mode='seeded_insert' AND NOT detached THEN ',log_data' ELSE '' END,
     CASE WHEN mode='seeded_insert' AND NOT detached THEN ','||quote_literal(seed)||'::jsonb' ELSE '' END);
   END LOOP;
   FOR i IN 0..4 LOOP
    IF i>0 THEN
     IF mode='full_snapshot' THEN PERFORM set_config('logidze.full_snapshot','on',true); END IF;
     IF mode='disabled' THEN PERFORM set_config('logidze.disabled','on',true); END IF;
     FOREACH tab IN ARRAY ARRAY['compat_old','compat_new'] LOOP
      EXECUTE format('UPDATE %I SET label=%L,payload=%L::jsonb,tags=%s,counter=%s,amount=amount+1,flag=NOT flag,scientific=%L,updated_at=%L::timestamptz WHERE id=1',tab,'changed_'||i,jsonb_build_object('nested',jsonb_build_object('x',i),'unicode','λ')::text,
       CASE WHEN i=3 THEN 'NULL' ELSE 'ARRAY[''c'',''d'']' END,2147484000+i,
       CASE WHEN i=2 THEN '1e10000000' ELSE 'normal' END,'2026-11-01T12:00:00.00'||i||'Z');
     END LOOP;
    END IF;
    IF detached THEN
     SELECT log_data INTO old_log FROM compat_old_history WHERE loggable_id=1;
     SELECT log_data INTO new_log FROM compat_new_history WHERE loggable_id=1;
    ELSE
     SELECT log_data INTO old_log FROM compat_old WHERE id=1;
     SELECT log_data INTO new_log FROM compat_new WHERE id=1;
    END IF;
    IF old_log IS NULL OR new_log IS NULL OR old_log::text<>new_log::text THEN
     RAISE EXCEPTION 'History mismatch mode=%,detached=%,step=%',mode,detached,i;
    END IF;
    IF i>0 AND mode<>'disabled' AND (new_log#>>'{h,-1,c,counter}')::bigint<>2147484000+i THEN
     RAISE EXCEPTION 'Business counter was not recorded mode=%,step=%',mode,i;
    END IF;
    checks=checks+1;
    IF mode='manual_history' AND i=2 THEN
     FOREACH tab IN ARRAY ARRAY['compat_old','compat_new'] LOOP
      IF detached THEN
       EXECUTE format('UPDATE %I SET log_data=jsonb_set(log_data,''{v}'',''1''::jsonb) WHERE loggable_id=1',tab||'_history');
      ELSE
       EXECUTE format('UPDATE %I SET log_data=jsonb_set(log_data,''{v}'',''1''::jsonb) WHERE id=1',tab);
      END IF;
     END LOOP;
    END IF;
   END LOOP;
   results=results||jsonb_build_array(jsonb_build_object('mode',mode,'detached',detached,'checks',5));
  END LOOP;
 END LOOP;
 INSERT INTO compat_receipt VALUES(jsonb_build_object('passed',true,'checks',checks,'scenarios',results,'overflow_fallback_exercised',true));
END $test$;
SELECT result FROM compat_receipt;
