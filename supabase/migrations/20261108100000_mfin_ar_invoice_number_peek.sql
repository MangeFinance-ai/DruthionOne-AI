-- Druthion One / MFin v2 Sprint 2, step 1 — a read-only PEEK at the next customer-invoice number.
-- Forward-only. Rollback: supabase/rollbacks/20261108100000_mfin_ar_invoice_number_peek_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only; no database was available to run it (docs/mfin-v2/GAPS.md G1).
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
--
-- WHAT. mfin.fn_mfin_peek_ar_invoice_number(entity, accounting period) returns the number the existing mechanism WOULD
-- issue next, without issuing it: it reads mfin.document_sequence (the same row, the same four-part key) and assembles the
-- number exactly as mfin.fn_mfin_issue_document_number does, but never UPDATEs next_number. No new table, no new sequence.
--
-- WHY THE ASSEMBLY IS REPEATED. The applied issue function (20260914100000) is not edited: an applied migration is
-- immutable and rewriting a live function risks drift. The two must stay in step; the SQL test
-- supabase/tests/mfin_sprint2_number_peek_test.sql issues a number and asserts it equals what the peek just returned.
--
-- WHY A PERIOD, NOT A DATE. The sequence belongs to a FISCAL YEAR, and the create function takes the fiscal year from the
-- invoice's accounting period (fn_mfin_create_ar_invoice_core). The form already holds that period, so the peek takes it.
--
-- IT IS A PREDICTION, NOT A RESERVATION. Another invoice created before this one is saved takes the number first; the save
-- then issues the next one. The form says so in words (it compares the number it showed with the one it got).
--
-- Returns jsonb {"number": text|null, "problem": text|null}. A missing, inactive or unsupported sequence is a PROBLEM the
-- screen can show, not an exception: the real create refuses with the same wording.

begin;

create or replace function mfin.fn_mfin_peek_ar_invoice_number(p_legal_entity_id uuid, p_accounting_period_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_fy uuid;
  v_prefix text; v_suffix text; v_pad int; v_reset text; v_status text; v_next int; v_found boolean;
  v_body text; v_parts text[] := array[]::text[]; v_number text; v_start date;
begin
  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- The same grant the create needs: only someone who can create an invoice is shown the next number.
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MI_INVOICE'], 'CREATE') then
    raise exception 'You do not have permission to create customer invoices in this organization.'
      using errcode = 'insufficient_privilege';
  end if;
  -- A legal entity or period of another organization is NOT_FOUND, exactly as in the create.
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'legal entity', p_legal_entity_id);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting period', p_accounting_period_id);

  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = p_accounting_period_id;
  if v_fy is null then
    return jsonb_build_object('number', null, 'problem', 'The selected accounting period has no fiscal year.');
  end if;

  -- The issue function's own lookup: EXACT match on all four, no fallback to another series.
  select true, ds.prefix, ds.suffix, ds.padding_length, ds.reset_frequency, ds.status, ds.next_number
    into v_found, v_prefix, v_suffix, v_pad, v_reset, v_status, v_next
  from mfin.document_sequence ds
  where ds.organization_id = v_org
    and ds.legal_entity_id = p_legal_entity_id
    and ds.document_type_code = 'AR_INVOICE'
    and ds.fiscal_year_id = v_fy;
  if v_found is not true then
    return jsonb_build_object('number', null, 'problem',
      'No AR_INVOICE numbering sequence is configured for this legal entity and fiscal year. An administrator must create one on the Document Numbering screen before invoices can be raised.');
  end if;
  if coalesce(v_status, '') <> 'ACTIVE' then
    return jsonb_build_object('number', null, 'problem', 'The AR_INVOICE numbering sequence for this legal entity is not active.');
  end if;
  v_reset := upper(btrim(coalesce(v_reset, '')));
  if v_reset not in ('YEARLY', 'NEVER') then
    return jsonb_build_object('number', null, 'problem',
      format('Numbering reset frequency %s is not supported by this release (only YEARLY and NEVER).', coalesce(nullif(v_reset, ''), '<null>')));
  end if;

  -- Assembly: prefix-[year-]padded number, then the suffix. Identical to fn_mfin_issue_document_number.
  v_body := lpad(v_next::text, greatest(coalesce(v_pad, 0), 0), '0');
  if v_prefix is not null and btrim(v_prefix) <> '' then v_parts := v_parts || btrim(v_prefix); end if;
  if v_reset = 'YEARLY' then
    select fy.start_date into v_start from mfin.fiscal_year fy where fy.id = v_fy;
    if v_start is null then
      return jsonb_build_object('number', null, 'problem', 'The fiscal year has no start date, so a YEARLY number cannot be assembled.');
    end if;
    v_parts := v_parts || to_char(v_start, 'YYYY');
  end if;
  v_parts := v_parts || v_body;
  v_number := array_to_string(v_parts, '-');
  if v_suffix is not null and btrim(v_suffix) <> '' then v_number := v_number || btrim(v_suffix); end if;

  return jsonb_build_object('number', v_number, 'problem', null);
end $$;

revoke all on function mfin.fn_mfin_peek_ar_invoice_number(uuid, uuid) from public, anon;
grant execute on function mfin.fn_mfin_peek_ar_invoice_number(uuid, uuid) to authenticated;
comment on function mfin.fn_mfin_peek_ar_invoice_number(uuid, uuid) is
  'MFin v2 Sprint 2: the number fn_mfin_issue_document_number WOULD issue next for AR_INVOICE (entity + the period''s fiscal year), without issuing it. A prediction, not a reservation.';

notify pgrst, 'reload schema';

commit;
