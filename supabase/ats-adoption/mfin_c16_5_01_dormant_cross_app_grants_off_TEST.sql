-- C16-5 — rolled-back test: the 369 dormant cross-application grants are off, recorded, cannot silently come back, and
-- the rollback's one-statement bypass restores exactly them.
-- Run AFTER mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED.sql, in the Supabase SQL Editor, as postgres. Everything is
-- rolled back: the last statement always raises. Read the result from the error text:
--   ERROR: C16-5 TEST PASSED (rolled back, nothing saved): ...
--   ERROR: C16-5 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C16-5 TEST FAILED: <what>
--
-- Inside one transaction that is always rolled back:
--   1. the ledger holds 369 C16-5 rows (ADMIN 367, HRADMIN 1, WFO_ADMIN 1), each grant now off, and none of these
--      three roles has an active grant production's rule refuses; their valid own-application grants are untouched;
--   2. PLATFORM_ADMINISTRATOR is not in the ledger and still holds its refused grants (option (b), deferred);
--   3. switching one recorded grant back on by a plain UPDATE is refused by the validator;
--   4. the rollback's mechanism — validator off for one UPDATE, back on — restores all 369, and leaves the trigger enabled.
-- ⚠️ Step 4 locks admin.role_interface_privilege ACCESS EXCLUSIVE until the TEST ends (well under a second): privilege
--    checks wait for that moment. Run it outside busy hours.

begin;

do $$
declare
  v_ledger int; v_off int; v_left int; v_own int; v_pa int; v_pa_in_ledger int; v_one bigint; v_msg text; v_restored int;
begin
  if to_regclass('mfin.grant_status_ledger') is null then
    raise exception 'C16-5 TEST FAILED: C16-5 is not applied (no mfin.grant_status_ledger).';
  end if;

  -- 1.
  select count(*) into v_ledger from mfin.grant_status_ledger where change_code = 'C16-5';
  if (select array[count(*) filter (where role_code = 'ADMIN'), count(*) filter (where role_code = 'HRADMIN'), count(*) filter (where role_code = 'WFO_ADMIN')]
      from mfin.grant_status_ledger where change_code = 'C16-5') <> array[367, 1, 1]::bigint[] then
    raise exception 'C16-5 TEST FAILED: the ledger does not hold ADMIN 367, HRADMIN 1, WFO_ADMIN 1 (total %).', v_ledger;
  end if;
  select count(*) into v_off from mfin.grant_status_ledger l join admin.role_interface_privilege rip using (role_interface_privilege_id)
  where l.change_code = 'C16-5' and not rip.status;
  if v_off <> 369 then raise exception 'C16-5 TEST FAILED: only % of the 369 recorded grants are off.', v_off; end if;
  select count(*) into v_left from admin.role_interface_privilege rip join admin.role ro on ro.role_id = rip.role_id
  where ro.role_code::text in ('ADMIN', 'HRADMIN', 'WFO_ADMIN') and rip.status and rip.effect = 'ALLOW'
    and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id);
  if v_left <> 0 then raise exception 'C16-5 TEST FAILED: % refused grant(s) of ADMIN / HRADMIN / WFO_ADMIN are still active.', v_left; end if;
  select count(*) into v_own from admin.role_interface_privilege rip join admin.role ro on ro.role_id = rip.role_id
  where ro.role_code::text in ('ADMIN', 'HRADMIN', 'WFO_ADMIN') and rip.status and admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id);

  -- 2.
  select count(*) into v_pa from admin.role_interface_privilege rip join admin.role ro on ro.role_id = rip.role_id
  where ro.role_code::text = 'PLATFORM_ADMINISTRATOR' and rip.status and rip.effect = 'ALLOW'
    and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id);
  select count(*) into v_pa_in_ledger from mfin.grant_status_ledger where role_code = 'PLATFORM_ADMINISTRATOR';
  if v_pa_in_ledger <> 0 then raise exception 'C16-5 TEST FAILED: % PLATFORM_ADMINISTRATOR grant(s) are in the ledger (out of scope).', v_pa_in_ledger; end if;
  if v_pa = 0 then raise exception 'C16-5 TEST FAILED: PLATFORM_ADMINISTRATOR''s grants were switched off too (out of scope).'; end if;

  -- 3.
  select role_interface_privilege_id into v_one from mfin.grant_status_ledger where change_code = 'C16-5' order by role_interface_privilege_id limit 1;
  begin
    update admin.role_interface_privilege set status = true where role_interface_privilege_id = v_one;
    raise exception 'C16-5 TEST FAILED: grant % was switched back on by a plain update.', v_one;
  exception when others then
    get stacked diagnostics v_msg = message_text;
    if v_msg like 'C16-5 TEST FAILED%' then raise; end if;
    if position('cannot be granted to role' in v_msg) = 0 then
      raise exception 'C16-5 TEST STOPPED (rolled back, nothing saved): re-activating grant % was refused, but not by the validator: %', v_one, v_msg;
    end if;
  end;

  -- 4.
  lock table admin.role_interface_privilege in access exclusive mode;
  alter table admin.role_interface_privilege disable trigger trg_validate_role_interface_privilege;
  update admin.role_interface_privilege rip set status = l.prior_status
  from mfin.grant_status_ledger l where l.change_code = 'C16-5' and l.role_interface_privilege_id = rip.role_interface_privilege_id;
  alter table admin.role_interface_privilege enable trigger trg_validate_role_interface_privilege;
  select count(*) into v_restored from mfin.grant_status_ledger l join admin.role_interface_privilege rip using (role_interface_privilege_id)
  where l.change_code = 'C16-5' and rip.status = l.prior_status;
  if v_restored <> 369 then raise exception 'C16-5 TEST FAILED: the rollback mechanism restored % of 369.', v_restored; end if;
  if not exists (select 1 from pg_trigger where tgrelid = 'admin.role_interface_privilege'::regclass
                 and tgname = 'trg_validate_role_interface_privilege' and tgenabled = 'O') then
    raise exception 'C16-5 TEST FAILED: the validator trigger is not enabled after the rollback mechanism.';
  end if;

  raise exception 'C16-5 TEST PASSED (rolled back, nothing saved): 369 grants off and recorded (ADMIN 367, HRADMIN 1, WFO_ADMIN 1); these roles keep % valid own-application grant(s); PLATFORM_ADMINISTRATOR untouched with % refused grant(s) still active (deferred); a plain re-activation of grant % was refused by the validator; the rollback mechanism restored all 369 and re-enabled the validator.',
    v_own, v_pa, v_one;
end $$;

rollback;
