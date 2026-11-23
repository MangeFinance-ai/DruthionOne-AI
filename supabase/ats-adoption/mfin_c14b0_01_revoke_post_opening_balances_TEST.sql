-- C14b-0 — rolled-back test: a real user who holds CREATE on MFIN_ADM_PERIOD can no longer call fn_mfin_post_opening_balances.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-0 must be applied. Finds a user who holds CREATE on MFIN_ADM_PERIOD (the privilege the
-- live function checks) and is an active app user with this organization active and no password change pending:
-- an OWNER or CONTROLLER first; else an MFIN_ADMIN, and the PASSED message says the OWNER/CONTROLLER case was not
-- exercised and why. Nobody = STOPPED.
-- STEP 2, as that user: the call is refused with "permission denied for function", before the function runs.
-- STEP 3, as postgres: no opening-balance journal was written.
--   ERROR: C14b-0 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-0 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-0 TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b0t.target', 'ZAPPOS', true);

create function pg_temp.c14b0t_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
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
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ADM_PERIOD'], 'CREATE') then return 'lacks CREATE on MFIN_ADM_PERIOD'; end if;
  return null;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b0t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text; v_why text := ''; v_admin_why text := '';
begin
  if v_org is null then raise exception 'C14b-0 TEST FAILED: c14b0t.target must be ZAPPOS or AMAZON.'; end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then
    raise exception 'C14b-0 TEST FAILED: C14b-0 is not applied (authenticated can execute fn_mfin_post_opening_balances).';
  end if;
  for c in
    select ur.auth_user_id as uid, string_agg(distinct r.role_code::text, ',' order by r.role_code::text) as roles,
           bool_or(r.role_code::text in ('OWNER', 'CONTROLLER')) as preferred, bool_or(r.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b0t_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles;
      elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles;
      elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b0t.preferred', (v_user is not null)::text, true);
  perform set_config('c14b0t.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or CONTROLLER role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-0 TEST STOPPED (rolled back, nothing saved): nobody in org % holds CREATE on MFIN_ADM_PERIOD with a usable session. OWNER/CONTROLLER: %. MFIN_ADMIN: %',
      v_org, current_setting('c14b0t.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b0t.org', v_org::text, true);
  perform set_config('c14b0t.user', v_user::text, true);
  perform set_config('c14b0t.roles', v_roles, true);
  perform set_config('c14b0t.ob', (select count(*) from mfin.journal_entry where source_document_type = 'OPENING_BALANCE')::text, true);
end $$;

set local role authenticated;
do $$
declare v_msg text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b0t.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b0t.user'), true);
  begin
    perform mfin.fn_mfin_post_opening_balances('{"asOfDate": "2000-01-01", "lines": []}'::jsonb);
    raise exception 'C14b-0 TEST FAILED: the call was not refused.';
  exception when others then
    if sqlerrm like 'C14b-0 TEST FAILED%' or sqlerrm not like 'permission denied for function%' then
      raise exception 'C14b-0 TEST FAILED: refused for the wrong reason (the function ran?): %', sqlerrm;
    end if;
    v_msg := sqlerrm;
  end;
  perform set_config('c14b0t.refusal', v_msg, true);
end $$;

reset role;
do $$
begin
  if (select count(*) from mfin.journal_entry where source_document_type = 'OPENING_BALANCE')::text <> current_setting('c14b0t.ob') then
    raise exception 'C14b-0 TEST FAILED: an opening-balance journal was written.';
  end if;
  raise exception 'C14b-0 TEST PASSED (rolled back, nothing saved): % (%), who holds CREATE on MFIN_ADM_PERIOD, was refused: "%".% REPORT: {}',
    current_setting('c14b0t.user'), current_setting('c14b0t.roles'), current_setting('c14b0t.refusal'),
    case when current_setting('c14b0t.preferred')::boolean then '' else ' OWNER/CONTROLLER not exercised: ' || current_setting('c14b0t.why') end;
end $$;

rollback;
