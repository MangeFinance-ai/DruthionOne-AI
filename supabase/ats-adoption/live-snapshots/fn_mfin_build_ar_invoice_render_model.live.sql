CREATE OR REPLACE FUNCTION mfin.fn_mfin_build_ar_invoice_render_model(p_invoice_id uuid, p_template_id uuid, p_options jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_inv     record;
  v_le      record;
  v_org     record;
  v_tpl     record;
  v_cust    record;
  v_term    record;
  v_opts    jsonb;
  v_names   jsonb := '[]'::jsonb;
  v_consult jsonb;
  v_source  text := 'NONE';
  v_pstart  date;
  v_pend    date;
  v_lines   jsonb;
  v_addr    text[];
  v_color   text;
begin
  select i.* into v_inv from mfin.ar_invoice i where i.id = p_invoice_id;
  if not found then raise exception 'Invoice not found.' using errcode = 'no_data_found'; end if;

  select le.legal_name, le.country_id into v_le from mfin.legal_entity le where le.id = v_inv.legal_entity_id;
  select o.logo_path, o.primary_color into v_org from admin.organization o where o.organization_id = v_inv.organization_id;

  -- Template: explicit id (must belong to this org + legal entity) or the entity default; none = built-in default.
  select t.* into v_tpl from mfin.invoice_template t
   where t.organization_id = v_inv.organization_id and t.legal_entity_id = v_inv.legal_entity_id
     and t.status = 'ACTIVE'
     and ((p_template_id is not null and t.id = p_template_id) or (p_template_id is null and t.is_default))
   limit 1;
  if p_template_id is not null and v_tpl.id is null then
    raise exception 'That template is not available for this legal entity.' using errcode = 'no_data_found';
  end if;

  -- Only these presentation options exist; anything else in p_options is ignored.
  v_opts := jsonb_build_object(
    'showConsultant', coalesce((p_options->>'showConsultant')::boolean, (v_tpl.field_options->>'showConsultant')::boolean, true),
    'showEndClient',  coalesce((p_options->>'showEndClient')::boolean,  (v_tpl.field_options->>'showEndClient')::boolean,  true),
    'showTaxRow',     coalesce((p_options->>'showTaxRow')::boolean,     (v_tpl.field_options->>'showTaxRow')::boolean,     true));

  -- Service period: the invoice's accounting period unless the caller overrides it.
  select ap.start_date, ap.end_date into v_pstart, v_pend
    from mfin.accounting_period ap where ap.id = v_inv.accounting_period_id;
  if (p_options->>'servicePeriodStart') is not null and (p_options->>'servicePeriodEnd') is not null then
    v_pstart := (p_options->>'servicePeriodStart')::date;
    v_pend   := (p_options->>'servicePeriodEnd')::date;
    if v_pend < v_pstart then raise exception 'The service period end is before its start.'; end if;
  end if;

  -- Consultants: typed names win; else approved billable timesheets in the period; else project assignments.
  if jsonb_typeof(p_options->'consultantNames') = 'array' then
    select coalesce(jsonb_agg(jsonb_build_object('name', q.n)), '[]'::jsonb) into v_names
    from (select left(btrim(x.val), 120) as n
            from jsonb_array_elements_text(p_options->'consultantNames') as x(val) limit 10) q
    where q.n <> '';
  end if;

  if jsonb_array_length(v_names) > 0 then
    v_consult := v_names; v_source := 'MANUAL';
  else
    select jsonb_agg(jsonb_build_object('name', q.nm, 'hours', q.hrs) order by q.nm) into v_consult
    from (
      select btrim(concat_ws(' ', e.first_name, e.last_name)) as nm, sum(te.hours) as hrs
        from wfo.wfo_timesheet_entry te
        join wfo.wfo_timesheet ts on ts.timesheet_id = te.timesheet_id
        join wfo.wfo_employee e on e.organization_id = te.organization_id and e.employee_id = te.employee_id
       where te.organization_id = v_inv.organization_id
         and te.is_billable and ts.status = 'approved'
         and te.work_date between v_pstart and v_pend
         and te.project_id in (select l.project_id from mfin.ar_invoice_line l
                                where l.ar_invoice_id = v_inv.id and l.project_id is not null)
       group by e.employee_id, btrim(concat_ws(' ', e.first_name, e.last_name))
    ) q;
    if v_consult is not null then
      v_source := 'TIMESHEET';
    else
      select jsonb_agg(jsonb_build_object('name', q.nm) order by q.nm) into v_consult
      from (
        select distinct btrim(concat_ws(' ', e.first_name, e.last_name)) as nm
          from wfo.wfo_employee_project ep
          join wfo.wfo_employee e on e.organization_id = ep.organization_id and e.employee_id = ep.employee_id
         where ep.organization_id = v_inv.organization_id and ep.is_billable
           and ep.project_id in (select l.project_id from mfin.ar_invoice_line l
                                  where l.ar_invoice_id = v_inv.id and l.project_id is not null)
           and (ep.start_date is null or ep.start_date <= v_pend)
           and (ep.end_date   is null or ep.end_date   >= v_pstart)
      ) q;
      if v_consult is not null then v_source := 'ASSIGNMENT'; end if;
    end if;
  end if;
  v_consult := coalesce(v_consult, '[]'::jsonb);

  -- Customer name and address (country shown only when it differs from the issuer's country).
  select c.id, c.customer_name, c.legal_name, c.address_line_1, c.address_line_2, c.postal_code, c.country_id,
         ci.city_name, st.state_code, st.state_name, co.country_name
    into v_cust
    from mfin.customer c
    left join admin.city ci on ci.city_id = c.city_id
    left join admin.state st on st.state_id = c.state_id
    left join admin.country co on co.country_id = c.country_id
   where c.id = v_inv.customer_id;

  v_addr := array_remove(array[
    nullif(btrim(v_cust.address_line_1), ''),
    nullif(btrim(v_cust.address_line_2), ''),
    nullif(btrim(concat_ws(' ',
      nullif(concat_ws(', ', nullif(btrim(v_cust.city_name), ''),
                             coalesce(nullif(btrim(v_cust.state_code), ''), nullif(btrim(v_cust.state_name), ''))), ''),
      nullif(btrim(v_cust.postal_code), ''))), ''),
    case when v_cust.country_id is distinct from v_le.country_id then nullif(btrim(v_cust.country_name), '') end
  ], null);

  select jsonb_agg(jsonb_build_object(
           'lineNumber', l.line_number, 'description', l.description,
           'projectCode', p.project_code, 'projectName', p.project_name,
           'quantity', l.quantity, 'unitPrice', l.unit_price,
           'amount', l.line_amount, 'taxAmount', l.tax_amount) order by l.line_number)
    into v_lines
    from mfin.ar_invoice_line l
    left join mfin.project p on p.id = l.project_id
   where l.ar_invoice_id = v_inv.id and l.status = 'ACTIVE';

  select pt.term_name, pt.due_days into v_term from mfin.payment_term pt where pt.id = v_inv.payment_term_id;

  v_color := case when v_org.primary_color ~ '^#[0-9A-Fa-f]{6}$' then v_org.primary_color end;

  return jsonb_build_object(
    'schemaVersion', 1,
    'frozen', false,
    'template', jsonb_build_object('id', v_tpl.id, 'code', coalesce(v_tpl.template_code, 'DEFAULT'),
                                   'name', coalesce(v_tpl.template_name, 'Default'),
                                   'layout', coalesce(v_tpl.layout_code, 'CLASSIC')),
    'options', v_opts,
    'invoice', jsonb_build_object('id', v_inv.id, 'number', v_inv.invoice_number, 'status', v_inv.status_code,
                                  'invoiceDate', v_inv.invoice_date, 'dueDate', v_inv.due_date,
                                  'currency', v_inv.transaction_currency_code,
                                  'paymentTermName', v_term.term_name, 'dueDays', v_term.due_days),
    'issuer', jsonb_build_object('name', coalesce(nullif(btrim(v_tpl.issuer_display_name), ''), v_le.legal_name),
                                 'addressLines', to_jsonb(coalesce(v_tpl.issuer_address_lines, '{}'::text[])),
                                 'logoPath', coalesce(v_tpl.logo_path, v_org.logo_path),
                                 'primaryColor', v_color),
    'customer', jsonb_build_object('id', v_cust.id,
                                   'name', coalesce(nullif(btrim(v_cust.legal_name), ''), v_cust.customer_name),
                                   'addressLines', to_jsonb(v_addr)),
    'servicePeriod', jsonb_build_object('start', v_pstart, 'end', v_pend),
    'consultants', v_consult,
    'consultantsSource', v_source,
    'lines', coalesce(v_lines, '[]'::jsonb),
    'totals', jsonb_build_object('subtotal', v_inv.subtotal_txn_amount, 'tax', v_inv.tax_txn_amount,
                                 'total', v_inv.total_txn_amount, 'paid', v_inv.paid_txn_amount,
                                 'credited', v_inv.credited_txn_amount, 'outstanding', v_inv.outstanding_txn_amount),
    'footerText', v_tpl.footer_text);
end
$function$
