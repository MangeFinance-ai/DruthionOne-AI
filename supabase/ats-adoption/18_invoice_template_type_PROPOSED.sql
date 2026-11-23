-- PROPOSED -- NOT APPLIED. Payroll build, file 18: payroll templates on mfin.invoice_template.
--
--   (a) template_type text not null default 'INVOICE' (check INVOICE | PAYROLL); every existing row becomes INVOICE.
--   (b) invoice_template_layout_code_check: INVOICE rows use CLASSIC, PAYROLL rows use PAYSLIP.
--   (c) ux_invoice_template_default becomes unique on (legal_entity_id, template_type) where is_default and status = 'ACTIVE'.
--       UNIQUE (organization_id, legal_entity_id, template_code) is left as it is.
--   (d) Two live invoice readers are patched so an invoice can never pick a payroll template (once file 19 puts a PAYROLL
--       default on org 181's legal entity, the unpatched render model would have chosen it by `t.is_default`):
--         mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)  both branches (explicit id and entity default)
--         mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)           template validation requires INVOICE
--       mfin.fn_mfin_rip_generate(date,bigint,uuid) needs NO change: it only copies s.invoice_template_id from the schedule
--       (validated by the save function above) and never reads mfin.invoice_template. Full reasoning: 18_invoice_readers_AUDIT.md.
--
-- Each patch is a text replacement of the LIVE definition, behind an md5 drift guard against the byte-exact snapshots in
-- live-snapshots/ (taken read-only from production 2026-10-30, see LIVE-FUNCTION-MD5-2026-10-30.txt). Signature, owner, security
-- attributes, search_path, grants and comments are untouched because CREATE OR REPLACE keeps them. If a replacement does not
-- match exactly once the file stops (PAYROLL_TEMPLATE_DRIFT) and nothing changes.
--
-- ⚠️ ORDER: apply this BEFORE file 19, and ship the listInvoiceTemplates INVOICE filter (src/features/mfin/services/mfin-invoice-render.ts)
--    in the same change: that query filters on template_type, which does not exist until this file has run.
-- Records itself in supabase_migrations.schema_migrations as 20261030180000.

begin;

do $preflight$
declare
  v_def text;
begin
  if to_regclass('mfin.invoice_template') is null then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: mfin.invoice_template is missing.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'invoice_template' and column_name = 'template_type') then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: template_type already exists.';
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'mfin.invoice_template'::regclass and conname = 'invoice_template_layout_code_check') then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: invoice_template_layout_code_check is not present under that name.';
  end if;
  if not exists (select 1 from pg_indexes where schemaname = 'mfin' and tablename = 'invoice_template' and indexname = 'ux_invoice_template_default') then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: ux_invoice_template_default is not present under that name.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'mfin.invoice_template'::regclass) then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: row level security is not enabled on mfin.invoice_template.';
  end if;

  v_def := pg_get_functiondef('mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)'::regprocedure);
  if md5(v_def) <> 'a1b0f3e14def10ff2745068593daa0d9' then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: fn_mfin_build_ar_invoice_render_model changed since the 2026-10-30 snapshot (md5 %).', md5(v_def);
  end if;
  v_def := pg_get_functiondef('mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)'::regprocedure);
  if md5(v_def) <> 'bf5e9841426d76ea1a9129c54e20d174' then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: fn_mfin_save_recurring_invoice_schedule changed since the 2026-10-30 snapshot (md5 %).', md5(v_def);
  end if;
  v_def := pg_get_functiondef('mfin.fn_mfin_rip_generate(date,bigint,uuid)'::regprocedure);
  if md5(v_def) <> 'f0bc2bd83f71e5e485272754534b56b6' then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: fn_mfin_rip_generate changed since the 2026-10-30 snapshot (md5 %); re-read it before relying on "no change needed".', md5(v_def);
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261030180000') then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: ledger row 20261030180000 already exists.';
  end if;
end $preflight$;

-- (a)-(c) table changes
alter table mfin.invoice_template add column template_type text not null default 'INVOICE';
alter table mfin.invoice_template add constraint invoice_template_template_type_check check (template_type in ('INVOICE', 'PAYROLL'));
alter table mfin.invoice_template drop constraint invoice_template_layout_code_check;
alter table mfin.invoice_template add constraint invoice_template_layout_code_check
  check ((template_type = 'INVOICE' and layout_code = 'CLASSIC') or (template_type = 'PAYROLL' and layout_code = 'PAYSLIP'));
drop index mfin.ux_invoice_template_default;
create unique index ux_invoice_template_default on mfin.invoice_template (legal_entity_id, template_type) where is_default and status = 'ACTIVE';

-- (d) reader patches: replace exactly one occurrence in the live definition, then re-create it.
do $patch$
declare
  v_def text;
  v_old text;
  v_new text;
  v_count integer;
begin
  -- render model: both the explicit-id and the entity-default branch share this one lookup.
  v_def := pg_get_functiondef('mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)'::regprocedure);
  v_old := 'and ((p_template_id is not null and t.id = p_template_id) or (p_template_id is null and t.is_default))';
  v_new := E'and t.template_type = ''INVOICE''\n     and ((p_template_id is not null and t.id = p_template_id) or (p_template_id is null and t.is_default))';
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_count <> 1 then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: expected one template lookup in fn_mfin_build_ar_invoice_render_model, found %.', v_count;
  end if;
  execute replace(v_def, v_old, v_new);

  -- recurring schedule save: the template it accepts must be an INVOICE template.
  v_def := pg_get_functiondef('mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)'::regprocedure);
  v_old := 'and t.organization_id = v_org and t.legal_entity_id = v_le and t.status = ''ACTIVE'') then';
  v_new := 'and t.organization_id = v_org and t.legal_entity_id = v_le and t.status = ''ACTIVE'' and t.template_type = ''INVOICE'') then';
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_count <> 1 then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: expected one template validation in fn_mfin_save_recurring_invoice_schedule, found %.', v_count;
  end if;
  execute replace(v_def, v_old, v_new);
end $patch$;

do $postcheck$
begin
  if (select count(*) from mfin.invoice_template where template_type <> 'INVOICE') <> 0 then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: postcheck failed, an existing row is not INVOICE.';
  end if;
  if position('t.template_type = ''INVOICE''' in pg_get_functiondef('mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)'::regprocedure)) = 0
     or position('t.template_type = ''INVOICE''' in pg_get_functiondef('mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)'::regprocedure)) = 0 then
    raise exception 'PAYROLL_TEMPLATE_DRIFT: postcheck failed, a reader was not patched.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261030180000', 'payroll_invoice_template_type');

commit;
