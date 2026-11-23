CREATE OR REPLACE FUNCTION mfin.fn_mfin_period_for_date(p_book uuid, p_date date)
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v uuid; v_code text; v_name text;
begin
  select ap.id, ap.status_code, ap.period_name into v, v_code, v_name
  from mfin.accounting_book ab
  join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
  where ab.id = p_book and p_date between ap.start_date and ap.end_date and ap.status = 'ACTIVE'
  order by ap.period_number limit 1;
  if v is null then
    raise exception 'No accounting period covers %. Set up the fiscal year for that date first.', p_date
      using errcode = 'no_data_found';
  end if;
  if v_code <> 'OPEN' then
    raise exception 'The accounting period % (%) is %. Choose a date in an open period.', v_name, p_date, lower(v_code)
      using errcode = 'invalid_parameter_value';
  end if;
  return v;
end $function$
