-- VERIFY 20260930238000 — read-only (runs inside a rolled-back transaction).
begin;
create temp table _cl(label text, ok boolean, detail text) on commit drop;
grant all on _cl to authenticated;
do $$
declare r record; n_own int; n_other int; n_lists int; det text := ''; bad int := 0; tested int := 0;
begin
  insert into _cl values ('C01 one code_list and four code_value policies, none for anon',
    (select count(*) from pg_policies where schemaname='admin' and tablename='code_list' and permissive='PERMISSIVE') = 1
    and (select count(*) from pg_policies where schemaname='admin' and tablename='code_value' and permissive='PERMISSIVE') = 4
    and not exists (select 1 from pg_policies where schemaname='admin' and tablename in ('code_list','code_value') and 'anon' = any(roles)), null);
  -- for each organization with payment methods: one user holding READ on a Payment screen there
  for r in
    select distinct on (cv.organization_id) cv.organization_id, au.user_id, au.auth_user_id
    from admin.code_value cv
    join admin.code_list cl on cl.id = cv.code_list_id and cl.list_code = 'PAYMENT_METHOD'
    join admin.user_role ur on ur.organization_id = cv.organization_id and ur.status
    join admin.app_user au on au.user_id = ur.user_id and au.status and au.auth_user_id is not null
    where cv.organization_id is not null and not admin.fn_user_holds_admin_role(au.user_id)
    order by cv.organization_id, au.user_id
  loop
    perform set_config('request.jwt.claim.sub', r.auth_user_id::text, true);
    if not mfin.fn_mfin_has_privilege(r.organization_id, array['MFIN_MI_PAYMENT','MFIN_MO_PAYMENT'], 'READ') then continue; end if;
    execute 'set local role authenticated';
    select count(*) into n_lists from admin.code_list where list_code = 'PAYMENT_METHOD';
    select count(*) into n_own from admin.code_value cv join admin.code_list cl on cl.id = cv.code_list_id
      where cl.list_code = 'PAYMENT_METHOD' and cv.organization_id = r.organization_id;
    select count(*) into n_other from admin.code_value cv where cv.organization_id is not null and cv.organization_id <> r.organization_id
      and not (cv.organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_CODELIST','MFIN_MI_PAYMENT','MFIN_MO_PAYMENT'], 'READ')));
    execute 'reset role';
    tested := tested + 1;
    det := det || format('org %s user %s: list %s, own methods %s, other orgs %s; ', r.organization_id, r.user_id, n_lists, n_own, n_other);
    if n_lists <> 1 or n_own = 0 or n_other <> 0 then bad := bad + 1; end if;
  end loop;
  insert into _cl values ('C02 payment users see their own payment methods and no other tenant''s', tested > 0 and bad = 0,
    coalesce(nullif(det, ''), 'no tenant user with a Payment grant found'));
end $$;
select label, case when ok then 'PASS' else 'FAIL' end as result, detail from _cl order by label;
rollback;
