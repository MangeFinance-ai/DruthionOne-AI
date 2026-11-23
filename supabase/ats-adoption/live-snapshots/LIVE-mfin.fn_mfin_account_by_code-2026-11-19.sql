CREATE OR REPLACE FUNCTION mfin.fn_mfin_account_by_code(p_legal_entity_id uuid, p_sample_account_id uuid, p_code text)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
  select a.id
  from mfin.account a
  join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
  where c.legal_entity_id = p_legal_entity_id and a.account_code = p_code and a.status = 'ACTIVE'
  order by (a.chart_of_accounts_id = (select s.chart_of_accounts_id from mfin.account s where s.id = p_sample_account_id)) desc,
           a.created_at, a.id
  limit 1
$function$
