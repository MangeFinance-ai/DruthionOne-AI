-- Rollback for mfin_c16_4_01_missing_integrity_rules_PROPOSED.sql: drops the three rules it added.
-- Changes no data and no function. Production returns to its state before C16-4 (none of the three).
begin;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'admin.role_interface_privilege'::regclass
                 and conname = 'role_interface_privilege_role_interface_privilege_key')
     and to_regclass('mfin.ar_invoice_line_number_uq') is null and to_regclass('mfin.ap_invoice_line_number_uq') is null
     and not exists (select 1 from pg_constraint where conrelid = 'mfin.account'::regclass and conname = 'account_posting_semantics_chk') then
    raise exception 'C16-4 rollback refused: C16-4 does not look applied. Nothing was changed.';
  end if;
end $$;

alter table admin.role_interface_privilege drop constraint if exists role_interface_privilege_role_interface_privilege_key;
drop index if exists mfin.ar_invoice_line_number_uq;
drop index if exists mfin.ap_invoice_line_number_uq;
alter table mfin.account drop constraint if exists account_posting_semantics_chk;

do $$
begin
  if exists (select 1 from pg_constraint where conname in ('role_interface_privilege_role_interface_privilege_key', 'account_posting_semantics_chk')
             and conrelid in ('admin.role_interface_privilege'::regclass, 'mfin.account'::regclass))
     or to_regclass('mfin.ar_invoice_line_number_uq') is not null or to_regclass('mfin.ap_invoice_line_number_uq') is not null then
    raise exception 'C16-4 rollback incomplete.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
