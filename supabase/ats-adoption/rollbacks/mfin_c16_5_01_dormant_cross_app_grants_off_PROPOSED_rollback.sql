-- Rollback for mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED.sql: switches exactly the 369 recorded grants back
-- on (their prior status and effect), then drops the ledger. Changes no other row.
--
-- ⚠️ THE VALIDATOR IS BYPASSED FOR ONE STATEMENT. Re-activating these grants is an ACTIVE ALLOW write, which
--    trg_validate_role_interface_privilege refuses for exactly these rows (that is why they were switched off). So the
--    trigger is disabled immediately before the one UPDATE and enabled immediately after it (owner's approval,
--    2026-10-25). The table is locked ACCESS EXCLUSIVE first, so no other session writes — or reads — while the trigger
--    is off; for that moment privilege checks wait. ALTER TABLE is transactional: if anything fails, the trigger state
--    rolls back with it. Run as postgres (SQL Editor).
begin;

lock table admin.role_interface_privilege in access exclusive mode;

do $$
declare v_ledger int; v_bad int;
begin
  if to_regclass('mfin.grant_status_ledger') is null then
    raise exception 'C16-5 rollback refused: C16-5 does not look applied (no mfin.grant_status_ledger). Nothing was changed.';
  end if;
  select count(*) into v_ledger from mfin.grant_status_ledger where change_code = 'C16-5';
  -- Every recorded row must still exist, unchanged except for being off.
  select count(*) into v_bad from mfin.grant_status_ledger l
  left join admin.role_interface_privilege rip on rip.role_interface_privilege_id = l.role_interface_privilege_id
  where l.change_code = 'C16-5'
    and (rip.role_interface_privilege_id is null or rip.status or rip.role_id <> l.role_id or rip.interface_id <> l.interface_id
         or rip.privilege_id <> l.privilege_id or rip.effect::text <> l.prior_effect);
  if v_ledger <> 369 or v_bad <> 0 then
    raise exception 'C16-5 rollback refused: ledger % row(s) (expected 369), % no longer as C16-5 left them. Nothing was changed.', v_ledger, v_bad;
  end if;
  if exists (select 1 from mfin.grant_status_ledger where change_code <> 'C16-5') then
    raise exception 'C16-5 rollback refused: the ledger also records other changes. Nothing was changed.';
  end if;
end $$;

alter table admin.role_interface_privilege disable trigger trg_validate_role_interface_privilege;
update admin.role_interface_privilege rip set status = l.prior_status
from mfin.grant_status_ledger l
where l.change_code = 'C16-5' and l.role_interface_privilege_id = rip.role_interface_privilege_id;
alter table admin.role_interface_privilege enable trigger trg_validate_role_interface_privilege;

do $$
begin
  if not exists (select 1 from pg_trigger where tgrelid = 'admin.role_interface_privilege'::regclass
                 and tgname = 'trg_validate_role_interface_privilege' and tgenabled = 'O') then
    raise exception 'C16-5 rollback: the validator trigger is not enabled again.';
  end if;
  if (select count(*) from mfin.grant_status_ledger l join admin.role_interface_privilege rip using (role_interface_privilege_id)
      where l.change_code = 'C16-5' and rip.status = l.prior_status) <> 369 then
    raise exception 'C16-5 rollback incomplete: not all 369 grants were restored.';
  end if;
end $$;

drop table mfin.grant_status_ledger;

notify pgrst, 'reload schema';

commit;
