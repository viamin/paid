CREATE OR REPLACE FUNCTION public.prevent_outcome_feedback_history_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  IF TG_OP = 'DELETE' AND pg_trigger_depth() > 1
     AND (
       NOT EXISTS (SELECT 1 FROM public.projects WHERE id = OLD.project_id)
       OR NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = OLD.account_id)
     ) THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'outcome feedback history is append-only';
END;
$function$
