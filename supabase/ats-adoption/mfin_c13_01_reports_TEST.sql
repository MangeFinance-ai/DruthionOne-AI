-- C13 reports — rolled-back test of fn_mfin_report_export and fn_mfin_bank_recon_report.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED (the
-- REPORT_EXPORTED audit rows it writes are rolled back with everything else).
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- For each of the seven reports (trial-balance, balance-sheet, income-statement, ar-aging, ap-aging,
-- project-margin, bank-reconciliations) STEP 1, as postgres, looks for:
--   an EXPORTER: a user of the organization who, with its JWT claims set, holds READ and DOWNLOAD
--     on the report's interface through the real oracle (admin.fn_has_interface_privilege_in_org;
--     assignments are per interface; FULL_ACCESS never includes DOWNLOAD), has no password change
--     pending, is an active app user and whose active organization is this one;
--   a READER-ONLY user (READ without DOWNLOAD), if there is one, to show export is refused.
-- STEP 2 runs, as role authenticated with those claims: the export (checking the ReportResult
-- arrays and the exportHeader: organization, title, generatedBy); for reader-only users, that
-- fn_mfin_run_report / fn_mfin_bank_recon_report works and fn_mfin_report_export is refused.
-- A report nobody can export is listed as skipped with every candidate's reason. The result
-- arrives as an exception, because the SQL Editor only shows the last statement (ROLLBACK):
--   ERROR: REPORTS TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: REPORTS TEST STOPPED (rolled back): nobody in org N can export any report. ...
--   ERROR: REPORTS TEST FAILED: <what, and what was found>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c13t.target', 'ZAPPOS', true);

create function pg_temp.c13t_reason(p_uid uuid, p_org bigint, p_code text, p_privs text[])
returns text
language plpgsql
as $$
declare v_missing text[]; v_priv text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  foreach v_priv in array p_privs loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[p_code], v_priv) then v_missing := v_missing || v_priv; end if;
  end loop;
  if v_missing is not null then
    if not exists (select 1 from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id
                   where ur.auth_user_id = p_uid and ur.organization_id = p_org and ur.status and ai.interface_code = p_code) then
      return format('no role assigned on %s', p_code);
    end if;
    return format('lacks %s on %s%s', array_to_string(v_missing, ', '), p_code,
                  case when 'DOWNLOAD' = any (v_missing) then ' (FULL_ACCESS never includes DOWNLOAD)' else '' end);
  end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  return null;
end $$;

