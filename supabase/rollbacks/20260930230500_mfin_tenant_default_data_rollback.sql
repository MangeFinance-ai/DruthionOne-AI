-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930230500 — MFIN tenant default data
--
-- Removes the automatic provisioning trigger and every routine this migration
-- created, and restores project.customer_id NOT NULL.
--
-- ⚠️ PROVISIONED ROWS ARE KEPT (legal entities, calendars, years, periods, books,
--    charts, accounts, terms, service items, code values, sequences, currencies).
--    They are valid configuration that customers, invoices and journals may
--    already reference. The only rows removed are General projects that have no
--    customer AND are referenced by nothing, because NOT NULL cannot return while
--    they exist. If a customer-less project IS referenced, the rollback refuses
--    and names it: assign it a customer first.
--
-- Roll back 20260930231000 and 20260930232000 first.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;
do $rb$
declare v_bad text; v_n int;
begin
  if current_user <> 'postgres' then
    raise exception 'Run as postgres, not %.', current_user;
  end if;
  if to_regprocedure('mfin.fn_mfin_post_document(text,uuid)') is not null
     or to_regprocedure('mfin.fn_mfin_run_report(text,jsonb)') is not null then
    raise exception 'Roll back 20260930232000 and 20260930231000 first.';
  end if;

  lock table mfin.project in share row exclusive mode;

  with gone as (
    delete from mfin.project p
    where p.customer_id is null and upper(p.project_code) = 'GENERAL'
      and not exists (select 1 from mfin.ar_invoice_line l where l.project_id = p.id)
      and not exists (select 1 from mfin.ap_invoice_line l where l.project_id = p.id)
      and not exists (select 1 from mfin.ar_invoice i where i.project_id = p.id)
      and not exists (select 1 from mfin.ap_invoice i where i.project_id = p.id)
      and not exists (select 1 from mfin.journal_entry_line l where l.project_id = p.id)
      and not exists (select 1 from mfin.project_vendor pv where pv.project_id = p.id)
    returning 1)
  select count(*) into v_n from gone;
  raise notice 'Removed % unreferenced General project(s).', v_n;

  select string_agg(p.organization_id || ':' || p.project_code, ', ') into v_bad
  from mfin.project p where p.customer_id is null;
  if v_bad is not null then
    raise exception 'ROLLBACK REFUSED: project(s) without a customer are in use: %. Assign each a customer, then re-run.', v_bad;
  end if;
end $rb$;

alter table mfin.project alter column customer_id set not null;

drop trigger if exists trg_mfin_provision_on_grant on admin.organization_application;
drop function if exists mfin.fn_mfin_on_organization_application_grant();
drop function if exists mfin.fn_mfin_setup_organization();
drop function if exists mfin.fn_mfin_setup_status();
drop function if exists mfin.fn_mfin_provision_organization_defaults(bigint, uuid);
drop function if exists mfin.fn_mfin_ensure_fiscal_years(uuid, date, uuid);
drop function if exists mfin.fn_mfin_ensure_currency(text, uuid);
drop function if exists mfin.fn_mfin_system_actor(bigint);
drop function if exists mfin.fn_mfin_oob_account_spec();
drop function if exists mfin.fn_mfin_oob_service_item_spec();
drop function if exists mfin.fn_mfin_oob_code_value_spec();
drop function if exists mfin.fn_mfin_oob_payment_term_spec();
drop function if exists mfin.fn_mfin_oob_document_type_spec();
drop function if exists mfin.fn_mfin_oob_currency_spec();
drop function if exists mfin.fn_mfin_oob_country_currency_spec();

do $post$
declare v_bad text;
begin
  if exists (select 1 from pg_trigger where tgname = 'trg_mfin_provision_on_grant') then
    raise exception 'ROLLBACK FAILED: the provisioning trigger survives.';
  end if;
  select string_agg(p.proname, ', ') into v_bad from pg_proc p
  where p.pronamespace = 'mfin'::regnamespace
    and (p.proname like 'fn_mfin_oob_%' or p.proname in ('fn_mfin_provision_organization_defaults','fn_mfin_setup_organization',
         'fn_mfin_setup_status','fn_mfin_ensure_fiscal_years','fn_mfin_ensure_currency','fn_mfin_system_actor',
         'fn_mfin_on_organization_application_grant'));
  if v_bad is not null then raise exception 'ROLLBACK FAILED: still present: %', v_bad; end if;
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'project'
               and column_name = 'customer_id' and is_nullable = 'YES') then
    raise exception 'ROLLBACK FAILED: project.customer_id is still nullable.';
  end if;
  raise notice 'ROLLBACK 20260930230500 COMPLETE.';
end $post$;
commit;
