-- READ-ONLY assertions for 78_ats_rate_visibility_PROPOSED.sql. Raises on the first failure.
-- Part 3 (role consistency) reads the RBAC tables registered by 76; where they are absent or application 11 has no
-- roles yet (76 not applied), it reports SKIPPED, not FAIL.
do $$
declare
  r record;
  v_bad text;
begin
  -- 1 column privileges: protected columns unreadable, every other column readable, no table-level SELECT.
  for r in select * from (values
      ('submission',  array['bill_rate','pay_rate','payload_snapshot']),
      ('offer',       array['pay_rate','bill_rate']),
      ('job_opening', array['bill_rate','pay_rate_max'])) x(tbl, protected)
  loop
    if has_table_privilege('authenticated', 'ats.' || r.tbl, 'SELECT') then
      raise exception 'FAIL: authenticated still has table-level SELECT on ats.%', r.tbl;
    end if;
    select string_agg(c.column_name, ', ') into v_bad
      from information_schema.columns c
     where c.table_schema = 'ats' and c.table_name = r.tbl
       and has_column_privilege('authenticated', 'ats.' || r.tbl, c.column_name, 'SELECT') = (c.column_name = any (r.protected));
    if v_bad is not null then
      raise exception 'FAIL: ats.% column SELECT wrong for authenticated on: %', r.tbl, v_bad;
    end if;
    if (select count(*) from unnest(r.protected) p
         where exists (select 1 from information_schema.columns c
                        where c.table_schema = 'ats' and c.table_name = r.tbl and c.column_name = p)) <> cardinality(r.protected) then
      raise exception 'FAIL: a protected column of ats.% is missing', r.tbl;
    end if;
    -- INSERT/UPDATE untouched: job_opening keeps them; submission and offer never had them.
    if has_table_privilege('authenticated', 'ats.' || r.tbl, 'INSERT') <> (r.tbl = 'job_opening')
       or has_table_privilege('authenticated', 'ats.' || r.tbl, 'UPDATE') <> (r.tbl = 'job_opening') then
      raise exception 'FAIL: INSERT/UPDATE privileges on ats.% changed', r.tbl;
    end if;
  end loop;

  -- 2 functions: owner, security mode, search_path, ACL.
  for r in select p.oid::regprocedure::text sig, p.prosecdef, p.proconfig, p.proowner::regrole::text own, x.secdef, x.cfg
             from (values ('ats.fn_can_see_rates()', false, array['search_path=""']),
                          ('ats.fn_read_rates(text,uuid[])', true, array['search_path=ats, pg_temp'])) x(sig, secdef, cfg)
             left join pg_catalog.pg_proc p on p.oid = to_regprocedure(x.sig)
  loop
    if r.sig is null then raise exception 'FAIL: function missing'; end if;
    if r.prosecdef <> r.secdef then raise exception 'FAIL: % security definer = %', r.sig, r.prosecdef; end if;
    if r.proconfig is distinct from r.cfg then raise exception 'FAIL: % proconfig %', r.sig, r.proconfig; end if;
    if r.own <> 'postgres' then raise exception 'FAIL: % owner %', r.sig, r.own; end if;
    if not has_function_privilege('authenticated', r.sig, 'EXECUTE') then raise exception 'FAIL: authenticated cannot execute %', r.sig; end if;
    if has_function_privilege('anon', r.sig, 'EXECUTE') then raise exception 'FAIL: anon can execute %', r.sig; end if;
    if exists (select 1 from pg_catalog.pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                where p.oid = to_regprocedure(r.sig) and a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception 'FAIL: PUBLIC can execute %', r.sig;
    end if;
  end loop;
  if (select regexp_replace(lower(prosrc), '\s', '', 'g') from pg_catalog.pg_proc where oid = 'ats.fn_can_see_rates()'::regprocedure)
     <> 'selectcoalesce(ats.fn_can(array[''ats_submission''],''read''),false)' then
    raise exception 'FAIL: fn_can_see_rates is not the ATS_SUBMISSION READ predicate';
  end if;
  raise notice 'ats_rate_visibility verify OK (columns, functions)';
end $$;

-- 2b vendor_metric_point: the read policy hides GROSS_BILLING/BILLED_HOURS unless fn_can_see_rates(); both
--    restrictive policies still present.
do $$
declare v_bad text;
begin
  select string_agg(x.name, ', ') into v_bad
    from (values ('vendor_metric_point_read', true,  'r', '(( SELECT ats.fn_can(ARRAY[''ATS_VENDOR''::text, ''ATS_REPORT''::text], ''READ''::text) AS fn_can) AND ((metric_code <> ALL (ARRAY[''GROSS_BILLING''::text, ''BILLED_HOURS''::text])) OR ( SELECT ats.fn_can_see_rates() AS fn_can_see_rates)))'),
                 ('active_organization_only',  false, '*', null),
                 ('must_change_password_guard', false, '*', null)) x(name, permissive, cmd, qual)
   where not exists (select 1 from pg_catalog.pg_policy p
                      where p.polrelid = 'ats.vendor_metric_point'::regclass and p.polname = x.name
                        and p.polpermissive = x.permissive and p.polcmd = x.cmd::"char"
                        and p.polroles = array['authenticated'::regrole::oid]
                        and (x.qual is null or pg_get_expr(p.polqual, p.polrelid) = x.qual));
  if v_bad is not null then
    raise exception 'FAIL: ats.vendor_metric_point policy wrong or missing: %', v_bad;
  end if;
  -- Exactly these three: any extra permissive policy would reopen the derived-rate path.
  select string_agg(p.polname, ', ' order by p.polname) into v_bad
    from pg_catalog.pg_policy p
   where p.polrelid = 'ats.vendor_metric_point'::regclass
     and p.polname not in ('vendor_metric_point_read', 'active_organization_only', 'must_change_password_guard');
  if v_bad is not null then
    raise exception 'FAIL: ats.vendor_metric_point has extra policy(ies): %', v_bad;
  end if;
  raise notice 'ats_rate_visibility verify OK (vendor_metric_point policies)';
end $$;

-- 3 consistency: every role that may CREATE/UPDATE/APPROVE submissions, offers or openings may also READ ATS_SUBMISSION
--   (so no writer is blind to the rates of what it writes). FULL_ACCESS counts as every privilege.
do $$
declare v_bad text; v_has boolean := false;
begin
  -- Dynamic SQL: on a database without the RBAC tables a static reference would fail to plan.
  if to_regclass('admin.role_interface_privilege') is not null and to_regclass('admin.role') is not null
     and to_regclass('admin.application_interface') is not null and to_regclass('admin.privilege') is not null then
    execute 'select exists (select 1 from admin.role where application_id = 11)' into v_has;
  end if;
  if not v_has then
    raise notice 'ats_rate_visibility consistency SKIPPED: no application 11 roles (76 not applied)';
    return;
  end if;
  execute $q$
  with g as (
    select r.role_id, r.role_code, i.interface_code, p.privilege_code
      from admin.role_interface_privilege g
      join admin.role r on r.role_id = g.role_id
      join admin.application_interface i on i.interface_id = g.interface_id
      join admin.privilege p on p.privilege_id = g.privilege_id
     where r.application_id = 11 and i.application_id = 11 and g.effect = 'ALLOW' and g.status)
  select string_agg(distinct w.role_code, ', ')
    from g w
   where w.interface_code in ('ATS_SUBMISSION','ATS_OFFER','ATS_OPENING')
     and w.privilege_code in ('CREATE','UPDATE','APPROVE','FULL_ACCESS')
     and not exists (select 1 from g s where s.role_id = w.role_id and s.interface_code = 'ATS_SUBMISSION'
                                         and s.privilege_code in ('READ','FULL_ACCESS'))$q$ into v_bad;
  if v_bad is not null then
    raise exception 'FAIL: role(s) write submissions/offers/openings but cannot see rates (no ATS_SUBMISSION READ): %', v_bad;
  end if;
  raise notice 'ats_rate_visibility consistency OK';
end $$;
select 'ats_rate_visibility verify OK';
