CREATE OR REPLACE FUNCTION mfin.fn_mfin_rip_generate(p_as_of date, p_org bigint DEFAULT NULL::bigint, p_schedule uuid DEFAULT NULL::uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s record; v_month date; v_end date; v_inv date; v_pstart date; v_pend date; v_built jsonb;
  v_id uuid; v_n int := 0; v_per_schedule int;
begin
  for s in
    select rs.*, p.end_date as project_end
      from mfin.recurring_invoice_schedule rs join mfin.project p on p.id = rs.project_id
     where rs.status = 'ACTIVE'
       and (p_org is null or rs.organization_id = p_org)
       and (p_schedule is null or rs.id = p_schedule)
     order by rs.id
     for update of rs skip locked
  loop
    v_end := coalesce(s.end_date, s.project_end);
    v_month := coalesce((s.last_generated_month + interval '1 month')::date, s.start_month);
    v_per_schedule := 0;
    loop
      exit when v_end is not null and v_month > v_end;
      v_inv := (case when s.billing_timing = 'ARREARS' then v_month + interval '1 month' else v_month end)::date
               + (s.invoice_day - 1);
      exit when v_inv > p_as_of;
      exit when v_per_schedule >= 12;   -- catch-up cap per run

      v_pstart := v_month;
      v_pend := least((v_month + interval '1 month' - interval '1 day')::date, coalesce(v_end, 'infinity'::date));
      v_built := mfin.fn_mfin_rip_build_lines(s.id, v_pstart, v_pend);

      insert into mfin.recurring_invoice_proposal (
        organization_id, legal_entity_id, schedule_id, customer_id, project_id, accounting_book_id,
        accounting_period_id, payment_term_id, invoice_template_id, service_period_start, service_period_end,
        invoice_date, lines, render_options, hours_source, source_hours_ids, subtotal_preview)
      values (
        s.organization_id, s.legal_entity_id, s.id, s.customer_id, s.project_id, s.accounting_book_id,
        mfin.fn_mfin_rip_period_for_date(s.accounting_book_id, v_inv), s.payment_term_id, s.invoice_template_id,
        v_pstart, v_pend, v_inv, v_built->'lines',
        jsonb_build_object('consultantNames', v_built->'consultantNames',
                           'servicePeriodStart', v_pstart, 'servicePeriodEnd', v_pend),
        v_built->>'hoursSource',
        coalesce((select array_agg(x::uuid) from jsonb_array_elements_text(v_built->'hoursIds') x), '{}'),
        (v_built->>'subtotal')::numeric)
      on conflict (schedule_id, service_period_start) do nothing
      returning id into v_id;

      if v_id is not null then
        update mfin.recurring_invoice_proposal
           set issue_message = mfin.fn_mfin_rip_issues(v_id, v_built->>'issue') where id = v_id;
        insert into mfin.audit_event (id, organization_id, event_type, entity_type, entity_id, actor, occurred_at, detail)
        values (gen_random_uuid(), s.organization_id, 'RECURRING_PROPOSAL_CREATED', 'recurring_invoice_proposal', v_id,
                auth.uid(), now(), jsonb_build_object('scheduleId', s.id, 'servicePeriodStart', v_pstart));
        v_n := v_n + 1;
      end if;
      v_id := null;

      update mfin.recurring_invoice_schedule set last_generated_month = v_month, updated_at = now() where id = s.id;
      v_month := (v_month + interval '1 month')::date;
      v_per_schedule := v_per_schedule + 1;
    end loop;

    if v_end is not null and v_month > v_end then
      update mfin.recurring_invoice_schedule set status = 'ENDED', updated_at = now() where id = s.id;
    end if;
  end loop;
  return v_n;
end
$function$
