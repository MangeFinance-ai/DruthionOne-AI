-- ROLLBACK for file 59 (ledger 20261112270000). PROPOSED, NOT APPLIED.
-- Deletes only the rows file 59 added (state_id greater than 2 for the United States and India, with the codes listed in the file) and ONLY those that nothing refers to.
-- REFUSES, changing nothing, if an address, a wage-tax rule or any other row refers to one of them: it would otherwise orphan data. Run it AFTER rolling back file 60.
begin;

do $preflight$
declare v_n bigint;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112270000') then
    raise exception 'STATE_ROLLBACK_DRIFT: ledger row 20261112270000 is not there; file 59 is not applied. Nothing was changed.';
  end if;
  if to_regclass('mfin.wage_tax_rule') is not null then
    raise exception 'STATE_ROLLBACK_DRIFT: mfin.wage_tax_rule still exists; roll back file 60 first. Nothing was changed.';
  end if;
  select count(*) into v_n from wfo.wfo_employee_address a where a.state_id > 2 and a.state_id in (select state_id from admin.state);
  if v_n > 0 then
    raise exception 'STATE_ROLLBACK_DATA: % employee address rows use a state added by file 59. Nothing was changed.', v_n;
  end if;
end $preflight$;

delete from admin.state st using admin.country c
 where c.country_id = st.country_id and st.state_id > 2
   and ((upper(btrim(c.country_code)) in ('US', 'USA') and st.state_code in ('AK', 'AL', 'AR', 'AZ', 'CA', 'CO', 'CT', 'DC', 'DE', 'FL', 'GA', 'HI', 'IA', 'ID', 'IL', 'IN', 'KS', 'KY', 'LA', 'MA', 'MD', 'ME', 'MI', 'MN', 'MO', 'MS', 'MT', 'NC', 'ND', 'NE', 'NH', 'NJ', 'NM', 'NV', 'NY', 'OH', 'OK', 'OR', 'PA', 'RI', 'SC', 'SD', 'TN', 'TX', 'UT', 'VA', 'VT', 'WA', 'WI', 'WV', 'WY'))
     or (upper(btrim(c.country_code)) in ('IN', 'IND') and st.state_code in ('AN', 'AP', 'AR', 'AS', 'BR', 'CG', 'CH', 'DH', 'DL', 'GA', 'GJ', 'HP', 'HR', 'JH', 'JK', 'KA', 'KL', 'LA', 'LD', 'MH', 'ML', 'MN', 'MP', 'MZ', 'NL', 'OD', 'PB', 'PY', 'RJ', 'SK', 'TG', 'TN', 'TR', 'UP', 'UT', 'WB')));

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112270000';

commit;
