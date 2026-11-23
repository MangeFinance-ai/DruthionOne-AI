-- go-live 01 — rolled-back test: every MFIN_ADMIN holder in the go-live organizations now has the eight screens, through
-- rows the platform's rules accept, and nothing outside the scope moved.
-- Run AFTER mfin_golive_01_admin_screens_PROPOSED.sql, in the Supabase SQL Editor, as postgres. Everything is rolled back:
-- the last statement always raises. Read the result from the error text:
--   ERROR: go-live 01 TEST PASSED (rolled back, nothing saved): ...
--   ERROR: go-live 01 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: go-live 01 TEST FAILED: <what>
--
-- Inside one transaction that is always rolled back:
--   1. every recorded row exists, is active, names MFIN_ADMIN, a go-live organization and one of the eight screens, and
--      fn_is_valid_user_role_assignment accepts it today;
--   2. no MFIN_ADMIN holder in 178 / 179 / 180 / 181 / 220 is missing any of the eight;
--   3. nothing recorded for 221 or 224 (their holders are reported, untouched);
--   4. effective access, AS EACH USER (claims set, never as bare postgres): for every recorded user whose session is usable
--      and whose active organization is that one, admin.fn_has_interface_privilege_in_org(org, screen, 'READ') is true
--      for each screen added; others are listed as not exercised, with why.

begin;

do $$
declare
  v_n int; v_bad int; v_missing int; v_other text; c record; s record; v_checked int := 0; v_skipped text := '';
  v_codes text[] := array['MFIN_ACC_BANK_RECON', 'MFIN_ACC_BANK_STATEMENT', 'MFIN_ACC_TRANSFER', 'MFIN_ADM_BANK_ACCOUNT',
                          'MFIN_ADM_SETUP', 'MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT', 'MFIN_MI_RECURRING_INVOICE'];
begin
  if to_regclass('mfin.user_role_assignment_ledger') is null then
    raise exception 'go-live 01 TEST FAILED: go-live 01 is not applied (no mfin.user_role_assignment_ledger).';
  end if;

  -- 1.
  select count(*) into v_n from mfin.user_role_assignment_ledger where change_code = 'GOLIVE-01';
  select count(*) into v_bad from mfin.user_role_assignment_ledger l left join admin.user_role ur using (user_role_id)
  left join admin.role r on r.role_id = l.role_id
  where l.change_code = 'GOLIVE-01'
    and (ur.user_role_id is null or not ur.status or r.role_code::text is distinct from 'MFIN_ADMIN'
         or l.organization_id not in (178, 179, 180, 181, 220) or not (l.interface_code = any (v_codes))
         or not admin.fn_is_valid_user_role_assignment(ur.auth_user_id, ur.role_id, ur.organization_id, ur.application_id, ur.module_id, ur.interface_id));
  if v_bad <> 0 then raise exception 'go-live 01 TEST FAILED: % of % recorded row(s) are missing, inactive, out of scope, or no longer valid.', v_bad, v_n; end if;

  -- 2.
  select count(*) into v_missing
  from (select distinct ur.auth_user_id, ur.organization_id from admin.user_role ur join admin.role r on r.role_id = ur.role_id
        where r.role_code::text = 'MFIN_ADMIN' and ur.status and ur.organization_id in (178, 179, 180, 181, 220)) h
  cross join unnest(v_codes) code
  where not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                    join admin.application_interface ai on ai.interface_id = ur.interface_id
                    where ur.auth_user_id = h.auth_user_id and ur.organization_id = h.organization_id
                      and r.role_code::text = 'MFIN_ADMIN' and ai.interface_code::text = code and ur.status);
  if v_missing <> 0 then raise exception 'go-live 01 TEST FAILED: % (holder, screen) pair(s) in the go-live organizations are still missing.', v_missing; end if;

  -- 3.
  if exists (select 1 from mfin.user_role_assignment_ledger where organization_id in (221, 224)) then
    raise exception 'go-live 01 TEST FAILED: rows were added in 221 or 224.';
  end if;
  select coalesce(string_agg(format('%s: %s holder(s)', organization_id, n), ', '), 'no MFIN_ADMIN holders') into v_other
  from (select ur.organization_id, count(distinct ur.auth_user_id) n from admin.user_role ur join admin.role r on r.role_id = ur.role_id
        where r.role_code::text = 'MFIN_ADMIN' and ur.status and ur.organization_id in (221, 224) group by 1) x;

  -- 4. As each user.
  for c in select distinct auth_user_id, organization_id from mfin.user_role_assignment_ledger where change_code = 'GOLIVE-01' order by 2, 1 loop
    perform set_config('request.jwt.claims', json_build_object('sub', c.auth_user_id, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', c.auth_user_id::text, true);
    if not admin.fn_session_account_usable() then
      v_skipped := v_skipped || format('%s in %s: account not usable; ', c.auth_user_id, c.organization_id); continue;
    elsif admin.fn_session_must_change_password() is true then
      v_skipped := v_skipped || format('%s in %s: password change pending; ', c.auth_user_id, c.organization_id); continue;
    elsif admin.fn_caller_organization_id() is distinct from c.organization_id then
      v_skipped := v_skipped || format('%s in %s: active organization is %s; ', c.auth_user_id, c.organization_id,
                                       coalesce(admin.fn_caller_organization_id()::text, 'none')); continue;
    end if;
    for s in select interface_code from mfin.user_role_assignment_ledger
             where change_code = 'GOLIVE-01' and auth_user_id = c.auth_user_id and organization_id = c.organization_id loop
      if not admin.fn_has_interface_privilege_in_org(c.organization_id, array[s.interface_code], 'READ') then
        raise exception 'go-live 01 TEST FAILED: % in org % was assigned % but has no READ on it.', c.auth_user_id, c.organization_id, s.interface_code;
      end if;
      v_checked := v_checked + 1;
    end loop;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);

  raise exception 'go-live 01 TEST PASSED (rolled back, nothing saved): % row(s) added and valid; no MFIN_ADMIN holder in 178/179/180/181/220 misses any of the eight; nothing in 221/224 (%); READ confirmed as the user on % assignment(s). Not exercised: %',
    v_n, v_other, v_checked, coalesce(nullif(v_skipped, ''), 'none.');
end $$;

rollback;
