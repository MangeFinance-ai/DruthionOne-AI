-- PROPOSED -- NOT APPLIED. Payroll build, file 20: payslip download, template list and register export.
--
--   * wfo.wfo_payroll_download_log     one row per PDF download or register export (RLS on, no table grants)
--   * wfo.fn_payslip_access            internal, granted to no one: owner path (My Payslips) or payroll path
--   * wfo.fn_payslip_templates         the active PAYROLL templates of the payslip's organization, default first
--   * wfo.fn_payslip_document          frozen snapshot + chosen template + year to date; logs only when p_download
--   * wfo.fn_payroll_register          register rows for CSV, needs EXPORT; logs the export
-- Employees and payroll users cannot read mfin.invoice_template directly (its select policy needs READ on
-- MFIN_MI_INVOICE); these SECURITY DEFINER functions are the only way a payslip viewer gets a template.
-- The cascade patch for organization deletion is the separate file 20b.
-- Needs files 12, 13, 16 and 18 applied. Records itself as 20261030200000.

begin;

do $preflight$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'invoice_template' and column_name = 'template_type') then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: mfin.invoice_template.template_type is missing (apply file 18 first).';
  end if;
  if not exists (select 1 from admin.privilege where privilege_code = 'EXPORT' and status = true) then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: EXPORT privilege is missing (apply file 16 first).';
  end if;
  if not exists (select 1 from admin.privilege where privilege_code = 'DOWNLOAD' and status = true) then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: DOWNLOAD privilege is missing.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_MY_PAYSLIPS' and status = true)
     or not exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and status = true) then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: WFO_MY_PAYSLIPS or MFIN_MONTHLY_PAYROLL is missing.';
  end if;
  if to_regprocedure('wfo.fn_current_employee_id()') is null or to_regprocedure('wfo.fn_wfo_publish_payslip(uuid)') is null then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: wfo.fn_current_employee_id() or file 13 functions are missing.';
  end if;
  if to_regclass('wfo.wfo_payroll_download_log') is not null then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: wfo_payroll_download_log already exists.';
  end if;
  if exists (select 1 from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_payslip_access','fn_payslip_templates','fn_payslip_document','fn_payroll_register')) then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: one of the download functions already exists.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261030200000') then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: ledger row 20261030200000 already exists.';
  end if;
end $preflight$;

create table wfo.wfo_payroll_download_log (
  log_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete cascade,
  kind text not null check (kind in ('payslip_pdf', 'register_csv')),
  payslip_id uuid references wfo.wfo_payslip(payslip_id) on delete cascade,
  run_id uuid references wfo.wfo_payroll_run(run_id) on delete cascade,
  template_id uuid references mfin.invoice_template(id) on delete set null,
  actor_auth_user_id uuid not null,
  created_at timestamptz not null default now()
);
create index wfo_payroll_download_log_org_created_idx on wfo.wfo_payroll_download_log (organization_id, created_at desc);
alter table wfo.wfo_payroll_download_log enable row level security;
revoke all on table wfo.wfo_payroll_download_log from public, anon, authenticated;

