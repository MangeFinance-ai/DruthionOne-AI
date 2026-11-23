-- Rollback for mfin_c11_01_matching_engine_PROPOSED.sql
--
-- Removes C11's five functions and restores C7's fn_mfin_guard_recon_match_alignment
-- byte-for-byte (md5(prosrc) 422a42a2b592463472d8c4e8c064a435).
--
-- ⚠️ IT DOES NOT DELETE RECONCILIATION DATA. Reconciliations, matches and events that
-- C11's functions created stay: they are business records, and C7 makes events (and
-- CONFIRMED matches) immutable anyway. They remain readable and unchanged; only the
-- functions that create them go away.
--
-- ⚠️ REFUSES if any match references a carried-forward statement line (a line on an
-- earlier statement than its reconciliation's). C7's original trigger forbids those, so
-- restoring it would leave rows that the very next update to them would reject.
--
-- No new table is created or dropped here; if the SQL Editor offers "Run and enable RLS",
-- choose "Run without RLS".
begin;

do $$
declare v_md5 text; v_count int;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_recon_match_alignment';
  if v_md5 is distinct from '25a939b0d98191a586dfe4f2eb9558b6' then
    raise exception 'C11 rollback refused: the live fn_mfin_guard_recon_match_alignment body (md5 %) is not C11''s (25a939b0d98191a586dfe4f2eb9558b6). Nothing was changed.', v_md5;
  end if;
  select count(*) into v_count
  from mfin.bank_reconciliation_match m
  join mfin.bank_reconciliation r on r.id = m.reconciliation_id
  join mfin.bank_statement_line bsl on bsl.id = m.statement_line_id
  where bsl.statement_id <> r.statement_id;
  if v_count > 0 then
    raise exception 'C11 rollback refused: % match row(s) reference carried-forward statement lines, which C7''s trigger does not allow. Nothing was changed.', v_count;
  end if;
end $$;

create or replace function mfin.fn_mfin_guard_recon_match_alignment()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_recon mfin.bank_reconciliation;
begin
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then
    raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  new.organization_id := v_recon.organization_id;

  perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'bank statement line', new.statement_line_id);
  if not exists (
    select 1 from mfin.bank_statement_line bsl
    where bsl.id = new.statement_line_id and bsl.statement_id = v_recon.statement_id
  ) then
    raise exception 'That statement line does not belong to this reconciliation''s statement.' using errcode = '42501';
  end if;

  if new.gl_line_id is not null then
    perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'journal entry line', new.gl_line_id);
    if not exists (
      select 1 from mfin.journal_entry_line jel
      join mfin.journal_entry je on je.id = jel.journal_entry_id
      where jel.id = new.gl_line_id and je.organization_id = v_recon.organization_id and je.accounting_book_id = v_recon.accounting_book_id
    ) then
      raise exception 'That GL line does not belong to this reconciliation''s organization/book.' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$function$;

drop function if exists mfin.fn_mfin_bank_recon_start(uuid, uuid, date, text);
drop function if exists mfin.fn_mfin_bank_recon_auto_match(uuid);
drop function if exists mfin.fn_mfin_bank_recon_summary(uuid);
drop function if exists mfin.fn_mfin_recon_ref_tokens(text);
drop function if exists mfin.fn_mfin_recon_words(text);

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_recon_match_alignment';
  if v_md5 is distinct from '422a42a2b592463472d8c4e8c064a435' then
    raise exception 'Rollback incomplete: trigger function body md5 is %, expected C7''s 422a42a2b592463472d8c4e8c064a435.', v_md5;
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
             and p.proname in ('fn_mfin_bank_recon_start', 'fn_mfin_bank_recon_auto_match', 'fn_mfin_bank_recon_summary',
                               'fn_mfin_recon_ref_tokens', 'fn_mfin_recon_words')) then
    raise exception 'Rollback incomplete: a C11 function remains.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
