CREATE OR REPLACE FUNCTION mfin.fn_mfin_reverse_journal(p_journal_entry_id uuid, p_date date, p_actor uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare je mfin.journal_entry%rowtype; v_new uuid; v_period uuid; v_batch uuid;
begin
  select * into je from mfin.journal_entry where id = p_journal_entry_id for update;
  if je.id is null then raise exception 'Internal: journal % not found.', p_journal_entry_id; end if;
  if je.reversal_journal_entry_id is not null then return je.reversal_journal_entry_id; end if;
  if p_date < je.journal_date then
    raise exception 'A reversal cannot be dated % — before the original entry (%).', p_date, je.journal_date
      using errcode = 'invalid_parameter_value';
  end if;
  v_period := mfin.fn_mfin_period_for_date(je.accounting_book_id, p_date);
  v_batch  := mfin.fn_mfin_batch_for(je.organization_id, je.accounting_book_id, p_date, je.source_module_code, p_actor);

  insert into mfin.journal_entry (organization_id, accounting_book_id, accounting_period_id, posting_batch_id,
                                  journal_number, journal_date, source_module_code, source_document_type,
                                  source_document_id, description, transaction_currency_code, functional_currency_code,
                                  exchange_rate, status_code, posted_at, status, created_by, updated_by)
  values (je.organization_id, je.accounting_book_id, v_period, v_batch, je.journal_number || '-REV', p_date,
          je.source_module_code, je.source_document_type, je.source_document_id,
          'Reversal of ' || je.journal_number || coalesce(': ' || nullif(btrim(p_reason), ''), ''),
          je.transaction_currency_code, je.functional_currency_code, je.exchange_rate, 'POSTED', now(), 'ACTIVE',
          p_actor, p_actor)
  returning id into v_new;

  insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount,
                                       customer_id, vendor_id, project_id, status, created_by, updated_by)
  select v_new, l.line_number, l.account_id, l.description, l.credit_amount, l.debit_amount,
         l.customer_id, l.vendor_id, l.project_id, 'ACTIVE', p_actor, p_actor
  from mfin.journal_entry_line l where l.journal_entry_id = je.id and l.status = 'ACTIVE';

  update mfin.journal_entry set reversal_journal_entry_id = v_new, updated_at = now(), updated_by = p_actor
  where id = je.id;
  return v_new;
end $function$
