-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK of 20260930234000_mfin_import
-- ═══════════════════════════════════════════════════════════════════════════════
-- · The import RPC and its helpers are dropped: nothing can import any more.
-- · The page is DEACTIVATED, not deleted, and its grants and user assignments
--   are set inactive — the same rule as 20260925100000's rollback: interface
--   rows are referenced by grant history, and a re-registration must find the
--   same interface_id. Re-applying 234000 re-activates them.
-- · History (mfin.import_job / import_row) is KEPT when it has rows — it is the
--   audit trail of records that still exist — and dropped only when empty.
-- · Records created by imports are NOT removed. They are ordinary customers,
--   vendors, projects and accounts, possibly already invoiced against.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;

do $pre$ begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
end $pre$;

drop function if exists mfin.fn_mfin_import_run(text, text, jsonb, boolean);
drop function if exists mfin.fn_mfin_import_issue(text, text, text);
drop function if exists mfin.fn_mfin_import_bool(text);
drop function if exists mfin.fn_mfin_import_field_spec(text);

update admin.role_interface_privilege rip set status = false
from admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT';
update admin.user_role ur set status = false
from admin.application_interface ai
where ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT';
update admin.application_interface set status = false, is_navigable = false where interface_code = 'MFIN_ADM_IMPORT';

do $hist$
begin
  if to_regclass('mfin.import_job') is not null then
    if exists (select 1 from mfin.import_job) then
      raise notice 'ROLLBACK NOTE: % import job(s) kept as history (mfin.import_job / import_row).',
        (select count(*) from mfin.import_job);
    else
      drop table if exists mfin.import_row;
      drop table if exists mfin.import_job;
    end if;
  end if;
end $hist$;

do $post$ begin
  if to_regprocedure('mfin.fn_mfin_import_run(text,text,jsonb,boolean)') is not null then
    raise exception 'ROLLBACK POST FAILED: the import RPC remains.';
  end if;
  raise notice 'ROLLBACK COMPLETE.';
end $post$;

commit;