-- STEP 1 — as postgres: the plan.
do $$
declare
  v_org bigint := case upper(btrim(current_setting('c13t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  rep record; c record; v_reason text; v_exporter uuid; v_reader uuid; v_why text; v_plan jsonb := '[]'::jsonb;
begin
  if v_org is null then raise exception 'REPORTS TEST FAILED: c13t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_report_export(text, jsonb)') is null then raise exception 'REPORTS TEST FAILED: C13 is not applied.'; end if;
  for rep in select * from (values ('trial-balance', 'MFIN_RPT_TB'), ('balance-sheet', 'MFIN_RPT_BS'), ('income-statement', 'MFIN_RPT_IS'),
                                   ('ar-aging', 'MFIN_RPT_AR'), ('ap-aging', 'MFIN_RPT_AP'), ('project-margin', 'MFIN_RPT_MARGIN'),
                                   ('bank-reconciliations', 'MFIN_ACC_BANK_RECON')) as t(key, code) loop
    v_exporter := null; v_reader := null; v_why := '';
    for c in
      select ur.auth_user_id as uid, string_agg(distinct r.role_code::text, ',') as roles
      from admin.user_role ur join admin.role r on r.role_id = ur.role_id
      join admin.application_interface ai on ai.interface_id = ur.interface_id
      where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null and ai.interface_code = rep.code
      group by ur.auth_user_id order by 1
    loop
      v_reason := pg_temp.c13t_reason(c.uid, v_org, rep.code, array['READ', 'DOWNLOAD']);
      if v_reason is null and v_exporter is null then v_exporter := c.uid;
      elsif v_reason like 'lacks DOWNLOAD%' and v_reader is null
            and pg_temp.c13t_reason(c.uid, v_org, rep.code, array['READ']) is null then v_reader := c.uid;
      end if;
      if v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end loop;
    v_plan := v_plan || jsonb_build_array(jsonb_build_object('key', rep.key, 'code', rep.code, 'exporter', v_exporter, 'readerOnly', v_reader,
                                                             'why', coalesce(nullif(v_why, ''), format('nobody in org %s has a role assigned on %s', v_org, rep.code))));
  end loop;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c13t.org', v_org::text, true);
  perform set_config('c13t.plan', v_plan::text, true);
  perform set_config('c13t.result', '[]', true);
end $$;

-- STEP 2 — as each user, under role authenticated.
set local role authenticated;
do $$
declare p jsonb; v_res jsonb; v_res2 jsonb; v_out jsonb := '[]'::jsonb; v_refusal text; v_org bigint := current_setting('c13t.org')::bigint;
begin
  for p in select * from jsonb_array_elements(current_setting('c13t.plan')::jsonb) loop
    if p->>'exporter' is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', p->>'exporter', 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', p->>'exporter', true);
      v_res := mfin.fn_mfin_report_export(p->>'key', '{}'::jsonb);
      if jsonb_typeof(v_res->'columns') <> 'array' or jsonb_typeof(v_res->'rows') <> 'array'
         or (v_res->'exportHeader'->>'organizationId')::bigint <> v_org or v_res->'exportHeader'->>'generatedBy' <> p->>'exporter'
         or coalesce(v_res->'exportHeader'->>'title', '') = '' or (v_res->'exportHeader'->>'rowCount')::int <> jsonb_array_length(v_res->'rows') then
        raise exception 'REPORTS TEST FAILED: export of % returned %.', p->>'key', v_res - 'rows';
      end if;
      -- C13b: the same export with explicit dates (checked in STEP 3).
      v_res2 := mfin.fn_mfin_report_export(p->>'key',
                  case when p->>'key' in ('trial-balance', 'balance-sheet', 'ar-aging', 'ap-aging') then '{"asOf": "2026-03-31"}'::jsonb
                       else '{"dateFrom": "2026-01-01", "dateTo": "2026-03-31"}'::jsonb end);
    end if;
    v_refusal := null;
    if p->>'readerOnly' is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', p->>'readerOnly', 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', p->>'readerOnly', true);
      if p->>'key' = 'bank-reconciliations' then perform mfin.fn_mfin_bank_recon_report('{}'::jsonb);
      else perform mfin.fn_mfin_run_report(p->>'key', '{}'::jsonb); end if;
      begin
        perform mfin.fn_mfin_report_export(p->>'key', '{}'::jsonb);
        raise exception 'REPORTS TEST FAILED: % was exported by a user without DOWNLOAD.', p->>'key';
      exception when others then
        if sqlerrm like 'REPORTS TEST FAILED%' or sqlerrm not like 'You do not have permission to export%' then
          raise exception 'REPORTS TEST FAILED: reader-only export of % failed for the wrong reason: %', p->>'key', sqlerrm;
        end if;
        v_refusal := sqlerrm;
      end;
    end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('report', p->>'key',
      'exportedBy', p->'exporter', 'columns', case when v_res is not null and p->>'exporter' is not null then jsonb_array_length(v_res->'columns') end,
      'rows', case when p->>'exporter' is not null then jsonb_array_length(v_res->'rows') end,
      'caption', case when p->>'exporter' is not null then v_res->>'caption' end,
      'exportHeader', case when p->>'exporter' is not null then v_res->'exportHeader' end,
      'explicitHeader', case when p->>'exporter' is not null then (v_res2->'exportHeader') - 'caption' end,
      'explicitCaption', case when p->>'exporter' is not null then v_res2->>'caption' end,
      'readerOnlyRefused', v_refusal,
      'skipped', case when p->>'exporter' is null then p->>'why' end));
    v_res := null; v_res2 := null;
  end loop;
  perform set_config('c13t.result', v_out::text, true);
