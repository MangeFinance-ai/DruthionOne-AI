-- PROPOSED. Tax forms, file 3: Generate. Records itself as 20261111095000 (name tax_forms_statement). Needs 20261111093000 and 20261111094000 applied.
-- Apply BEFORE the app deploy: the new Generate action calls these two functions; until then nothing calls them.
--
--   wfo.fn_wfo_tax_form_statement(p_employee_id, p_tax_year)  READ-ONLY. The annual salary and TDS statement for one Indian employee and financial year,
--       assembled from data payroll already holds: published payslips (earnings by component, TDS, PF and PT), the TDS authority (TAN, quarterly
--       filing receipts, challans), the default payslip template (company name and address) and the employee's APPROVED Form 12BB.
--       It computes no tax: the tax rules are not set up yet (payroll programme C7), so the statement is the basis for Form 16 Part B, marked draft,
--       with a list of warnings for what is missing. Needs CREATE on MFIN_TAX_FORMS (only someone who may upload a form may generate one).
--   wfo.fn_wfo_register_generated_tax_form(p_payload)  records a PDF the browser generated from that statement, exactly as an upload
--       (fn_wfo_register_tax_form_upload does every check), then marks its origin 'generated'. It stays 'prepared' until payroll issues it.
-- The full PAN is never returned: it is stored encrypted and no function in this project decrypts it, so the statement carries the last four only.
-- Rollback: rollbacks/20261111095000_tax_forms_statement_PROPOSED_rollback.sql.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111095000') then
    raise exception 'TAX_FORMS_STATEMENT_DRIFT: ledger row 20261111095000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111093000') then
    raise exception 'TAX_FORMS_STATEMENT_DRIFT: apply 20261111093000_tax_forms_store first. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_register_tax_form_upload(jsonb)') is null or to_regprocedure('wfo.fn_tax_form_session()') is null
     or to_regprocedure('wfo.fn_tax_form_check_code_year(bigint, text, text)') is null or to_regprocedure('wfo.fn_tax_form_country(bigint)') is null then
    raise exception 'TAX_FORMS_STATEMENT_DRIFT: a tax forms function from 20261111093000 is missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_tax_form_statement(uuid, text)') is not null or to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)') is not null then
    raise exception 'TAX_FORMS_STATEMENT_DRIFT: a statement function already exists. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_payslip') is null or to_regclass('wfo.wfo_payslip_earning') is null or to_regclass('wfo.wfo_payslip_deduction') is null
     or to_regclass('wfo.wfo_payroll_authority') is null or to_regclass('wfo.wfo_payroll_statutory_payment') is null or to_regclass('wfo.wfo_payroll_statutory_filing') is null
     or to_regclass('wfo.wfo_payroll_run') is null or to_regclass('mfin.invoice_template') is null then
    raise exception 'TAX_FORMS_STATEMENT_DRIFT: a payroll table this statement reads is missing. Nothing was changed.';
  end if;
end $preflight$;

