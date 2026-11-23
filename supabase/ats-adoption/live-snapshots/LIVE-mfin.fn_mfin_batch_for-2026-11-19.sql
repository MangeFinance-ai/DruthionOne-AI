CREATE OR REPLACE FUNCTION mfin.fn_mfin_batch_for(p_org bigint, p_book uuid, p_date date, p_module text, p_actor uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v uuid;
begin
  select pb.id into v from mfin.posting_batch pb
  where pb.organization_id = p_org and pb.accounting_book_id = p_book and pb.batch_date = p_date
    and pb.source_module_code = p_module and pb.status = 'ACTIVE' and pb.status_code = 'POSTED'
  order by pb.created_at limit 1;
  if v is null then
    insert into mfin.posting_batch (organization_id, accounting_book_id, batch_number, batch_date, source_module_code,
                                    status_code, posted_at, posted_by, status, created_by, updated_by)
    values (p_org, p_book, p_module || '-' || to_char(p_date, 'YYYYMMDD'), p_date, p_module,
            'POSTED', now(), p_actor, 'ACTIVE', p_actor, p_actor)
    returning id into v;
  end if;
  return v;
end $function$