-- Internal: decides how the caller reaches a payslip. Returns 'employee' or 'payroll'; raises otherwise.
CREATE OR REPLACE FUNCTION wfo.fn_payslip_access(p_payslip_id uuid, p_for_download boolean)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_emp uuid;
  v_priv text := case when p_for_download then 'DOWNLOAD' else 'READ' end;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select organization_id, status, employee_id into v_org, v_status, v_emp from wfo.wfo_payslip where payslip_id = p_payslip_id;
  if not found then
    raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That payslip is not in your active organization.' using errcode = '42501';
  end if;
  if v_status <> 'published' then
    raise exception 'That payslip is not published.' using errcode = '23514';
  end if;
  if v_emp is not distinct from wfo.fn_current_employee_id()
     and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PAYSLIPS'], v_priv) then
    return 'employee';
  end if;
  if admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], v_priv) then
    return 'payroll';
  end if;
  raise exception 'You do not have permission to % this payslip.', lower(v_priv) using errcode = '42501';
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payslip_access(uuid, boolean) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_payslip_templates(p_payslip_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select organization_id into v_org from wfo.wfo_payslip where payslip_id = p_payslip_id;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That payslip is not in your active organization.' using errcode = '42501';
  end if;
  perform wfo.fn_payslip_access(p_payslip_id, false);
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', t.id, 'code', t.template_code, 'name', t.template_name, 'is_default', t.is_default)
                     order by t.is_default desc, t.template_name)
    from mfin.invoice_template t
    where t.organization_id = v_org and t.template_type = 'PAYROLL' and t.status = 'ACTIVE'), '[]'::jsonb);
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payslip_templates(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_payslip_templates(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_payslip_document(p_payslip_id uuid, p_download boolean DEFAULT false, p_template_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_p        wfo.wfo_payslip;
  v_access   text;
  v_tpl      mfin.invoice_template;
  v_tpl_json jsonb;
  v_fy_start date;
  v_label    text;
  v_ytd      jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select * into v_p from wfo.wfo_payslip where payslip_id = p_payslip_id;
  if not found then
    raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002';
  end if;
  if v_p.organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That payslip is not in your active organization.' using errcode = '42501';
  end if;
  v_access := wfo.fn_payslip_access(p_payslip_id, coalesce(p_download, false));
  if v_p.snapshot_json is null then
    raise exception 'PAYSLIP_SNAPSHOT_MISSING: payslip % has no published snapshot.', p_payslip_id using errcode = 'P0002';
  end if;

  if p_template_id is null then
    select * into v_tpl from mfin.invoice_template t
    where t.organization_id = v_p.organization_id and t.template_type = 'PAYROLL' and t.status = 'ACTIVE'
    order by t.is_default desc, t.template_name limit 1;
  else
    select * into v_tpl from mfin.invoice_template t
    where t.id = p_template_id and t.organization_id = v_p.organization_id and t.template_type = 'PAYROLL' and t.status = 'ACTIVE';
    if not found then
      raise exception 'PAYSLIP_TEMPLATE_INVALID: template % is not an active payroll template of this organization.', p_template_id using errcode = '23514';
    end if;
  end if;

  if v_tpl.id is not null then
    v_tpl_json := jsonb_build_object(
      'id', v_tpl.id, 'code', v_tpl.template_code, 'name', v_tpl.template_name,
      'issuer_name', v_tpl.issuer_display_name, 'address_lines', to_jsonb(coalesce(v_tpl.issuer_address_lines, array[]::text[])),
      'footer_text', v_tpl.footer_text, 'logo_path', v_tpl.logo_path,
      'variant', coalesce(v_tpl.field_options->>'variant', case when v_p.currency_code = 'INR' then 'IN' else 'US' end),
      'registration_label', v_tpl.field_options->>'registrationLabel',
      'registration_value', v_tpl.field_options->>'registrationValue');
  end if;

  -- Year to date: Indian fiscal year (1 April) for INR, calendar year otherwise; published payslips of this employee only.
  if v_p.currency_code = 'INR' then
    v_fy_start := make_date(extract(year from v_p.period_start)::int - case when extract(month from v_p.period_start) < 4 then 1 else 0 end, 4, 1);
    v_label := 'FY ' || extract(year from v_fy_start)::int || '-' || right((extract(year from v_fy_start)::int + 1)::text, 2);
  else
    v_fy_start := make_date(extract(year from v_p.period_start)::int, 1, 1);
    v_label := extract(year from v_fy_start)::int::text;
  end if;
  select jsonb_build_object(
    'label', v_label, 'from', v_fy_start, 'to', v_p.period_end, 'payslip_count', count(*),
    'gross', coalesce(sum(x.gross_pay), 0), 'deductions', coalesce(sum(x.total_deductions), 0),
    'tds', coalesce(sum((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = x.payslip_id and d.deduction_type = 'tds')), 0),
    'net', coalesce(sum(x.net_pay), 0))
  into v_ytd
  from wfo.wfo_payslip x
  where x.employee_id = v_p.employee_id and x.organization_id = v_p.organization_id and x.status = 'published'
    and x.period_start >= v_fy_start and x.period_start <= v_p.period_start;

  if coalesce(p_download, false) then
    insert into wfo.wfo_payroll_download_log (organization_id, kind, payslip_id, run_id, template_id, actor_auth_user_id)
    values (v_p.organization_id, 'payslip_pdf', v_p.payslip_id, v_p.run_id, v_tpl.id, auth.uid());
  end if;

  return jsonb_build_object('payslip_id', v_p.payslip_id, 'run_id', v_p.run_id, 'access', v_access,
                            'snapshot', v_p.snapshot_json, 'template', v_tpl_json, 'ytd', v_ytd);
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payslip_document(uuid, boolean, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_payslip_document(uuid, boolean, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_payroll_register(p_run_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select organization_id into v_org from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'EXPORT') then
    raise exception 'You do not have EXPORT permission on Monthly Payroll.' using errcode = '42501';
  end if;
  select jsonb_agg(jsonb_build_object(
      'employee_number', e.employee_number, 'employee_name', trim(e.first_name || ' ' || e.last_name),
      'period_start', p.period_start, 'period_end', p.period_end, 'currency', p.currency_code,
      'gross_pay', p.gross_pay,
      'tds', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.deduction_type = 'tds'), 0),
      'professional_tax', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.deduction_type = 'pt'), 0),
      'total_deductions', p.total_deductions, 'net_pay', p.net_pay, 'status', p.status) order by e.employee_number)
  into v_rows
  from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id where p.run_id = p_run_id;
  if v_rows is null then
    raise exception 'That run has no payslips to export.' using errcode = '23514';
  end if;
  insert into wfo.wfo_payroll_download_log (organization_id, kind, run_id, actor_auth_user_id)
  values (v_org, 'register_csv', p_run_id, auth.uid());
  return v_rows;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payroll_register(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_payroll_register(uuid) TO authenticated;

do $postcheck$
begin
  if to_regprocedure('wfo.fn_payslip_templates(uuid)') is null or to_regprocedure('wfo.fn_payslip_document(uuid,boolean,uuid)') is null
     or to_regprocedure('wfo.fn_payroll_register(uuid)') is null or to_regclass('wfo.wfo_payroll_download_log') is null then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: postcheck failed, an object did not install.';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'wfo'::regnamespace
             and p.proname in ('fn_payslip_access','fn_payslip_templates','fn_payslip_document','fn_payroll_register')
             and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('public', p.oid, 'execute'))) then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: postcheck failed, anon or PUBLIC can execute a download function.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'select') then
    raise exception 'PAYROLL_DOWNLOAD_DRIFT: postcheck failed, authenticated can read the download log directly.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261030200000', 'payroll_payslip_download');

commit;