create or replace function wfo.fn_wfo_tax_form_statement(p_employee_id uuid, p_tax_year text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_from date;
  v_to date;
  v_emp jsonb;
  v_auth wfo.wfo_payroll_authority;
  v_issuer text;
  v_lines text[];
  v_has_tpl boolean := false;
  v_months jsonb;
  v_components jsonb;
  v_quarters jsonb;
  v_totals jsonb;
  v_decl jsonb;
  v_warn text[] := array[]::text[];
  v_currency text;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'CREATE') then
    raise exception 'You do not have permission to generate tax forms.' using errcode = '42501';
  end if;
  perform wfo.fn_tax_form_check_code_year(v_org, 'IN_FORM16_B', p_tax_year);
  select jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number,
           'employee_name', btrim(coalesce(e.first_name, '') || ' ' || coalesce(e.last_name, '')), 'pan_last4', t.pan_last4, 'tax_regime', t.tax_regime)
    into v_emp
  from wfo.wfo_employee e left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id
  where e.employee_id = p_employee_id and e.organization_id = v_org;
  if v_emp is null then
    raise exception 'That employee is not in your active organization.' using errcode = '42501';
  end if;
  v_from := make_date(left(p_tax_year, 4)::integer, 4, 1);
  v_to := make_date(left(p_tax_year, 4)::integer + 1, 3, 31);

  select * into v_auth from wfo.wfo_payroll_authority a
  where a.organization_id = v_org and a.status and 'TDS' = any (a.statutory_codes) order by a.created_at limit 1;
  select t.issuer_display_name, t.issuer_address_lines, true into v_issuer, v_lines, v_has_tpl from mfin.invoice_template t
  where t.organization_id = v_org and t.template_type = 'PAYROLL' and t.status = 'ACTIVE' order by t.is_default desc, t.template_name limit 1;

  -- one row per published payslip in the year
  with slips as (
    select p.payslip_id, p.period_start, p.currency_code, p.gross_pay,
           coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employee'
                      and (upper(coalesce(d.statutory_code, '')) = 'TDS' or d.deduction_type = 'tds')), 0) as tds,
           coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employee' and d.deduction_type = 'pf_employee'), 0) as pf,
           coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employee' and d.deduction_type = 'pt'), 0) as pt
    from wfo.wfo_payslip p
    where p.employee_id = p_employee_id and p.organization_id = v_org and p.status = 'published' and p.period_start between v_from and v_to
  )
  select coalesce(jsonb_agg(jsonb_build_object('month', to_char(s.period_start, 'YYYY-MM'), 'gross', s.gross_pay, 'tds', s.tds, 'pf', s.pf, 'pt', s.pt) order by s.period_start), '[]'::jsonb),
         jsonb_build_object('gross', coalesce(sum(s.gross_pay), 0), 'tds', coalesce(sum(s.tds), 0), 'pf', coalesce(sum(s.pf), 0), 'pt', coalesce(sum(s.pt), 0), 'payslips', count(*)),
         min(s.currency_code)
    into v_months, v_totals, v_currency
  from slips s;

  select coalesce(jsonb_agg(jsonb_build_object('label', c.label, 'type', c.earning_type, 'amount', c.amount) order by c.amount desc), '[]'::jsonb) into v_components
  from (
    select x.component_label as label, min(x.earning_type) as earning_type, sum(x.amount) as amount
    from wfo.wfo_payslip_earning x join wfo.wfo_payslip p on p.payslip_id = x.payslip_id
    where p.employee_id = p_employee_id and p.organization_id = v_org and p.status = 'published' and p.period_start between v_from and v_to
    group by x.component_label
  ) c;

  -- Q1 Apr-Jun ... Q4 Jan-Mar: this employee's TDS, the 24Q receipt that covers the quarter, and the organization's TDS challans for those runs
  select jsonb_agg(jsonb_build_object(
           'quarter', 'Q' || q.n, 'from', q.qs, 'to', q.qe,
           'tds', coalesce((select sum((m->>'tds')::numeric) from jsonb_array_elements(v_months) m where (m->>'month') between to_char(q.qs, 'YYYY-MM') and to_char(q.qe, 'YYYY-MM')), 0),
           'receipt', (select f.acknowledgement_number from wfo.wfo_payroll_statutory_filing f
                       where v_auth.authority_id is not null and f.authority_id = v_auth.authority_id and f.status = 'recorded' and f.period_start <= q.qs and f.period_end >= q.qe
                       order by f.filed_on desc limit 1),
           'challans', coalesce((select jsonb_agg(jsonb_build_object('paid_on', sp.paid_on, 'amount', sp.amount, 'reference', sp.reference_number) order by sp.paid_on)
                                 from wfo.wfo_payroll_statutory_payment sp join wfo.wfo_payroll_run r on r.run_id = sp.run_id
                                 where v_auth.authority_id is not null and sp.authority_id = v_auth.authority_id and sp.status = 'recorded'
                                   and coalesce(r.payroll_month, r.period_start) between q.qs and q.qe), '[]'::jsonb)) order by q.n)
    into v_quarters
  from (select n, (v_from + ((n - 1) * 3) * interval '1 month')::date as qs, (v_from + (n * 3) * interval '1 month' - interval '1 day')::date as qe from generate_series(1, 4) n) q;

  select f.answers into v_decl from wfo.wfo_tax_form f
  where f.employee_id = p_employee_id and f.form_code = 'IN_FORM12BB' and f.tax_year = p_tax_year and f.status = 'approved';

  if (v_totals->>'payslips')::integer = 0 then v_warn := array_append(v_warn, 'No published payslip in this year.'); end if;
  if v_auth.authority_id is null then v_warn := array_append(v_warn, 'No TDS authority is set up in Payroll > Taxes and statutory, so the TAN, challans and receipts are missing.');
  elsif nullif(btrim(coalesce(v_auth.registration_number, '')), '') is null then v_warn := array_append(v_warn, 'The TDS authority has no registration number (TAN).'); end if;
  if v_emp->>'pan_last4' is null then v_warn := array_append(v_warn, 'The employee has no PAN on record.'); end if;
  if v_decl is null then v_warn := array_append(v_warn, 'No approved Form 12BB for this year: declared deductions are not shown.'); end if;
  if not coalesce(v_has_tpl, false) then v_warn := array_append(v_warn, 'No active payslip template, so the company address is missing.'); end if;
  v_warn := array_append(v_warn, 'Tax is not computed: the tax rules are not set up yet. Check the figures before issuing.');

  return jsonb_build_object(
    'tax_year', p_tax_year, 'from', v_from, 'to', v_to, 'currency', coalesce(v_currency, 'INR'),
    'employer', jsonb_build_object('organization_name', (select o.organization_name from admin.organization o where o.organization_id = v_org),
                  'issuer_name', v_issuer, 'address_lines', to_jsonb(coalesce(v_lines, array[]::text[])),
                  'tan', nullif(btrim(coalesce(v_auth.registration_number, '')), ''), 'tan_label', v_auth.registration_label),
    'employee', v_emp, 'months', v_months, 'components', v_components, 'totals', v_totals, 'quarters', v_quarters,
    'declaration', v_decl, 'warnings', to_jsonb(v_warn), 'generated_at', now());
