CREATE OR REPLACE FUNCTION public.prevent_outcome_feedback_history_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  RAISE EXCEPTION 'outcome feedback history is append-only';
END;
$function$
