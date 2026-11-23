-- Druthion One / MFin v2 Sprint 2, step 2 — PERSIST the service period on a customer invoice (GAPS G20).
-- Forward-only. Rollback: supabase/rollbacks/20261108110000_mfin_ar_invoice_service_period_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only; no database was available to run it (G1).
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ APPLY THIS BEFORE a build that sends servicePeriodStart / servicePeriodEnd: the create function in production today
--    refuses unknown header keys, so a form that sends them against an unmigrated database is refused. (The builder sends
--    them ONLY when the user fills in the Service month.)
--
-- WHAT.
--   1. mfin.ar_invoice.service_period_start / service_period_end (date, nullable): the dates the work covers. NOT the invoice
--      date and NOT the accounting period. Both or neither; end on or after start.
--   2. mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) accepts two optional header keys, servicePeriodStart and
--      servicePeriodEnd (YYYY-MM-DD), and stores them on the invoice it creates.
--
-- HOW, WITHOUT TOUCHING THE APPLIED CORE. fn_mfin_create_ar_invoice_core (20261007210000) asserts its header keys and is NOT
-- rewritten. The public function is the idempotency wrapper from 20260930239000 (mfin.document_request: a repeat requestId
-- returns the FIRST invoice). This migration replaces that wrapper with a superset that
--   · validates the pair, strips the two keys, calls the unchanged core, then
--   · writes the two columns on the row the core just created, in the same transaction.
-- A replay returns the first invoice and writes nothing, so a repeat can never change a saved period.
-- The rollback restores the 20260930239000 wrapper body verbatim.
--
-- Existing structures checked (DECISIONS rule): ar_invoice has no service-period column; recurring_invoice_proposal has one
-- but only for recurring schedules; the live render model takes the period from its options and otherwise shows the
-- ACCOUNTING period (the print page now passes the saved period as that option).

begin;

alter table mfin.ar_invoice
  add column if not exists service_period_start date,
  add column if not exists service_period_end   date;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'ar_invoice_service_period_chk' and conrelid = 'mfin.ar_invoice'::regclass) then
    alter table mfin.ar_invoice add constraint ar_invoice_service_period_chk
      check ((service_period_start is null) = (service_period_end is null)
             and (service_period_end is null or service_period_end >= service_period_start));
  end if;
end $$;

comment on column mfin.ar_invoice.service_period_start is 'First day the invoiced work covers. Not the invoice date, not the accounting period. NULL = not stated.';
comment on column mfin.ar_invoice.service_period_end   is 'Last day the invoiced work covers. Set together with service_period_start.';

create or replace function mfin.fn_mfin_create_ar_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare
  v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
  v_start date; v_end date; v_core jsonb;
begin
  v_start := nullif(p_header->>'servicePeriodStart', '')::date;
  v_end   := nullif(p_header->>'servicePeriodEnd', '')::date;
  if (v_start is null) <> (v_end is null) then
    raise exception 'A service period needs both a start and an end.' using errcode = 'invalid_parameter_value';
  end if;
  if v_start is not null and v_end < v_start then
    raise exception 'The service period ends before it starts.' using errcode = 'invalid_parameter_value';
  end if;
  v_core := p_header - 'requestId' - 'servicePeriodStart' - 'servicePeriodEnd';

  if v_key is null then
    v_id := mfin.fn_mfin_create_ar_invoice_core(v_core, p_lines);
  else
    v_prev := mfin.fn_mfin_request_claim('AR_INVOICE', v_key);
    if v_prev is not null then return (v_prev->>'id')::uuid; end if;
    v_id := mfin.fn_mfin_create_ar_invoice_core(v_core, p_lines);
    perform mfin.fn_mfin_request_complete('AR_INVOICE', v_key, jsonb_build_object('id', v_id));
  end if;

  if v_start is not null then
    update mfin.ar_invoice set service_period_start = v_start, service_period_end = v_end where id = v_id;
  end if;
  return v_id;
end $$;

revoke all on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) to authenticated;

notify pgrst, 'reload schema';

commit;
