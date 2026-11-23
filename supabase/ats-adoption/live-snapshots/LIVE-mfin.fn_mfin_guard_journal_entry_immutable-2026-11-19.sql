CREATE OR REPLACE FUNCTION mfin.fn_mfin_guard_journal_entry_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
begin
  if tg_op = 'DELETE' then
    if old.status_code = 'POSTED' then
      raise exception 'Journal % is posted and cannot be deleted. Reverse it instead.', old.journal_number
        using errcode = 'integrity_constraint_violation';
    end if;
    return old;
  end if;

  -- tg_op = 'UPDATE'
  if old.status_code = 'POSTED' then
    if new.reversal_journal_entry_id is distinct from old.reversal_journal_entry_id
       and old.reversal_journal_entry_id is null
       and new.reversal_journal_entry_id is not null
       and new.organization_id is not distinct from old.organization_id
       and new.accounting_book_id is not distinct from old.accounting_book_id
       and new.accounting_period_id is not distinct from old.accounting_period_id
       and new.posting_batch_id is not distinct from old.posting_batch_id
       and new.journal_number is not distinct from old.journal_number
       and new.journal_date is not distinct from old.journal_date
       and new.source_module_code is not distinct from old.source_module_code
       and new.source_document_type is not distinct from old.source_document_type
       and new.source_document_id is not distinct from old.source_document_id
       and new.description is not distinct from old.description
       and new.transaction_currency_code is not distinct from old.transaction_currency_code
       and new.functional_currency_code is not distinct from old.functional_currency_code
       and new.exchange_rate is not distinct from old.exchange_rate
       and new.status_code is not distinct from old.status_code
       and new.posted_at is not distinct from old.posted_at
       and new.status is not distinct from old.status
       and new.is_adjustment is not distinct from old.is_adjustment
       and new.created_by is not distinct from old.created_by
    then
      return new; -- the one allowed case: linking a reversal to the original.
    end if;
    raise exception 'Journal % is posted. Only linking a reversal is allowed; nothing else about a posted journal may change.', old.journal_number
      using errcode = 'integrity_constraint_violation';
  end if;

  return new;
end;
$function$
