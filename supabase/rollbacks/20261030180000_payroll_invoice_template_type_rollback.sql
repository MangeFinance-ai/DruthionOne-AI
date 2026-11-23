-- Rollback for 18. Roll back 20 and 19 first (they reference PAYROLL rows). Restores the two reader functions to their
-- 2026-10-30 live definitions (the md5 of the restored text is checked against the snapshot manifest), deletes PAYROLL
-- template rows, drops template_type and puts the original check and index back.
begin;

do $restore$
declare
  v_def text;
  v_old text;
  v_new text;
begin
  v_def := pg_get_functiondef('mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)'::regprocedure);
  v_new := 'and ((p_template_id is not null and t.id = p_template_id) or (p_template_id is null and t.is_default))';
  v_old := E'and t.template_type = ''INVOICE''\n     and ((p_template_id is not null and t.id = p_template_id) or (p_template_id is null and t.is_default))';
  v_def := replace(v_def, v_old, v_new);
  execute v_def;
  if md5(pg_get_functiondef('mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)'::regprocedure)) <> 'a1b0f3e14def10ff2745068593daa0d9' then
    raise exception 'PAYROLL_TEMPLATE_ROLLBACK: render model does not match the snapshot after restore.';
  end if;

  v_def := pg_get_functiondef('mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)'::regprocedure);
  v_new := 'and t.organization_id = v_org and t.legal_entity_id = v_le and t.status = ''ACTIVE'') then';
  v_old := 'and t.organization_id = v_org and t.legal_entity_id = v_le and t.status = ''ACTIVE'' and t.template_type = ''INVOICE'') then';
  v_def := replace(v_def, v_old, v_new);
  execute v_def;
  if md5(pg_get_functiondef('mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)'::regprocedure)) <> 'bf5e9841426d76ea1a9129c54e20d174' then
    raise exception 'PAYROLL_TEMPLATE_ROLLBACK: schedule save does not match the snapshot after restore.';
  end if;
end $restore$;

delete from mfin.invoice_template where template_type = 'PAYROLL';
drop index if exists mfin.ux_invoice_template_default;
alter table mfin.invoice_template drop constraint if exists invoice_template_layout_code_check;
alter table mfin.invoice_template drop constraint if exists invoice_template_template_type_check;
alter table mfin.invoice_template drop column if exists template_type;
alter table mfin.invoice_template add constraint invoice_template_layout_code_check check (layout_code = 'CLASSIC');
create unique index ux_invoice_template_default on mfin.invoice_template (legal_entity_id) where is_default and status = 'ACTIVE';
delete from supabase_migrations.schema_migrations where version = '20261030180000';

notify pgrst, 'reload schema';

commit;
