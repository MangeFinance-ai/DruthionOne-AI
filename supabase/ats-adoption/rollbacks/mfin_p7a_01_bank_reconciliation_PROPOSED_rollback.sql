-- Rollback for mfin_p7a_01_bank_reconciliation_PROPOSED.sql
begin;

-- PART 0 — restore fn_mfin_assert_tenant_fk to its pre-P7A body (drops the
-- 'bank statement line' / 'journal entry line' branches added by the
-- forward file; every other branch, comment and the fail-closed else are
-- carried forward unchanged, matching the live function as read before
-- this file was written).
create or replace function mfin.fn_mfin_assert_tenant_fk(p_organization_id bigint, p_entity text, p_id uuid)
returns void
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_owner bigint;
begin
  if p_id is null then
    raise exception '% is required.', p_entity using errcode = 'null_value_not_allowed';
  end if;

  case p_entity
    when 'legal entity'     then select organization_id into v_owner from mfin.legal_entity      where id = p_id;
    when 'customer'         then select organization_id into v_owner from mfin.customer          where id = p_id;
    when 'vendor'           then select organization_id into v_owner from mfin.vendor            where id = p_id;
    when 'accounting book'  then select organization_id into v_owner from mfin.accounting_book   where id = p_id;
    when 'payment term'     then select organization_id into v_owner from mfin.payment_term      where id = p_id;
    when 'project'          then select organization_id into v_owner from mfin.project           where id = p_id;
    when 'accounting period' then
      select mfin.fn_mfin_org_of_fiscal_year(ap.fiscal_year_id) into v_owner
      from mfin.accounting_period ap where ap.id = p_id;
    when 'account' then
      select mfin.fn_mfin_org_of_chart_of_accounts(a.chart_of_accounts_id) into v_owner
      from mfin.account a where a.id = p_id;
    else raise exception 'Internal: no tenant rule defined for entity kind %.', p_entity;
  end case;

  if v_owner is null then
    raise exception 'The selected % does not exist.', p_entity using errcode = 'foreign_key_violation';
  end if;
  if v_owner <> p_organization_id then
    raise exception 'The selected % belongs to a different organization.', p_entity
      using errcode = 'insufficient_privilege';
  end if;
end $function$;

-- PART 12 — unregister the interface.
delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ACC_BANK_RECON';
delete from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON';

-- PART 11 — restore bank_statement/bank_statement_line policies to {public} (G4 undo),
-- using each policy's exact live USING expression (read from pg_get_expr(polqual,
-- polrelid) before the forward file ran), not a guessed simplification.
drop policy if exists mfin_active_organization_only on mfin.bank_statement;
create policy mfin_active_organization_only on mfin.bank_statement
  as restrictive for all to public using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement;
create policy must_change_password_guard on mfin.bank_statement
  as restrictive for all to public using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_select on mfin.bank_statement;
create policy mfin_bank_statement_select on mfin.bank_statement
  as permissive for select to public using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

drop policy if exists mfin_active_organization_only on mfin.bank_statement_line;
create policy mfin_active_organization_only on mfin.bank_statement_line
  as restrictive for all to public using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement_line;
create policy must_change_password_guard on mfin.bank_statement_line
  as restrictive for all to public using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_line_select on mfin.bank_statement_line;
create policy mfin_bank_statement_line_select on mfin.bank_statement_line
  as permissive for select to public using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

-- PART 8 — bank_statement/bank_statement_line lock triggers.
drop trigger if exists trg_mfin_guard_bank_statement_line_locked on mfin.bank_statement_line;
drop trigger if exists trg_mfin_guard_bank_statement_locked on mfin.bank_statement;
drop function if exists mfin.fn_mfin_guard_bank_statement_locked();

-- PART 10/9 — balance function and view.
drop function if exists mfin.fn_mfin_bank_gl_balance(uuid, uuid, date);
drop view if exists mfin.v_bank_gl_line;

-- PART 8/7/6/5/4/3 — new tables, their triggers and functions (CASCADE via explicit drops).
drop trigger if exists trg_mfin_guard_recon_event_immutable on mfin.bank_reconciliation_event;
drop function if exists mfin.fn_mfin_guard_recon_event_immutable();
drop trigger if exists trg_mfin_guard_recon_event_org on mfin.bank_reconciliation_event;
drop function if exists mfin.fn_mfin_guard_recon_event_org();
drop table if exists mfin.bank_reconciliation_event;

drop trigger if exists trg_mfin_guard_recon_adjustment_immutable on mfin.bank_reconciliation_adjustment;
drop function if exists mfin.fn_mfin_guard_recon_adjustment_immutable();
drop trigger if exists trg_mfin_guard_recon_adjustment_alignment on mfin.bank_reconciliation_adjustment;
drop function if exists mfin.fn_mfin_guard_recon_adjustment_alignment();
drop table if exists mfin.bank_reconciliation_adjustment;

drop trigger if exists trg_mfin_guard_recon_match_immutable on mfin.bank_reconciliation_match;
drop function if exists mfin.fn_mfin_guard_recon_match_immutable();
drop trigger if exists trg_mfin_guard_recon_match_alignment on mfin.bank_reconciliation_match;
drop function if exists mfin.fn_mfin_guard_recon_match_alignment();
drop table if exists mfin.bank_reconciliation_match;

drop trigger if exists trg_mfin_guard_bank_reconciliation_immutable on mfin.bank_reconciliation;
drop function if exists mfin.fn_mfin_guard_bank_reconciliation_immutable();
drop table if exists mfin.bank_reconciliation;

-- PART 2 — bank_statement new columns.
drop index if exists mfin.uq_mfin_bank_statement_account_file_hash;
alter table mfin.bank_statement
  drop column if exists source_file_sha256,
  drop column if exists import_job_id;

notify pgrst, 'reload schema';

commit;
