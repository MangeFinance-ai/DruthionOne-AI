-- supabase/ats-adoption/rollbacks/20261111096000_tax_forms_generate_part_a_PROPOSED_rollback.sql
-- Puts back the Part B-only body of wfo.fn_wfo_register_generated_tax_form (as 20261111095000 created it) and removes the ledger row.
-- Generated Part A forms already recorded stay as they are. Deploy an app build without "Generate Part A" first.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111096000') then
    raise exception 'TAX_FORMS_PART_A_ROLLBACK_DRIFT: ledger row 20261111096000 is absent; the file was never applied. Nothing was changed.';
  end if;
end
$pre$;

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

delete from supabase_migrations.schema_migrations where version = '20261111096000';

do $post$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)')) <> 'ce399345761442da13b7a334f8fb8c8c' then
    raise exception 'TAX_FORMS_PART_A_ROLLBACK_DRIFT: the restored body is not the 20261111095000 body. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