end;
$function$;
revoke all on function wfo.fn_wfo_tax_form_statement(uuid, text) from public, anon;
grant execute on function wfo.fn_wfo_tax_form_statement(uuid, text) to authenticated;

create or replace function wfo.fn_wfo_register_generated_tax_form(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_row jsonb;
begin
  if coalesce(p_payload->>'formCode', '') <> 'IN_FORM16_B' then
    raise exception 'Only Form 16 Part B can be generated today.' using errcode = '23514';
  end if;
  v_row := wfo.fn_wfo_register_tax_form_upload(p_payload);
  update wfo.wfo_tax_form set origin = 'generated' where tax_form_id = (v_row->>'tax_form_id')::uuid;
  return v_row || jsonb_build_object('origin', 'generated');
end;
$function$;
revoke all on function wfo.fn_wfo_register_generated_tax_form(jsonb) from public, anon;
grant execute on function wfo.fn_wfo_register_generated_tax_form(jsonb) to authenticated;

do $postcheck$
declare v_fn text;
begin
  foreach v_fn in array array['wfo.fn_wfo_tax_form_statement(uuid,text)', 'wfo.fn_wfo_register_generated_tax_form(jsonb)'] loop
    if not has_function_privilege('authenticated', v_fn, 'EXECUTE') or has_function_privilege('anon', v_fn, 'EXECUTE')
       or not (select prosecdef from pg_proc where oid = to_regprocedure(v_fn)) then
      raise exception 'TAX_FORMS_STATEMENT_DRIFT: postcheck failed, % is not SECURITY DEFINER and authenticated-only. Rolling back.', v_fn;
    end if;
  end loop;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261111095000', 'tax_forms_statement');

commit;
