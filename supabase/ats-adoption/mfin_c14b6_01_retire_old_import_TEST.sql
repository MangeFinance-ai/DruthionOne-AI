-- C14b-6 — rolled-back test: the old import path is closed to clients and the staged path still works.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-6 must be applied (clients cannot execute fn_mfin_import_run). An IMPORTER with IMPORT on
-- MFIN_ADM_IMPORT and MFIN_MI_CUSTOMER (an OWNER or ACCOUNTANT first, else an MFIN_ADMIN, and the message says which was
-- skipped and why).
-- STEP 2, as the importer: fn_mfin_import_run (dry run) refused; fn_mfin_post_opening_balances refused; a one-row customer
-- import through fn_mfin_import_stage + fn_mfin_import_commit is COMMITTED.
--   ERROR: C14b-6 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-6 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-6 TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b6t.target', 'ZAPPOS', true);

create function pg_temp.c14b6t_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v_missing text[]; c text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  foreach c in array array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'IMPORT') then v_missing := v_missing || ('IMPORT on ' || c); end if;
  end loop;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b6t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text; v_why text := ''; v_admin_why text := '';
begin
  if v_org is null then raise exception 'C14b-6 TEST FAILED: c14b6t.target must be ZAPPOS or AMAZON.'; end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'C14b-6 TEST FAILED: C14b-6 is not applied (authenticated can still execute fn_mfin_import_run).';
  end if;
  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b6t_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b6t.preferred', (v_user is not null)::text, true);
  perform set_config('c14b6t.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-6 TEST STOPPED (rolled back, nothing saved): nobody in org % can import customers. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b6t.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b6t.user', v_user::text, true);
  perform set_config('c14b6t.roles', v_roles, true);
  perform set_config('c14b6t.tag', 'C14B6-' || upper(left(md5(random()::text), 5)), true);
end $$;

set local role authenticated;
do $$
declare t text := current_setting('c14b6t.tag'); s jsonb; r jsonb; v_refused jsonb := '{}'::jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b6t.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b6t.user'), true);
  begin
    perform mfin.fn_mfin_import_run('customer', 'c14b6-test.csv', jsonb_build_array(jsonb_build_object('code', t || '-O', 'name', 'Old path')), true);
    raise exception 'C14b-6 TEST FAILED: a client called fn_mfin_import_run.';
  exception when insufficient_privilege then v_refused := v_refused || jsonb_build_object('fn_mfin_import_run', sqlerrm);
  end;
  begin
    perform mfin.fn_mfin_post_opening_balances('{}'::jsonb);
    raise exception 'C14b-6 TEST FAILED: a client called fn_mfin_post_opening_balances.';
  exception when insufficient_privilege then v_refused := v_refused || jsonb_build_object('fn_mfin_post_opening_balances', sqlerrm);
  end;
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', 'C14b-6 customer'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-6 TEST FAILED: the staged path did not commit: % / %.', s, r; end if;
  raise exception 'C14b-6 TEST PASSED (rolled back, nothing saved): as % (%): fn_mfin_import_run and fn_mfin_post_opening_balances refused to the client; a customer import through the staged path committed.% REPORT: %',
    current_setting('c14b6t.user'), current_setting('c14b6t.roles'),
    case when current_setting('c14b6t.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b6t.why') end,
    jsonb_pretty(v_refused || jsonb_build_object('stagedJob', s->'jobId'));
end $$;

rollback;
