-- VERIFY 20260930237000 — read-only (everything runs inside a rolled-back transaction).
-- Times fn_mfin_privileged_orgs for the active users with the most user_role rows.
begin;
create temp table _perf(label text, ok boolean, detail text) on commit drop;
do $$
declare r record; t0 timestamptz; ms numeric; worst numeric := 0; who text := '';
begin
  insert into _perf values ('Q01 candidates is materialized',
    position('materialized' in lower(pg_get_functiondef('mfin.fn_mfin_privileged_orgs(text[],text)'::regprocedure))) > 0, null);
  insert into _perf values ('Q02 authenticated may execute; anon may not',
    has_function_privilege('authenticated', 'mfin.fn_mfin_privileged_orgs(text[],text)', 'execute')
    and not has_function_privilege('anon', 'mfin.fn_mfin_privileged_orgs(text[],text)', 'execute'), null);
  for r in select au.user_id, au.auth_user_id, count(*) n from admin.app_user au join admin.user_role ur on ur.user_id = au.user_id and ur.status
           where au.status and au.auth_user_id is not null group by 1, 2 order by 3 desc limit 5 loop
    perform set_config('request.jwt.claim.sub', r.auth_user_id::text, true);
    perform mfin.fn_mfin_privileged_orgs(array['MFIN_MI_INVOICE'], 'READ');  -- warm
    t0 := clock_timestamp();
    perform mfin.fn_mfin_privileged_orgs(array['MFIN_MI_INVOICE'], 'READ');
    ms := round(extract(epoch from clock_timestamp() - t0) * 1000, 1);
    who := who || format('user %s (%s roles rows): %s ms; ', r.user_id, r.n, ms);
    worst := greatest(worst, ms);
  end loop;
  insert into _perf values ('Q03 policy lookup under 50 ms for the heaviest users', worst < 50, who);
end $$;
select label, case when ok then 'PASS' else 'FAIL' end as result, detail from _perf order by label;
rollback;