end $$;

-- STEP 3 — report and roll back.
reset role;
do $$
declare v_res jsonb := current_setting('c13t.result')::jsonb; rp jsonb; h jsonb; x jsonb; v_bad text; d text := 'DD Mon YYYY';
begin
  if not exists (select 1 from jsonb_array_elements(v_res) r where r->>'exportedBy' is not null) then
    raise exception 'REPORTS TEST STOPPED (rolled back, nothing saved): nobody in org % can export any report (export needs a role assigned on the report''s interface with READ and DOWNLOAD). REPORT: %',
      current_setting('c13t.org'), jsonb_pretty(v_res);
  end if;

  -- C13b (L18): the period in the export header, against the report's own caption.
  for rp in select * from jsonb_array_elements(v_res) e where e->>'exportedBy' is not null loop
    h := rp->'exportHeader'; x := rp->'explicitHeader'; v_bad := null;
    if rp->>'report' in ('trial-balance', 'balance-sheet', 'ar-aging', 'ap-aging') then
      if h->>'bookCode' is null then v_bad := 'no accounting book, so the report has no period';
      elsif h->>'asOf' is null or h->>'dateFrom' is not null or h->>'dateTo' is not null then v_bad := 'default export: asOf must be set, dateFrom / dateTo null';
      elsif position(to_char((h->>'asOf')::date, d) in rp->>'caption') = 0 then v_bad := format('default asOf %s is not the caption''s date', h->>'asOf');
      elsif x->>'asOf' is distinct from '2026-03-31' or x->>'dateFrom' is not null or x->>'dateTo' is not null
            or position('31 Mar 2026' in rp->>'explicitCaption') = 0 then v_bad := 'explicit asOf 2026-03-31 did not come back in header and caption';
      end if;
    elsif rp->>'report' in ('income-statement', 'project-margin') then
      if h->>'bookCode' is null then v_bad := 'no accounting book, so the report has no period';
      elsif h->>'dateFrom' is null or h->>'dateTo' is null or h->>'asOf' is not null then v_bad := 'default export: dateFrom / dateTo must be set, asOf null';
      elsif position(to_char((h->>'dateFrom')::date, d) || ' – ' || to_char((h->>'dateTo')::date, d) in rp->>'caption') = 0 then
        v_bad := format('default period %s – %s is not the caption''s', h->>'dateFrom', h->>'dateTo');
      elsif x->>'dateFrom' is distinct from '2026-01-01' or x->>'dateTo' is distinct from '2026-03-31' or x->>'asOf' is not null
            or position('01 Jan 2026 – 31 Mar 2026' in rp->>'explicitCaption') = 0 then v_bad := 'explicit 2026-01-01 – 2026-03-31 did not come back in header and caption';
      end if;
    else  -- bank-reconciliations: the period_end filters it applied, null = unbounded
      if h->>'asOf' is not null or h->>'dateFrom' is not null or h->>'dateTo' is not null then v_bad := 'default export must carry no bound';
      elsif x->>'dateFrom' is distinct from '2026-01-01' or x->>'dateTo' is distinct from '2026-03-31' or x->>'asOf' is not null
            or position('period end 2026-01-01 to 2026-03-31' in rp->>'explicitCaption') = 0 then v_bad := 'explicit filters did not come back in header and caption';
      end if;
    end if;
    if v_bad is not null then
      raise exception 'REPORTS TEST FAILED: % export header period: %. header %, caption "%"; explicit header %, caption "%".',
        rp->>'report', v_bad, h - 'caption', rp->>'caption', x, rp->>'explicitCaption';
    end if;
  end loop;
  raise exception 'REPORTS TEST PASSED (rolled back, nothing saved): % of 7 reports exported, each header carrying the period its caption shows (C13b); the rest are listed with why they were skipped. REPORT: %',
    (select count(*) from jsonb_array_elements(v_res) r where r->>'exportedBy' is not null), jsonb_pretty(v_res);
end $$;

rollback;
