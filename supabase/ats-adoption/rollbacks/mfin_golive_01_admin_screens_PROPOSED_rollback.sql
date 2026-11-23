-- Rollback for mfin_golive_01_admin_screens_PROPOSED.sql: deletes exactly the user_role rows it inserted (by user_role_id,
-- from its ledger), then drops the ledger. Changes no other row and no grant.
-- ⚠️ It refuses if any recorded row is gone or no longer names the same user / organization / role / screen — someone
--    has changed it since; compare with VERIFY query 1 first. A recorded row deactivated since is still removed.
begin;

lock table admin.user_role in share row exclusive mode;

do $$
declare v_n int; v_bad int;
begin
  if to_regclass('mfin.user_role_assignment_ledger') is null then
    raise exception 'go-live 01 rollback refused: go-live 01 does not look applied (no mfin.user_role_assignment_ledger). Nothing was changed.';
  end if;
  if exists (select 1 from mfin.user_role_assignment_ledger where change_code <> 'GOLIVE-01') then
    raise exception 'go-live 01 rollback refused: the ledger also records other changes. Nothing was changed.';
  end if;
  select count(*) into v_n from mfin.user_role_assignment_ledger;
  select count(*) into v_bad from mfin.user_role_assignment_ledger l left join admin.user_role ur using (user_role_id)
  where ur.user_role_id is null or ur.auth_user_id <> l.auth_user_id or ur.organization_id <> l.organization_id
     or ur.role_id <> l.role_id or ur.interface_id <> l.interface_id;
  if v_bad <> 0 then
    raise exception 'go-live 01 rollback refused: % of % recorded row(s) are gone or changed. Nothing was changed.', v_bad, v_n;
  end if;
  perform set_config('golive01.n', v_n::text, true);
end $$;

delete from admin.user_role ur using mfin.user_role_assignment_ledger l
where l.change_code = 'GOLIVE-01' and ur.user_role_id = l.user_role_id;

do $$
begin
  if exists (select 1 from admin.user_role ur join mfin.user_role_assignment_ledger l using (user_role_id)) then
    raise exception 'go-live 01 rollback incomplete: recorded rows remain.';
  end if;
  raise notice 'go-live 01 rolled back: % user_role row(s) removed.', current_setting('golive01.n');
end $$;

drop table mfin.user_role_assignment_ledger;

notify pgrst, 'reload schema';

commit;
