-- Rollback for mfin_jb_01_batch_review_PROPOSED.sql (JB-01).
-- Restores the two replaced functions to the definitions inspected on 2026-10-25
-- and drops the new summary function. It touches no table and no row:
-- posting_batch_review rows written while JB-01 was live are append-only and are
-- KEPT (the original review function reads and writes the same table).
-- ⚠️ PROPOSED. Applied only by the owner, in the Supabase SQL Editor.

begin;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_review_posting_batch(uuid,text,text)') is null
     or to_regprocedure('mfin.fn_mfin_posting_batch_json(uuid)') is null then
    raise exception 'JB01_ROLLBACK_PREFLIGHT: a function to restore is missing. Nothing was changed.';
  end if;
end $$;

drop function if exists mfin.fn_mfin_batch_review_summary(uuid);

create or replace function mfin.fn_mfin_review_posting_batch(p_batch_id uuid, p_outcome text, p_note text default null::text)
returns uuid
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_batch_org bigint;
  v_total_journals int; v_journals_not_by_actor int; v_id uuid;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BATCH', 'APPROVE');

  select pb.organization_id into v_batch_org from mfin.posting_batch pb where pb.id = p_batch_id;
  if v_batch_org is null then raise exception 'Unknown posting batch.' using errcode = 'foreign_key_violation'; end if;
  if v_batch_org <> v_org then raise exception 'That batch does not belong to the current organization.' using errcode = '42501'; end if;

  if upper(coalesce(p_outcome, '')) not in ('REVIEWED', 'FLAGGED') then
    raise exception 'Outcome must be REVIEWED or FLAGGED.' using errcode = 'invalid_parameter_value';
  end if;
  if upper(p_outcome) = 'FLAGGED' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Flagging a batch needs a note explaining why.' using errcode = 'null_value_not_allowed';
  end if;

  select count(*) into v_total_journals from mfin.journal_entry je where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE';
  select count(*) into v_journals_not_by_actor
  from mfin.journal_entry je where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE' and je.created_by is distinct from v_actor;

  if v_total_journals > 0 and v_journals_not_by_actor = 0 then
    raise exception 'You created every journal in this batch. Someone else must review it.' using errcode = '42501';
  end if;

  insert into mfin.posting_batch_review (batch_id, organization_id, outcome, note, rule_applied, reviewed_by)
  values (p_batch_id, v_org, upper(p_outcome), p_note, 'reviewer_not_sole_creator', v_actor)
  returning id into v_id;

  return v_id;
end;
$function$;

create or replace function mfin.fn_mfin_posting_batch_json(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
  select jsonb_build_object(
    'id', pb.id, 'organizationId', pb.organization_id, 'accountingBookId', pb.accounting_book_id,
    'accountingBookLabel', ab.book_code, 'batchNumber', pb.batch_number, 'batchDate', pb.batch_date,
    'sourceModuleCode', pb.source_module_code, 'status', pb.status_code, 'postedAt', pb.posted_at,
    'postedBy', admin.fn_display_name_for(pb.posted_by, pb.organization_id),
    'entryCount', (select count(*) from mfin.journal_entry je where je.posting_batch_id = pb.id and je.status = 'ACTIVE'),
    'totalDebit', coalesce((select sum(l.debit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                            where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0),
    'totalCredit', coalesce((select sum(l.credit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                             where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0))
  from mfin.posting_batch pb left join mfin.accounting_book ab on ab.id = pb.accounting_book_id
  where pb.id = p_id
$function$;

revoke all on function mfin.fn_mfin_review_posting_batch(uuid, text, text) from public, anon;
grant execute on function mfin.fn_mfin_review_posting_batch(uuid, text, text) to authenticated;
revoke all on function mfin.fn_mfin_posting_batch_json(uuid) from public, anon;
grant execute on function mfin.fn_mfin_posting_batch_json(uuid) to authenticated;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_batch_review_summary(uuid)') is not null then
    raise exception 'JB01_ROLLBACK_POSTCHECK: the summary function still exists.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
