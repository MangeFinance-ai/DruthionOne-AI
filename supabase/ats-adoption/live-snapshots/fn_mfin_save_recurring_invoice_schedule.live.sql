CREATE OR REPLACE FUNCTION mfin.fn_mfin_save_recurring_invoice_schedule(p_payload jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_org bigint; v_id uuid := nullif(p_payload->>'id', '')::uuid; v_old record;
  v_le uuid; v_cust uuid; v_proj uuid; v_book uuid; v_term uuid; v_acct uuid; v_tpl uuid;
  v_mode text; v_timing text; v_desc text; v_rate numeric; v_fixed numeric; v_day int; v_start date; v_end date;
  p record; b record; a record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['id','legalEntityId','customerId','projectId','accountingBookId',
    'paymentTermId','revenueAccountId','invoiceTemplateId','billingMode','billingTiming','lineDescription','unitRate',
    'fixedAmount','invoiceDay','startMonth','endDate'], 'The recurring invoice schedule');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_INVOICE', case when v_id is null then 'CREATE' else 'UPDATE' end);

  v_le   := nullif(p_payload->>'legalEntityId', '')::uuid;
  v_cust := nullif(p_payload->>'customerId', '')::uuid;
  v_proj := nullif(p_payload->>'projectId', '')::uuid;
  v_book := nullif(p_payload->>'accountingBookId', '')::uuid;
  v_term := nullif(p_payload->>'paymentTermId', '')::uuid;
  v_acct := nullif(p_payload->>'revenueAccountId', '')::uuid;
  v_tpl  := nullif(p_payload->>'invoiceTemplateId', '')::uuid;
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'legal entity', v_le);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'customer', v_cust);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting book', v_book);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term', v_term);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);

  select pr.legal_entity_id, pr.customer_id, pr.customer_bill_rate, pr.start_date into p from mfin.project pr where pr.id = v_proj;
  if p.legal_entity_id <> v_le then raise exception 'The project belongs to a different legal entity.'; end if;
  if p.customer_id is not null and p.customer_id <> v_cust then raise exception 'The project belongs to a different customer.'; end if;
  select ab.legal_entity_id into b from mfin.accounting_book ab where ab.id = v_book;
  if b.legal_entity_id <> v_le then raise exception 'The accounting book belongs to a different legal entity.'; end if;
  select ac.account_type_code, ac.allow_posting, ac.control_account, ac.status into a from mfin.account ac where ac.id = v_acct;
  if a.account_type_code <> 'REVENUE' or not a.allow_posting or a.control_account or a.status <> 'ACTIVE' then
    raise exception 'The revenue account must be an active, postable revenue account.';
  end if;
  if v_tpl is not null and not exists (select 1 from mfin.invoice_template t where t.id = v_tpl
        and t.organization_id = v_org and t.legal_entity_id = v_le and t.status = 'ACTIVE') then
    raise exception 'That template is not available for this legal entity.';
  end if;

  v_mode   := upper(coalesce(nullif(p_payload->>'billingMode', ''), 'HOURLY'));
  v_timing := upper(coalesce(nullif(p_payload->>'billingTiming', ''), 'ARREARS'));
  v_desc   := nullif(btrim(p_payload->>'lineDescription'), '');
  v_rate   := nullif(p_payload->>'unitRate', '')::numeric;
  v_fixed  := nullif(p_payload->>'fixedAmount', '')::numeric;
  v_day    := coalesce(nullif(p_payload->>'invoiceDay', '')::int, 1);
  v_start  := date_trunc('month', coalesce(nullif(p_payload->>'startMonth', '')::date, p.start_date, current_date))::date;
  v_end    := nullif(p_payload->>'endDate', '')::date;
  if v_mode not in ('HOURLY','FIXED') then raise exception 'Billing mode must be HOURLY or FIXED.'; end if;
  if v_timing not in ('ARREARS','ADVANCE') then raise exception 'Billing timing must be ARREARS or ADVANCE.'; end if;
  if v_desc is null then raise exception 'A line description is required.'; end if;
  if v_mode = 'FIXED' and (v_fixed is null or v_fixed <= 0) then raise exception 'A fixed amount greater than zero is required.'; end if;
  if v_mode = 'HOURLY' and v_rate is null and p.customer_bill_rate is null then
    raise exception 'Set an hourly rate here or a bill rate on the project.';
  end if;

  if v_id is null then
    insert into mfin.recurring_invoice_schedule (organization_id, legal_entity_id, customer_id, project_id, accounting_book_id,
      payment_term_id, revenue_account_id, invoice_template_id, billing_mode, billing_timing, line_description, unit_rate,
      fixed_amount, invoice_day, start_month, end_date, created_by, updated_by)
    values (v_org, v_le, v_cust, v_proj, v_book, v_term, v_acct, v_tpl, v_mode, v_timing, v_desc, v_rate,
      v_fixed, v_day, v_start, v_end, auth.uid(), auth.uid())
    returning id into v_id;
  else
    select rs.organization_id, rs.legal_entity_id, rs.customer_id, rs.project_id, rs.status into v_old
      from mfin.recurring_invoice_schedule rs where rs.id = v_id for update;
    if not found or v_old.organization_id <> v_org then raise exception 'Schedule not found.' using errcode = 'no_data_found'; end if;
    if v_old.status = 'ENDED' then raise exception 'This schedule has ended and cannot be changed.'; end if;
    if v_old.legal_entity_id <> v_le or v_old.customer_id <> v_cust or v_old.project_id <> v_proj then
      raise exception 'Legal entity, customer and project cannot change on an existing schedule. End it and create a new one.';
    end if;
    update mfin.recurring_invoice_schedule
       set accounting_book_id = v_book, payment_term_id = v_term, revenue_account_id = v_acct, invoice_template_id = v_tpl,
           billing_mode = v_mode, billing_timing = v_timing, line_description = v_desc, unit_rate = v_rate,
           fixed_amount = v_fixed, invoice_day = v_day, start_month = v_start, end_date = v_end,
           updated_at = now(), updated_by = auth.uid()
     where id = v_id;
  end if;
  insert into mfin.audit_event (id, organization_id, event_type, entity_type, entity_id, actor, occurred_at, detail)
  values (gen_random_uuid(), v_org, 'RECURRING_SCHEDULE_SAVED', 'recurring_invoice_schedule', v_id, auth.uid(), now(),
          jsonb_build_object('billingMode', v_mode, 'startMonth', v_start, 'endDate', v_end));
  return v_id;
exception when unique_violation then
  raise exception 'This project already has an active or paused recurring schedule.' using errcode = 'unique_violation';
end
$function$
