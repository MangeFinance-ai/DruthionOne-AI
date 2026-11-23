-- PROPOSED. Tax forms, file 4: Generate also makes Form 16 Part A. Records itself as 20261111096000 (name tax_forms_generate_part_a).
-- Needs 20261111095000 applied. Apply BEFORE the app deploy that offers "Generate Part A".
--
-- Changes ONE function, wfo.fn_wfo_register_generated_tax_form(jsonb): it now records a generated IN_FORM16_A as well as IN_FORM16_B. Nothing else changes:
-- the function still hands every check to fn_wfo_register_tax_form_upload (CREATE on MFIN_TAX_FORMS, the employee's forms folder, a stored PDF,
-- a prepared form replaced, an issued one refused until withdrawn) and then marks the origin 'generated'. A generated Part A is a DRAFT from payroll
-- records; the official Part A is downloaded from TRACES, and the PDF says so.
-- Guarded on the md5 of the body 20261111095000 created (ce399345761442da13b7a334f8fb8c8c); a different body stops the file.
-- Rollback: rollbacks/20261111096000_tax_forms_generate_part_a_PROPOSED_rollback.sql puts the Part B-only body back.

begin;

do $preflight$
declare
  v_md5 text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111096000') then
    raise exception 'TAX_FORMS_PART_A_DRIFT: ledger row 20261111096000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111095000') then
    raise exception 'TAX_FORMS_PART_A_DRIFT: apply 20261111095000_tax_forms_statement first. Nothing was changed.';
  end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)');
  if v_md5 is distinct from 'ce399345761442da13b7a334f8fb8c8c' then
    raise exception 'TAX_FORMS_PART_A_DRIFT: wfo.fn_wfo_register_generated_tax_form is not the body 20261111095000 created (md5 %). Nothing was changed.', coalesce(v_md5, 'missing');
  end if;
end $preflight$;

create or replace function wfo.fn_wfo_register_generated_tax_form(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_row jsonb;
begin
  if coalesce(p_payload->>'formCode', '') not in ('IN_FORM16_A', 'IN_FORM16_B') then
    raise exception 'Only Form 16 Part A or Part B can be generated today.' using errcode = '23514';
  end if;
  v_row := wfo.fn_wfo_register_tax_form_upload(p_payload);
  update wfo.wfo_tax_form set origin = 'generated' where tax_form_id = (v_row->>'tax_form_id')::uuid;
  return v_row || jsonb_build_object('origin', 'generated');
end;
$function$;
revoke all on function wfo.fn_wfo_register_generated_tax_form(jsonb) from public, anon;
grant execute on function wfo.fn_wfo_register_generated_tax_form(jsonb) to authenticated;

do $postcheck$
begin
  if not has_function_privilege('authenticated', 'wfo.fn_wfo_register_generated_tax_form(jsonb)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_wfo_register_generated_tax_form(jsonb)', 'EXECUTE')
     or not (select prosecdef from pg_proc where oid = to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)'))
     or position('IN_FORM16_A' in (select prosrc from pg_proc where oid = to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)'))) = 0 then
    raise exception 'TAX_FORMS_PART_A_DRIFT: postcheck failed. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261111096000', 'tax_forms_generate_part_a');

commit;
